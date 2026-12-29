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
        verifyRevision: Bool = true,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        guard maxBytes >= 0 else { throw CocoaError(.fileReadTooLarge) }
        if verifyRevision && size > UInt64(maxBytes) {
            throw CocoaError(.fileReadTooLarge)
        }
        // R48 F-03: Never allocate beyond the authorized metadata size when revision verification
        // is active, so files that grow in place after authorization are rejected without reading
        // up to the caller's full aggregate budget.
        let boundedReadLimit = verifyRevision ? min(maxBytes, Int(min(size, UInt64(Int.max)))) : maxBytes
        let result: (data: Data, identity: FileIdentity, stat: stat, postStat: stat)
        do {
            result = try BoundedFileReader.readSecure(
                relativeTo: trustedRootURL,
                relativeComponents: relativeComponents,
                maxBytes: boundedReadLimit,
                expectedIdentity: identity,
                expectedRootIdentity: rootIdentity,
                shouldCancel: shouldCancel
            )
        } catch let error as CocoaError where error.code == .fileReadTooLarge && verifyRevision && size <= UInt64(maxBytes) {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Always require in-read pre/post stability and complete byte count so torn or
        // concurrently rewritten images can never be published from a mixed revision (Q22-26).
        let preSize = result.stat.st_size >= 0 ? UInt64(result.stat.st_size) : UInt64.max
        let postSize = result.postStat.st_size >= 0 ? UInt64(result.postStat.st_size) : UInt64.max
        guard preSize == postSize,
              UInt64(result.data.count) == preSize,
              FileIdentity(result.postStat) == identity,
              result.postStat.st_mtimespec.tv_sec == result.stat.st_mtimespec.tv_sec,
              result.postStat.st_mtimespec.tv_nsec == result.stat.st_mtimespec.tv_nsec,
              result.postStat.st_ctimespec.tv_sec == result.stat.st_ctimespec.tv_sec,
              result.postStat.st_ctimespec.tv_nsec == result.stat.st_ctimespec.tv_nsec else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if verifyRevision {
            guard preSize == size,
                  result.stat.st_mtimespec.tv_sec == modifiedSec,
                  result.stat.st_mtimespec.tv_nsec == modifiedNsec,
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

    /// Maximum UTF-16 length of a single image destination candidate, and CommonMark §4.7 maximum
    /// Unicode code-point count (999) for a Markdown reference label (R60 Q-F09).
    private static let maxCandidateUnits = 8192
    private static let maxReferenceLabelCodePoints = 999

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
        stripLeadingFrontMatter: Bool = true,
        canonicalBaseDirectoryOverride: URL? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) -> AnalysisResult {
        let rawBaseDir = markdownURL.deletingLastPathComponent().standardizedFileURL
        // R43 F-05: Allow callers with a read-bound canonical directory (from the opened file
        // descriptor or captured read-time parent) to pin image resolution to that directory even
        // if a parent directory symlink is retargeted before image analysis starts.
        let canonicalBaseDir = (canonicalBaseDirectoryOverride ?? rawBaseDir.resolvingSymlinksInPath()).standardizedFileURL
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

        let scan = scanImagePathMatches(
            in: content,
            stripLeadingFrontMatter: stripLeadingFrontMatter,
            shouldCancel: shouldCancel
        )
        let matches = scan.matches

        var statOutcomesByCanonicalURL: [URL: StatProbeOutcome] = [:]
        // Q29-06: Share a bounded filesystem probe cap across BOTH `resolveAndBudget` and
        // `computeUnreadableImageCause` (counting misses, errors, and oversized files while still
        // reusing cached outcomes) so 1,000 missing relative PNGs cannot exhaust Quick Look's deadline.
        var remainingFilesystemProbes = max(limits.maxImageCount * 2, 64)
        let budgeted = resolveAndBudget(
            matches: matches,
            canonicalBaseDirectory: canonicalBaseDir,
            folderPairs: folderPairs,
            limits: limits,
            shouldCancel: shouldCancel,
            statOutcomesByCanonicalURL: &statOutcomesByCanonicalURL,
            remainingFilesystemProbes: &remainingFilesystemProbes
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
                priorStatOutcomes: statOutcomesByCanonicalURL,
                maxFilesystemProbes: remainingFilesystemProbes,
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
        // Allow up to 15 raw bytes before '?' / '#' so percent-encoded dots/letters like `plot%2Epng?rev=1`
        // or `plot.%70ng#view` are checked via a bounded single decode while preserving literal `%3F`/`%23`
        // inside filenames (Q20-10).
        let searchStart = max(0, end - 15)
        var segmentStart = end
        while segmentStart > searchStart && bytes[segmentStart - 1] != 0x2F { // stop at '/'
            segmentStart -= 1
        }
        guard segmentStart < end else { return false }
        let rawTail = String(decoding: bytes[segmentStart..<end], as: UTF8.self)
        var decodedTail = decodePercentEscapesLenient(rawTail)
        if decodedTail == rawTail && rawTail.contains("%") {
            // If slicing the last 15 bytes landed mid-UTF-8 percent escape (e.g. multi-byte prefix
            // followed by `%2Esvg`), decode single-byte ASCII escapes so extension checks stay aligned
            // with `web-renderer/src/image-source.ts` (Q26-16).
            decodedTail = decodeASCIIPercentEscapesOnly(rawTail)
        }
        guard let dotIdx = decodedTail.lastIndex(of: ".") else { return false }
        // Reject if a decoded slash appears after the dot (e.g. `%2F.png`) or if the dot is the very first character of the path.
        let afterDot = decodedTail[decodedTail.index(after: dotIdx)...]
        guard !afterDot.isEmpty, !afterDot.contains("/") else { return false }
        if dotIdx == decodedTail.startIndex && segmentStart == 0 {
            return false
        }
        return mimeType(forPathExtension: String(afterDot)) != nil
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

    private static func decodeASCIIPercentEscapesOnly(_ value: String) -> String {
        let bytes = Array(value.utf8)
        let len = bytes.count
        var out = [UInt8]()
        out.reserveCapacity(len)
        func hexVal(_ b: UInt8) -> UInt8? {
            if b >= 0x30 && b <= 0x39 { return b - 0x30 }
            if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
            if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
            return nil
        }
        var i = 0
        while i < len {
            if bytes[i] == 0x25, i + 2 < len,
               let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2]) {
                let decoded = (hi << 4) | lo
                if decoded < 0x80 {
                    out.append(decoded)
                    i += 3
                    continue
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private struct LocalImageReference {
        let location: Int
        let path: String
        let resource: AuthorizedLocalResource
    }

    /// Optional test seam invoked right before `buildInlinePayload` reads a canonical image from disk (R59 Q-F17).
    nonisolated(unsafe) static var onInlineReadAttemptForTesting: ((URL) -> Void)?

    private static func buildInlinePayload(
        from references: [LocalImageReference],
        limits: Limits,
        fileExtensions: Set<String>?,
        shouldCancel: (() -> Bool)?
    ) -> InlineImagePayload {
        var assets: [String: String] = [:]
        var aliases: [String: String] = [:]
        var assetIDByCanonicalURL: [URL: String] = [:]
        var rejectedCanonicalURLs: Set<URL> = []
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
            } else if rejectedCanonicalURLs.contains(resource.canonicalURL) {
                // R59 Q-F17: Skip repeated read/base64-encode passes for URL aliases of an image
                // already rejected for read failure or size/IPC budget exhaustion in this pass.
                continue
            } else {
                guard collectedImageCount < limits.maxImageCount else { break }
                guard collectedRawBytes < limits.maxInlineTotalBytes else { continue }
                let remainingRaw = limits.maxInlineTotalBytes - collectedRawBytes
                let readCap = min(limits.maxImageBytes, remainingRaw)
                guard resource.size <= readCap, readCap <= UInt64(Int.max) else {
                    rejectedCanonicalURLs.insert(resource.canonicalURL)
                    continue
                }

                let data: Data
                do {
                    onInlineReadAttemptForTesting?(resource.canonicalURL)
                    data = try resource.readBounded(maxBytes: Int(readCap), verifyRevision: true, shouldCancel: shouldCancel)
                } catch {
                    rejectedCanonicalURLs.insert(resource.canonicalURL)
                    LocalResourceDiagnostics.log(error, operation: "inline-read")
                    continue
                }
                let actualBytes = UInt64(data.count)
                guard actualBytes <= readCap, actualBytes <= remainingRaw else {
                    rejectedCanonicalURLs.insert(resource.canonicalURL)
                    continue
                }

                let dataURL = "data:\(resource.mimeType);base64,\(data.base64EncodedString())"
                let candidateID = "a\(collectedImageCount)"
                // Exact JSON-escaped UTF-8 byte cost including quotes, escaped slashes/quotes/controls, colon, comma.
                let assetSerializedCost = Self.jsonEscapedUTF8ByteCount(candidateID) + Self.jsonEscapedUTF8ByteCount(dataURL) + 2
                guard serializedIPCBytes <= limits.maxSerializedIPCBytes,
                      assetSerializedCost <= limits.maxSerializedIPCBytes - serializedIPCBytes else {
                    rejectedCanonicalURLs.insert(resource.canonicalURL)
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
            // QS-06: For Markdown angle-bracket destinations containing literal spaces or non-ASCII
            // (e.g. `![a](<plot A.png>)`), markdown-it emits RFC-encoded `src="plot%20A.png"`.
            // Add that URL-encoded raw spelling without double-encoding existing `%XX` escapes so
            // raw-only alias lookup still hits while never aliasing `plot%2520A.png` to `plot A.png`.
            for rawKey in Array(keys) {
                if let encoded = Self.markdownRenderedURLSpelling(for: rawKey), encoded != rawKey, !keys.contains(encoded) {
                    keys.append(encoded)
                }
            }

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

    /// Encodes literal spaces and non-ASCII characters in a raw Markdown image destination the way
    /// `markdown-it` normalizes URLs without double-encoding existing `%XX` escapes (QS-06).
    private static func markdownRenderedURLSpelling(for raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        let bytes = Array(raw.utf8)
        var out = String()
        out.reserveCapacity(bytes.count + 8)
        var changed = false
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25, i + 2 < bytes.count,
               isASCIIHexDigit(bytes[i + 1]), isASCIIHexDigit(bytes[i + 2]) {
                out.append(Character(UnicodeScalar(b)))
                out.append(Character(UnicodeScalar(bytes[i + 1])))
                out.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
                continue
            }
            if b <= 0x20 || b >= 0x7F || b == 0x22 || b == 0x3C || b == 0x3E || b == 0x5C || b == 0x5E || b == 0x60 || b == 0x7B || b == 0x7C || b == 0x7D {
                out.append(String(format: "%%%02X", b))
                changed = true
            } else {
                out.append(Character(UnicodeScalar(b)))
            }
            i += 1
        }
        return changed ? out : nil
    }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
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
    static func maskCodeAndComments(_ content: String, stripLeadingFrontMatter: Bool = true) -> String {
        maskCodeAndCommentsWithStats(content, stripLeadingFrontMatter: stripLeadingFrontMatter, shouldCancel: nil).masked
    }

    private struct MaskResult {
        let masked: String
        let blockMaskedUnits: [UInt16]
        let maskedUnits: [UInt16]
        let blockquoteMarkerIndices: [Int]
        let rawHTMLTagRanges: [Range<Int>]
        let htmlBlockRanges: [Range<Int>]
        let operations: Int
    }

    /// Consumes indentation columns up to `targetCol`, expanding tabs to 4-column stops and
    /// carrying leftover columns from a tab that straddles `targetCol` in `virtualSpaces` so
    /// CommonMark tab continuation inside lists/blockquotes keeps original UTF-16 offsets (Q18-03).
    private static func consumeContainerColumns(
        units: [UInt16],
        lineEnd: Int,
        pos: inout Int,
        col: inout Int,
        virtualSpaces: inout Int,
        targetCol: Int
    ) -> Bool {
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09
        var probe = pos
        var probeCol = col
        var probeVirtual = virtualSpaces
        if probeVirtual > 0 && probeCol < targetCol {
            let take = min(probeVirtual, targetCol - probeCol)
            probeVirtual -= take
            probeCol += take
        }
        while probe < lineEnd && probeCol < targetCol && (units[probe] == space || units[probe] == tab) {
            if units[probe] == space {
                probeCol += 1
                probe += 1
            } else {
                let adv = 4 - (probeCol % 4)
                if probeCol + adv <= targetCol {
                    probeCol += adv
                    probe += 1
                } else {
                    probeVirtual += (probeCol + adv) - targetCol
                    probeCol = targetCol
                    probe += 1
                    break
                }
            }
        }
        let restBlank = (probe == lineEnd) || (probe + 1 == lineEnd && units[probe] == 0x0D)
        if probeCol >= targetCol || restBlank {
            pos = probe
            col = probeCol
            virtualSpaces = probeVirtual
            return true
        }
        return false
    }

    /// Computes the exact UTF-16 end offset of a leading YAML front-matter block matching
    /// `web-renderer/src/frontmatter.ts:extractFrontMatter`: opening standalone `---[ \t]*` at byte 0
    /// followed by a line break, closed by the first subsequent standalone `---[ \t]*` line (Q19-05).
    private static func leadingFrontMatterEndOffset(in units: [UInt16]) -> Int {
        let count = units.count
        let dash: UInt16 = 0x2D
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09
        let lf: UInt16 = 0x0A
        let cr: UInt16 = 0x0D

        guard count >= 4, units[0] == dash, units[1] == dash, units[2] == dash else {
            return 0
        }
        var pos = 3
        while pos < count && (units[pos] == space || units[pos] == tab) {
            pos += 1
        }
        guard pos < count && (units[pos] == lf || units[pos] == cr) else {
            return 0
        }
        if units[pos] == cr && pos + 1 < count && units[pos + 1] == lf {
            pos += 2
        } else {
            pos += 1
        }

        while pos < count {
            var lineEnd = pos
            while lineEnd < count && units[lineEnd] != lf && units[lineEnd] != cr {
                lineEnd += 1
            }
            let nextPos: Int
            if lineEnd < count {
                nextPos = (units[lineEnd] == cr && lineEnd + 1 < count && units[lineEnd + 1] == lf) ? lineEnd + 2 : lineEnd + 1
            } else {
                nextPos = count
            }
            if lineEnd - pos >= 3 && units[pos] == dash && units[pos + 1] == dash && units[pos + 2] == dash {
                var q = pos + 3
                while q < lineEnd && (units[q] == space || units[q] == tab) {
                    q += 1
                }
                if q == lineEnd {
                    return nextPos
                }
            }
            pos = nextPos
        }
        return 0
    }

    private static func maskCodeAndCommentsWithStats(
        _ content: String,
        stripLeadingFrontMatter: Bool = true,
        shouldCancel: (() -> Bool)?
    ) -> MaskResult {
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

        // Pass 1 (O(N)): Container-aware block-level masking in lexical order (S2-14):
        // Tracks nested blockquotes (`>`) and list items (`-`/`*`/`+`/`1.`/`1)`) in one stack so:
        // - Fences inside list items (`- ```md ... ``` `) open and close at the list's container depth
        // - Indented nested list items (`- a\n\n  - b\n\n    - [pic]: cat.png`) are not masked as indented code
        // - Block HTML comments (`<!-- ... -->`) are masked in lexical order before fence scanning
        enum ContainerFrame {
            case blockquote
            case list(contentCol: Int)
            case footnoteDef(contentCol: Int)
        }

        /// Parses a `markdown-it-footnote` block definition marker (`[^label]:`) with <= 3 leading spaces.
        /// Mirrors `markdown-it-footnote` 3.0.3 (`state.blkIndent += 4` relative to the enclosing container).
        func parseFootnoteDefMarker(
            at start: Int,
            lineEnd: Int,
            containerBaseCol: Int
        ) -> (nextPos: Int, containerCol: Int, lineCol: Int)? {
            guard start + 4 < lineEnd,
                  units[start] == 0x5B,     // [
                  units[start + 1] == 0x5E  // ^
            else { return nil }
            var pos = start + 2
            while pos < lineEnd {
                let u = units[pos]
                if u == space || u == tab || u == cr || u == lf { return nil }
                if u == 0x5D { break } // ]
                pos += 1
            }
            guard pos > start + 2, pos + 1 < lineEnd, units[pos + 1] == 0x3A else { return nil } // :
            let posAfterColon = pos + 2
            let containerCol = containerBaseCol + 4
            var wsPos = posAfterColon
            var wsCols = 0
            var curCol = containerBaseCol + (posAfterColon - start)
            while wsPos < lineEnd && (units[wsPos] == space || units[wsPos] == tab) {
                let adv = units[wsPos] == tab ? (4 - (curCol % 4)) : 1
                wsCols += adv
                curCol += adv
                wsPos += 1
            }
            // In markdown-it-footnote, sCount = wsCols; if sCount < blkIndent (+4), it adds blkIndent
            // (so first-line content is not indented code unless >= 8 columns follow the colon).
            if wsCols >= 8 {
                var consumePos = posAfterColon
                var consumedCols = 0
                var cCol = containerBaseCol + (posAfterColon - start)
                while consumePos < lineEnd && (units[consumePos] == space || units[consumePos] == tab) {
                    let adv = units[consumePos] == tab ? (4 - (cCol % 4)) : 1
                    if consumedCols + adv > 4 { break }
                    consumedCols += adv
                    cCol += adv
                    consumePos += 1
                }
                return (consumePos, containerCol, containerCol)
            }
            return (wsPos, containerCol, containerCol)
        }

        func parseListMarker(
            at start: Int,
            lineEnd: Int,
            colAtStart: Int,
            allowEmpty: Bool = true,
            allowOrderedNonOne: Bool = true
        ) -> (nextPos: Int, contentCol: Int)? {
            guard start < lineEnd else { return nil }
            let ch = units[start]
            if (ch == 0x2D || ch == 0x2A) && isThematicBreakLine(units: units, from: start, lineEnd: lineEnd) {
                return nil
            }
            var markerEnd = -1
            var isOrdered = false
            var isOrderedOne = false
            if ch == 0x2D || ch == 0x2A || ch == 0x2B { // - * +
                markerEnd = start + 1
            } else if ch >= 0x30 && ch <= 0x39 {
                var d = start
                while d < lineEnd && d - start < 9 && units[d] >= 0x30 && units[d] <= 0x39 { d += 1 }
                if d < lineEnd && (units[d] == 0x2E || units[d] == 0x29) {
                    isOrdered = true
                    isOrderedOne = (d == start + 1 && units[start] == 0x31)
                    markerEnd = d + 1
                }
            }
            guard markerEnd > start else { return nil }
            if isOrdered && !allowOrderedNonOne && !isOrderedOne {
                return nil
            }
            let markerWidth = markerEnd - start
            // Must be followed by space/tab or end-of-line.
            if markerEnd == lineEnd || units[markerEnd] == cr {
                guard allowEmpty else { return nil }
                return (markerEnd, colAtStart + markerWidth + 1)
            }
            guard units[markerEnd] == space || units[markerEnd] == tab else { return nil }
            // Count spaces/tabs after marker (CommonMark: if blank or > 4 spaces, contentCol = col + markerWidth + 1).
            var wsPos = markerEnd
            var wsCols = 0
            var curCol = colAtStart + markerWidth
            while wsPos < lineEnd && (units[wsPos] == space || units[wsPos] == tab) {
                let adv = units[wsPos] == tab ? (4 - (curCol % 4)) : 1
                if wsCols + adv > 4 { break }
                wsCols += adv
                curCol += adv
                wsPos += 1
            }
            let afterIsBlank = (wsPos == lineEnd) || (wsPos + 1 == lineEnd && units[wsPos] == cr)
            if afterIsBlank {
                guard allowEmpty else { return nil }
                return (wsPos, colAtStart + markerWidth + 1)
            }
            // If > 4 spaces after marker (indented code inside list item), consume only 1 column of space.
            if wsPos < lineEnd && (units[wsPos] == space || units[wsPos] == tab) {
                return (markerEnd + 1, colAtStart + markerWidth + 1)
            }
            return (wsPos, colAtStart + markerWidth + max(1, wsCols))
        }

        var containers: [ContainerFrame] = []
        var inFence = false
        var fenceChar: UInt16 = 0
        var fenceLen = 0
        var fenceContainerDepth = 0
        var inBlockComment = false
        var blockCommentContainerDepth = 0
        enum HTMLBlockKind: Equatable {
            case none
            case blankTerminated // CommonMark §4.6 Types 6 & 7
            case type1Tag(String) // CommonMark §4.6 Type 1 (<pre>, <script>, <style>, <textarea>)
        }
        var htmlBlockKind: HTMLBlockKind = .none
        var htmlBlockContainerDepth = 0
        var htmlBlockRegions: [Range<Int>] = []
        var activeHTMLBlockStart: Int? = nil
        var activeHTMLBlockEnd = 0
        @inline(__always) func flushHTMLBlockRegion() {
            if let start = activeHTMLBlockStart {
                if activeHTMLBlockEnd > start {
                    htmlBlockRegions.append(start..<activeHTMLBlockEnd)
                }
                activeHTMLBlockStart = nil
            }
        }
        let type6BlockTagNames: Set<String> = [
            "address", "article", "aside", "base", "basefont", "blockquote", "body",
            "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir",
            "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
            "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
            "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem",
            "nav", "noframes", "ol", "optgroup", "option", "p", "param", "search",
            "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead",
            "title", "tr", "track", "ul"
        ]
        let type1BlockTagNames: Set<String> = ["pre", "script", "style", "textarea"]
        func lowerASCIIUnit(_ u: UInt16) -> UInt16 {
            (u >= 0x41 && u <= 0x5A) ? (u + 32) : u
        }
        func isHTMLTagStartChar(_ u: UInt16) -> Bool {
            (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
        }
        func isHTMLTagNameUnit(_ u: UInt16) -> Bool {
            isHTMLTagStartChar(u) || (u >= 0x30 && u <= 0x39) || u == 0x2D
        }
        func lineContainsClosingType1Tag(_ tagName: String, from start: Int, limit: Int) -> Bool {
            // R60 Q-F08: Match `</pre>`, `</script>`, `</style>`, or `</textarea>` case-insensitively.
            let target = Array(tagName.utf16)
            let needed = target.count + 3
            guard start + needed <= limit else { return false }
            var idx = start
            while idx + needed <= limit {
                if units[idx] == lt && units[idx + 1] == 0x2F && units[idx + 2 + target.count] == gt {
                    var matched = true
                    for offset in 0..<target.count {
                        if lowerASCIIUnit(units[idx + 2 + offset]) != target[offset] {
                            matched = false
                            break
                        }
                    }
                    if matched { return true }
                }
                idx += 1
            }
            return false
        }
        /// Recognizes CommonMark §4.6 HTML block openers (Type 1 `<pre>`/`<script>`/`<style>`/`<textarea>`,
        /// Type 6 standard block tags, and Type 7 complete standalone open/close tags when not interrupting
        /// a paragraph) so literal backticks or fences inside HTML blocks are never misinterpreted (Q27-06, R60 Q-F08).
        func matchHTMLBlockOpener(at contentStart: Int, lineEnd: Int, canStartType7: Bool) -> HTMLBlockKind {
            guard contentStart + 2 < lineEnd, units[contentStart] == lt else { return .none }
            var pos = contentStart + 1
            let isClosing = (units[pos] == 0x2F)
            if isClosing { pos += 1 }
            guard pos < lineEnd, isHTMLTagStartChar(units[pos]) else { return .none }
            let nameStart = pos
            pos += 1
            while pos < lineEnd && isHTMLTagNameUnit(units[pos]) { pos += 1 }
            let nameLen = pos - nameStart
            guard nameLen <= 16 else { return .none }
            var lowered: [UInt16] = []
            lowered.reserveCapacity(nameLen)
            for idx in nameStart..<pos { lowered.append(lowerASCIIUnit(units[idx])) }
            let tagName = String(utf16CodeUnits: lowered, count: lowered.count)

            let atLineEnd = (pos == lineEnd) || (pos + 1 == lineEnd && units[pos] == cr)
            let nextIsWS = pos < lineEnd && (units[pos] == space || units[pos] == tab || units[pos] == cr)
            let nextIsGT = pos < lineEnd && units[pos] == gt
            let nextIsSelfClose = pos + 1 < lineEnd && units[pos] == 0x2F && units[pos + 1] == gt

            // Type 1 (`<pre>`, `<script>`, `<style>`, `<textarea>`): closes only on matching `</tag>`.
            if !isClosing && type1BlockTagNames.contains(tagName) && (atLineEnd || nextIsWS || nextIsGT) {
                return .type1Tag(tagName)
            }
            // Type 6: standard block tag followed by whitespace, EOL, `>`, or `/>`.
            if type6BlockTagNames.contains(tagName) && (atLineEnd || nextIsWS || nextIsGT || nextIsSelfClose) {
                return .blankTerminated
            }
            // Type 7: complete open or closing tag followed only by optional spaces/tabs to EOL
            // (cannot interrupt a paragraph; excludes pre/script/style/textarea).
            if canStartType7 && tagName != "pre" && tagName != "script" && tagName != "style" && tagName != "textarea" {
                var p = pos
                if isClosing {
                    while p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                    guard p < lineEnd && units[p] == gt else { return .none }
                    p += 1
                } else {
                    var validOpenTag = false
                    while p < lineEnd {
                        let wsStart = p
                        while p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                        guard p < lineEnd else { break }
                        if units[p] == gt {
                            p += 1
                            validOpenTag = true
                            break
                        }
                        if units[p] == 0x2F {
                            if p + 1 < lineEnd && units[p + 1] == gt {
                                p += 2
                                validOpenTag = true
                            }
                            break
                        }
                        guard p > wsStart, (isHTMLTagStartChar(units[p]) || units[p] == 0x5F || units[p] == 0x3A) else { break }
                        p += 1
                        while p < lineEnd && (isHTMLTagNameUnit(units[p]) || units[p] == 0x5F || units[p] == 0x3A || units[p] == 0x2E) { p += 1 }
                        let afterName = p
                        while p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                        if p < lineEnd && units[p] == 0x3D {
                            p += 1
                            while p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                            guard p < lineEnd else { break }
                            let v = units[p]
                            if v == 0x22 || v == 0x27 {
                                p += 1
                                while p < lineEnd && units[p] != v { p += 1 }
                                guard p < lineEnd else { break }
                                p += 1
                            } else {
                                let valStart = p
                                while p < lineEnd && units[p] != space && units[p] != tab && units[p] != cr
                                    && units[p] != 0x22 && units[p] != 0x27 && units[p] != 0x3D
                                    && units[p] != lt && units[p] != gt && units[p] != backtick {
                                    p += 1
                                }
                                guard p > valStart else { break }
                            }
                        } else {
                            p = afterName
                        }
                    }
                    guard validOpenTag else { return .none }
                }
                while p < lineEnd && (units[p] == space || units[p] == tab || units[p] == cr) { p += 1 }
                if p == lineEnd {
                    return .blankTerminated
                }
            }
            return .none
        }
        var canStartIndentedCode = true
        var inIndentedCode = false
        // Record exact inline-capable block regions from block parsing so Pass 2 never pairs
        // unmatched backticks across distinct list items or nested containers (Q9-11).
        var inlineRegions: [Range<Int>] = []
        var activeInlineRegionStart: Int? = nil
        var activeInlineRegionEnd = 0
        // Track structural blockquote `>` marker indices recognized by Pass 1 so HTML tag
        // tokenization skips continuation-line `>` prefixes without closing multiline tags (Q18-04).
        var blockquoteMarkerIndices: [Int] = []
        @inline(__always) func flushInlineRegion() {
            if let start = activeInlineRegionStart {
                if activeInlineRegionEnd > start {
                    inlineRegions.append(start..<activeInlineRegionEnd)
                }
                activeInlineRegionStart = nil
            }
        }

        var lineStart = 0
        if stripLeadingFrontMatter {
            let frontMatterEnd = leadingFrontMatterEndOffset(in: units)
            if frontMatterEnd > 0 {
                maskRange(0, frontMatterEnd)
                lineStart = frontMatterEnd
            }
        }
        while lineStart < count {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            var lineEnd = lineStart
            while lineEnd < count && units[lineEnd] != lf && units[lineEnd] != cr { lineEnd += 1 }
            let nextLineStart: Int
            if lineEnd < count {
                nextLineStart = (units[lineEnd] == cr && lineEnd + 1 < count && units[lineEnd + 1] == lf) ? lineEnd + 2 : lineEnd + 1
            } else {
                nextLineStart = count
            }
            ops += (lineEnd - lineStart) + 1

            // Match existing open containers from outermost to innermost.
            var p = lineStart
            var col = 0
            var virtualSpaces = 0
            var matchedDepth = 0
            while matchedDepth < containers.count {
                switch containers[matchedDepth] {
                case .blockquote:
                    var probe = p
                    var spaces = virtualSpaces
                    var probeCol = col + virtualSpaces
                    var probeVirtual = 0
                    if spaces <= 3 {
                        while probe < lineEnd && (units[probe] == space || units[probe] == tab) {
                            let adv = units[probe] == tab ? (4 - (probeCol % 4)) : 1
                            if spaces + adv > 3 { break }
                            spaces += adv
                            probeCol += adv
                            probe += 1
                        }
                        if probe < lineEnd && units[probe] == gt {
                            blockquoteMarkerIndices.append(probe)
                            p = probe + 1
                            col = probeCol + 1
                            if p < lineEnd && units[p] == space {
                                col += 1
                                p += 1
                            } else if p < lineEnd && units[p] == tab {
                                let adv = 4 - (col % 4)
                                col += 1
                                probeVirtual = max(0, adv - 1)
                                p += 1
                            }
                            virtualSpaces = probeVirtual
                            matchedDepth += 1
                            continue
                        }
                    }
                case .list(let contentCol), .footnoteDef(let contentCol):
                    if consumeContainerColumns(
                        units: units,
                        lineEnd: lineEnd,
                        pos: &p,
                        col: &col,
                        virtualSpaces: &virtualSpaces,
                        targetCol: contentCol
                    ) {
                        matchedDepth += 1
                        continue
                    }
                }
                break
            }

            // Leaving an outer container terminates any fence or HTML block comment opened inside it.
            if inFence && matchedDepth < fenceContainerDepth {
                inFence = false
                fenceChar = 0
                fenceLen = 0
                fenceContainerDepth = 0
            }
            if inBlockComment && matchedDepth < blockCommentContainerDepth {
                inBlockComment = false
                blockCommentContainerDepth = 0
            }
            if htmlBlockKind != .none && matchedDepth < htmlBlockContainerDepth {
                flushHTMLBlockRegion()
                htmlBlockKind = .none
                htmlBlockContainerDepth = 0
                canStartIndentedCode = true
            }

            // Measure indentation remaining inside matched containers (including carried tab virtualSpaces).
            func measureRemainingIndent(from pos: Int, startCol: Int, startVirtual: Int) -> (indentCols: Int, contentStart: Int, endCol: Int) {
                var c = pos
                var curCol = startCol + startVirtual
                var ind = startVirtual
                while c < lineEnd {
                    let u = units[c]
                    if u == space {
                        ind += 1; curCol += 1; c += 1
                    } else if u == tab {
                        let adv = 4 - (curCol % 4)
                        ind += adv; curCol += adv; c += 1
                    } else {
                        break
                    }
                }
                return (ind, c, curCol)
            }

            // While inside a fence or block comment, do NOT open new nested containers.
            if inFence {
                flushInlineRegion()
                let fenceIndent = measureRemainingIndent(from: p, startCol: col, startVirtual: virtualSpaces)
                let indentCols = fenceIndent.indentCols
                let contentStart = fenceIndent.contentStart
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
                    fenceContainerDepth = 0
                    canStartIndentedCode = true
                }
                lineStart = nextLineStart
                continue
            }

            if inBlockComment {
                flushInlineRegion()
                if let closeEnd = findCommentClose(from: lineStart, limit: lineEnd) {
                    maskRange(lineStart, closeEnd)
                    inBlockComment = false
                    blockCommentContainerDepth = 0
                } else {
                    maskRange(lineStart, lineEnd)
                }
                lineStart = nextLineStart
                continue
            }

            if htmlBlockKind != .none {
                flushInlineRegion()
                let htmlCheck = measureRemainingIndent(from: p, startCol: col, startVirtual: virtualSpaces)
                let htmlIsBlank = (htmlCheck.contentStart == lineEnd) || (htmlCheck.contentStart + 1 == lineEnd && units[htmlCheck.contentStart] == cr)
                if htmlBlockKind == .blankTerminated && htmlIsBlank {
                    flushHTMLBlockRegion()
                    htmlBlockKind = .none
                    htmlBlockContainerDepth = 0
                    if matchedDepth < containers.count {
                        containers.removeSubrange(matchedDepth..<containers.count)
                    }
                    canStartIndentedCode = true
                    inIndentedCode = false
                    lineStart = nextLineStart
                    continue
                }
                if activeHTMLBlockStart == nil {
                    activeHTMLBlockStart = lineStart
                }
                activeHTMLBlockEnd = nextLineStart
                if case .type1Tag(let openTag) = htmlBlockKind,
                   lineContainsClosingType1Tag(openTag, from: p, limit: lineEnd) {
                    flushHTMLBlockRegion()
                    htmlBlockKind = .none
                    htmlBlockContainerDepth = 0
                    canStartIndentedCode = true
                }
                lineStart = nextLineStart
                continue
            }

            let initialCheck = measureRemainingIndent(from: p, startCol: col, startVirtual: virtualSpaces)
            let isBlankLine = (initialCheck.contentStart == lineEnd) || (initialCheck.contentStart + 1 == lineEnd && units[initialCheck.contentStart] == cr)

            if isBlankLine {
                flushInlineRegion()
                // Blank lines keep list containers alive; truncate only unmatched blockquote frames.
                if matchedDepth < containers.count {
                    containers.removeSubrange(matchedDepth..<containers.count)
                }
                canStartIndentedCode = true
                inIndentedCode = false
                lineStart = nextLineStart
                continue
            }

            let hadListContainer = containers.contains { frame in
                if case .list = frame { return true }
                return false
            }

            // Truncate closed containers on non-blank lines.
            if matchedDepth < containers.count {
                containers.removeSubrange(matchedDepth..<containers.count)
                canStartIndentedCode = true
                inIndentedCode = false
            }

            // Open any new nested blockquotes or list items on this line (<= 3 spaces indent).
            var openedContainer = false
            while true {
                let m = measureRemainingIndent(from: p, startCol: col, startVirtual: virtualSpaces)
                guard m.indentCols <= 3, m.contentStart < lineEnd else { break }
                if units[m.contentStart] == gt {
                    blockquoteMarkerIndices.append(m.contentStart)
                    containers.append(.blockquote)
                    p = m.contentStart + 1
                    col = m.endCol + 1
                    virtualSpaces = 0
                    if p < lineEnd && units[p] == space {
                        col += 1
                        p += 1
                    } else if p < lineEnd && units[p] == tab {
                        let adv = 4 - (col % 4)
                        col += 1
                        virtualSpaces = max(0, adv - 1)
                        p += 1
                    }
                    openedContainer = true
                    continue
                }
                let inParagraph = activeInlineRegionStart != nil && !openedContainer
                if let listInfo = parseListMarker(
                    at: m.contentStart,
                    lineEnd: lineEnd,
                    colAtStart: m.endCol,
                    allowEmpty: !inParagraph,
                    allowOrderedNonOne: !inParagraph || hadListContainer
                ) {
                    containers.append(.list(contentCol: listInfo.contentCol))
                    p = listInfo.nextPos
                    col = listInfo.contentCol
                    virtualSpaces = 0
                    openedContainer = true
                    continue
                }
                if let footnoteInfo = parseFootnoteDefMarker(
                    at: m.contentStart,
                    lineEnd: lineEnd,
                    containerBaseCol: col
                ) {
                    containers.append(.footnoteDef(contentCol: footnoteInfo.containerCol))
                    p = footnoteInfo.nextPos
                    col = footnoteInfo.lineCol
                    virtualSpaces = 0
                    openedContainer = true
                    continue
                }
                break
            }
            if openedContainer {
                flushInlineRegion()
                canStartIndentedCode = true
                inIndentedCode = false
            }

            let finalIndent = measureRemainingIndent(from: p, startCol: col, startVirtual: virtualSpaces)
            let indentCols = finalIndent.indentCols
            let contentStart = finalIndent.contentStart

            if contentStart == lineEnd || (contentStart + 1 == lineEnd && units[contentStart] == cr) {
                flushInlineRegion()
                canStartIndentedCode = true
                lineStart = nextLineStart
                continue
            }

            // Indented code block: >= 4 columns relative to the active container after start/blank/code.
            if indentCols >= 4 && (inIndentedCode || canStartIndentedCode) {
                flushInlineRegion()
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
                flushInlineRegion()
                if let closeEnd = findCommentClose(from: contentStart + 4, limit: lineEnd) {
                    maskRange(contentStart, closeEnd)
                } else {
                    maskRange(contentStart, lineEnd)
                    inBlockComment = true
                    blockCommentContainerDepth = containers.count
                }
                canStartIndentedCode = false
                lineStart = nextLineStart
                continue
            }

            // Check fenced code block opener (` ``` ` or `~~~`, <= 3 leading spaces inside current container).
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
                        flushInlineRegion()
                        inFence = true
                        fenceChar = ch
                        fenceLen = run
                        fenceContainerDepth = containers.count
                        canStartIndentedCode = false
                        maskRange(lineStart, lineEnd)
                        lineStart = nextLineStart
                        continue
                    }
                }
            }

            // Check ATX heading (`#{1,6}` followed by space/tab/EOL), thematic break, or Setext underline
            // (all require <= 3 leading spaces relative to the active container) — each ends a paragraph
            // so a subsequent 4-space indented line opens an indented code block (S2-07).
            if indentCols <= 3 && contentStart < lineEnd {
                if isATXHeadingLine(units: units, from: contentStart, lineEnd: lineEnd) {
                    flushInlineRegion()
                    inlineRegions.append(lineStart..<nextLineStart)
                    canStartIndentedCode = true
                    lineStart = nextLineStart
                    continue
                }
                if isThematicBreakLine(units: units, from: contentStart, lineEnd: lineEnd)
                    || (!canStartIndentedCode && isSetextUnderlineLine(units: units, from: contentStart, lineEnd: lineEnd)) {
                    flushInlineRegion()
                    canStartIndentedCode = true
                    lineStart = nextLineStart
                    continue
                }
            }

            // Check CommonMark §4.6 HTML block opener (Types 6, 7, and Type 1 `<pre>`) before
            // adding the line to `inlineRegions` so literal backticks inside HTML blocks are never
            // paired as Markdown inline code spans (Q27-06).
            if indentCols <= 3 && contentStart < lineEnd && units[contentStart] == lt {
                let openedKind = matchHTMLBlockOpener(
                    at: contentStart,
                    lineEnd: lineEnd,
                    canStartType7: activeInlineRegionStart == nil
                )
                if openedKind != .none {
                    flushInlineRegion()
                    activeHTMLBlockStart = lineStart
                    activeHTMLBlockEnd = nextLineStart
                    if case .type1Tag(let openTag) = openedKind,
                       lineContainsClosingType1Tag(openTag, from: contentStart, limit: lineEnd) {
                        flushHTMLBlockRegion()
                        canStartIndentedCode = true
                    } else {
                        htmlBlockKind = openedKind
                        htmlBlockContainerDepth = containers.count
                        canStartIndentedCode = false
                    }
                    lineStart = nextLineStart
                    continue
                }
            }

            if activeInlineRegionStart == nil {
                activeInlineRegionStart = lineStart
            }
            activeInlineRegionEnd = nextLineStart
            canStartIndentedCode = false
            lineStart = nextLineStart
        }
        flushInlineRegion()
        flushHTMLBlockRegion()

        // Snapshot block-masked UTF-16 units BEFORE inline backtick masking so block-level reference
        // definitions and reference labels (`[`foo`]: cat.png`) keep literal backticks (S2-14/label-punct).
        let blockMaskedUnits = units

        // R60 Q-F07: Split recognized GFM pipe table rows into per-cell inline regions (respecting
        // escaped pipes `\|`) so unmatched backticks in separate cells never pair across cells and
        // mask images in an intervening cell, while same-cell code spans remain masked.
        let pipeUnit: UInt16 = 0x7C
        let colonUnit: UInt16 = 0x3A
        let dashUnit: UInt16 = 0x2D
        let backslashForTable: UInt16 = 0x5C

        func gfmTableCellRanges(for line: Range<Int>) -> [Range<Int>]? {
            var lo = line.lowerBound
            var hi = line.upperBound
            while hi > lo && (units[hi - 1] == lf || units[hi - 1] == cr) { hi -= 1 }
            // Strip any leading blockquote markers (`> `) on table lines inside blockquotes.
            while lo < hi {
                var p = lo
                while p < hi && (units[p] == space || units[p] == tab) { p += 1 }
                if p < hi && units[p] == gt {
                    p += 1
                    if p < hi && (units[p] == space || units[p] == tab) { p += 1 }
                    lo = p
                } else {
                    break
                }
            }
            while lo < hi && (units[lo] == space || units[lo] == tab) { lo += 1 }
            while hi > lo && (units[hi - 1] == space || units[hi - 1] == tab) { hi -= 1 }
            guard lo < hi else { return nil }

            var unescapedPipes: [Int] = []
            var idx = lo
            while idx < hi {
                if units[idx] == pipeUnit {
                    var slashes = 0
                    var s = idx - 1
                    while s >= lo && units[s] == backslashForTable {
                        slashes += 1
                        s -= 1
                    }
                    if (slashes & 1) == 0 {
                        unescapedPipes.append(idx)
                    }
                }
                idx += 1
            }
            guard !unescapedPipes.isEmpty else { return nil }

            var contentStart = lo
            var contentEnd = hi
            var interiorPipes = unescapedPipes
            if interiorPipes.first == contentStart {
                contentStart += 1
                interiorPipes.removeFirst()
            }
            if interiorPipes.last == contentEnd - 1 && contentEnd > contentStart {
                contentEnd -= 1
                interiorPipes.removeLast()
            }
            var cells: [Range<Int>] = []
            cells.reserveCapacity(interiorPipes.count + 1)
            var cellStart = contentStart
            for pipePos in interiorPipes {
                cells.append(cellStart..<pipePos)
                cellStart = pipePos + 1
            }
            cells.append(cellStart..<contentEnd)
            return cells
        }

        func isGFMDelimiterRow(_ cells: [Range<Int>]) -> Bool {
            guard !cells.isEmpty else { return false }
            for cell in cells {
                var lo = cell.lowerBound
                var hi = cell.upperBound
                while lo < hi && (units[lo] == space || units[lo] == tab) { lo += 1 }
                while hi > lo && (units[hi - 1] == space || units[hi - 1] == tab) { hi -= 1 }
                guard lo < hi else { return false }
                if units[lo] == colonUnit { lo += 1 }
                if hi > lo && units[hi - 1] == colonUnit { hi -= 1 }
                guard lo < hi else { return false }
                for k in lo..<hi {
                    if units[k] != dashUnit { return false }
                }
            }
            return true
        }

        var expandedInlineRegions: [Range<Int>] = []
        expandedInlineRegions.reserveCapacity(inlineRegions.count)
        for region in inlineRegions {
            var regionLines: [Range<Int>] = []
            var pos = region.lowerBound
            while pos < region.upperBound {
                var end = pos
                while end < region.upperBound && units[end] != lf && units[end] != cr { end += 1 }
                if end < region.upperBound {
                    end = (units[end] == cr && end + 1 < region.upperBound && units[end + 1] == lf) ? end + 2 : end + 1
                }
                regionLines.append(pos..<end)
                pos = end
            }
            guard regionLines.count >= 2 else {
                expandedInlineRegions.append(region)
                continue
            }
            var nonTableStart: Int? = nil
            var li = 0
            while li < regionLines.count {
                if li + 1 < regionLines.count,
                   let headerCells = gfmTableCellRanges(for: regionLines[li]),
                   let delimCells = gfmTableCellRanges(for: regionLines[li + 1]),
                   headerCells.count == delimCells.count,
                   isGFMDelimiterRow(delimCells) {
                    if let pendingStart = nonTableStart {
                        expandedInlineRegions.append(pendingStart..<regionLines[li].lowerBound)
                        nonTableStart = nil
                    }
                    for cell in headerCells where cell.lowerBound < cell.upperBound {
                        expandedInlineRegions.append(cell)
                    }
                    li += 2
                    while li < regionLines.count,
                          let rowCells = gfmTableCellRanges(for: regionLines[li]) {
                        for cell in rowCells where cell.lowerBound < cell.upperBound {
                            expandedInlineRegions.append(cell)
                        }
                        li += 1
                    }
                    continue
                }
                if nonTableStart == nil {
                    nonTableStart = regionLines[li].lowerBound
                }
                li += 1
            }
            if let pendingStart = nonTableStart {
                expandedInlineRegions.append(pendingStart..<region.upperBound)
            }
        }
        inlineRegions = expandedInlineRegions

        // Pass 2 (strictly O(N)): Mask inline code spans (`...`) scoped strictly within individual
        // inline-capable blocks (never spanning across blank lines, ATX headings, thematic breaks,
        // Setext underlines, or separate GFM table cells) and respecting raw HTML tags + HTML comments left-to-right (S2-08, R60 Q-F07).
        let backslashUnit: UInt16 = 0x5C
        let gtUnit: UInt16 = 0x3E
        let dQuoteUnit: UInt16 = 0x22
        let sQuoteUnit: UInt16 = 0x27
        let eqUnit: UInt16 = 0x3D
        let slashUnit: UInt16 = 0x2F

        func isHTMLTagNameStart(_ u: UInt16) -> Bool {
            (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
        }
        func isHTMLTagNameChar(_ u: UInt16) -> Bool {
            isHTMLTagNameStart(u) || (u >= 0x30 && u <= 0x39) || u == 0x2D
        }
        func isHTMLAttrNameStart(_ u: UInt16) -> Bool {
            isHTMLTagNameStart(u) || u == 0x5F || u == 0x3A
        }
        func isHTMLAttrNameChar(_ u: UInt16) -> Bool {
            isHTMLAttrNameStart(u) || (u >= 0x30 && u <= 0x39) || u == 0x2E || u == 0x2D
        }
        func isHTMLSpace(_ u: UInt16) -> Bool {
            u == space || u == tab || u == lf || u == cr
        }

        let bqMarkerSet = Set(blockquoteMarkerIndices)
        func isHTMLSpaceOrBQMarker(_ idx: Int) -> Bool {
            isHTMLSpace(units[idx]) || bqMarkerSet.contains(idx)
        }

        /// Matches a CommonMark raw HTML open/closing tag starting at `start` (`<`) within `[start..<limit]`,
        /// returning the index immediately after `>` so backticks inside quoted HTML attributes never open
        /// a Markdown code span (S2-08, Q18-04).
        func matchRawHTMLTagEnd(from start: Int, limit: Int) -> Int? {
            guard start + 2 < limit, units[start] == lt else { return nil }
            var p = start + 1
            if units[p] == slashUnit {
                p += 1
                guard p < limit, isHTMLTagNameStart(units[p]) else { return nil }
                p += 1
                while p < limit && isHTMLTagNameChar(units[p]) { p += 1 }
                while p < limit && isHTMLSpaceOrBQMarker(p) { p += 1 }
                guard p < limit && units[p] == gtUnit && !bqMarkerSet.contains(p) else { return nil }
                return p + 1
            }
            guard isHTMLTagNameStart(units[p]) else { return nil }
            p += 1
            while p < limit && isHTMLTagNameChar(units[p]) { p += 1 }
            while p < limit {
                let wsStart = p
                while p < limit && isHTMLSpaceOrBQMarker(p) { p += 1 }
                guard p < limit else { return nil }
                if units[p] == gtUnit && !bqMarkerSet.contains(p) { return p + 1 }
                if units[p] == slashUnit {
                    return (p + 1 < limit && units[p + 1] == gtUnit && !bqMarkerSet.contains(p + 1)) ? (p + 2) : nil
                }
                guard p > wsStart, isHTMLAttrNameStart(units[p]) else { return nil }
                p += 1
                while p < limit && isHTMLAttrNameChar(units[p]) { p += 1 }
                let afterName = p
                while p < limit && isHTMLSpaceOrBQMarker(p) { p += 1 }
                if p < limit && units[p] == eqUnit {
                    p += 1
                    while p < limit && isHTMLSpaceOrBQMarker(p) { p += 1 }
                    guard p < limit else { return nil }
                    let v = units[p]
                    if v == dQuoteUnit || v == sQuoteUnit {
                        p += 1
                        while p < limit && units[p] != v { p += 1 }
                        guard p < limit else { return nil }
                        p += 1
                    } else {
                        let valStart = p
                        while p < limit && !isHTMLSpaceOrBQMarker(p) && units[p] != dQuoteUnit && units[p] != sQuoteUnit
                            && units[p] != eqUnit && units[p] != lt && units[p] != gtUnit && units[p] != backtick {
                            p += 1
                        }
                        guard p > valStart else { return nil }
                    }
                } else {
                    p = afterName
                }
            }
            return nil
        }

        var rawHTMLTagRanges: [Range<Int>] = []

        for region in inlineRegions {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            let paraStart = region.lowerBound
            let paraEnd = region.upperBound
            guard paraEnd > paraStart else { continue }

            // Bound inline HTML comment matching and caching strictly to the current inline region
            // so an unclosed `<!--` mid-paragraph never masks later Markdown paragraphs (Q18-05).
            var regionCommentClose = -1
            var noMoreRegionCommentClose = false

            if paraEnd > paraStart {
                // Collect ALL backtick runs inside [paraStart..<paraEnd] (including ones after '\',
                // since backslashes are literal inside code spans and can precede a closing run).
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
                let lBracketUnit: UInt16 = 0x5B
                let rBracketUnit: UInt16 = 0x5D
                let lParenUnit: UInt16 = 0x28
                var openBracketCount = 0

                var i = paraStart
                while i < paraEnd {
                    ops += 1
                    // Respect backslash-escaped punctuation (e.g. \`![cat](cat.png)\`) outside code spans!
                    if units[i] == backslashUnit && i + 1 < paraEnd && isASCIIPunctuationUnit(units[i + 1]) {
                        i += 2
                        continue
                    }
                    if units[i] == lBracketUnit {
                        openBracketCount += 1
                        i += 1
                        continue
                    }
                    if units[i] == rBracketUnit && openBracketCount > 0 {
                        openBracketCount -= 1
                        // Consume complete inline link/image destinations & quoted titles BEFORE
                        // inspecting literal backticks inside link titles (e.g. `[a](x.md "`") ![p](p.png) [b](y.md "`")`),
                        // so title backticks never pair across intervening images (Q24-07).
                        if i + 1 < paraEnd && units[i + 1] == lParenUnit,
                           let parsed = parseInlineDestinationWithEnd(units: units, openParen: i + 1, ops: &ops),
                           parsed.nextIndex <= paraEnd {
                            i = parsed.nextIndex
                            continue
                        }
                        i += 1
                        continue
                    }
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

                    if !noMoreRegionCommentClose
                        && i + 3 < paraEnd
                        && units[i] == lt && units[i + 1] == bang && units[i + 2] == dash && units[i + 3] == dash {
                        let closeEnd: Int?
                        if regionCommentClose > i + 3 {
                            closeEnd = regionCommentClose
                        } else {
                            let found = findCommentClose(from: i + 4, limit: paraEnd)
                            if let found {
                                regionCommentClose = found
                                closeEnd = found
                            } else {
                                noMoreRegionCommentClose = true
                                closeEnd = nil
                            }
                        }
                        if let end = closeEnd {
                            maskRange(i, end)
                            i = end
                            continue
                        }
                    }

                    // Consume valid raw HTML tags left-to-right BEFORE inspecting backticks inside
                    // quoted attribute values (`<img alt="`" src="x.png" title="`">`) (S2-08) and record
                    // their spans so the Markdown bracket pass skips attribute text while the HTML
                    // attribute parser still sees the unmasked tags (Q21-05).
                    if units[i] == lt, let tagEnd = matchRawHTMLTagEnd(from: i, limit: paraEnd) {
                        rawHTMLTagRanges.append(i..<tagEnd)
                        i = tagEnd
                        continue
                    }

                    i += 1
                }
            }
        }

        // Pass 2b: Inside CommonMark HTML blocks, skip Markdown backtick code-span pairing while
        // still masking HTML comments (`<!-- ... -->`) and recording raw HTML tag spans (Q27-06).
        for block in htmlBlockRegions {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            let blockStart = block.lowerBound
            let blockEnd = block.upperBound
            guard blockEnd > blockStart else { continue }
            var blockCommentClose = -1
            var noMoreBlockCommentClose = false
            var i = blockStart
            while i < blockEnd {
                ops += 1
                if i + 3 < blockEnd
                    && units[i] == lt && units[i + 1] == bang && units[i + 2] == dash && units[i + 3] == dash {
                    let closeEnd: Int?
                    if !noMoreBlockCommentClose {
                        if blockCommentClose > i + 3 {
                            closeEnd = blockCommentClose
                        } else {
                            let found = findCommentClose(from: i + 4, limit: blockEnd)
                            if let found {
                                blockCommentClose = found
                                closeEnd = found
                            } else {
                                noMoreBlockCommentClose = true
                                closeEnd = nil
                            }
                        }
                    } else {
                        closeEnd = nil
                    }
                    let maskEnd = closeEnd ?? blockEnd
                    maskRange(i, maskEnd)
                    i = maskEnd
                    continue
                }
                if units[i] == lt, let tagEnd = matchRawHTMLTagEnd(from: i, limit: blockEnd) {
                    rawHTMLTagRanges.append(i..<tagEnd)
                    i = tagEnd
                    continue
                }
                i += 1
            }
        }
        if !htmlBlockRegions.isEmpty && rawHTMLTagRanges.count > 1 {
            rawHTMLTagRanges.sort { $0.lowerBound < $1.lowerBound }
        }

        return MaskResult(
            masked: String(utf16CodeUnits: units, count: units.count),
            blockMaskedUnits: blockMaskedUnits,
            maskedUnits: units,
            blockquoteMarkerIndices: blockquoteMarkerIndices,
            rawHTMLTagRanges: rawHTMLTagRanges,
            htmlBlockRanges: htmlBlockRegions,
            operations: ops
        )
    }

    struct ScanStats {
        let matches: [(location: Int, path: String)]
        let operations: Int
    }

    /// Exposed for linear-complexity regression tests.
    static func scanImagePathMatchesForTesting(in content: String, stripLeadingFrontMatter: Bool = true) -> ScanStats {
        scanImagePathMatches(in: content, stripLeadingFrontMatter: stripLeadingFrontMatter, shouldCancel: nil)
    }

    /// Exposed for `FeedbackReproduction` so reproduction material discovery uses the exact
    /// same masked CommonMark + HTML/SVG image destination stream as preview rendering (S2-15).
    static func extractDocumentImageDestinations(in content: String, stripLeadingFrontMatter: Bool = true, shouldCancel: (() -> Bool)? = nil) -> [String] {
        let stats = scanImagePathMatches(in: content, stripLeadingFrontMatter: stripLeadingFrontMatter, shouldCancel: shouldCancel)
        if shouldCancel?() == true { return [] }
        return Array(Set(stats.matches.map(\.path))).sorted()
    }

    @inline(__always)
    private static func isASCIIPunctuationUnit(_ u: UInt16) -> Bool {
        (u >= 0x21 && u <= 0x2F)
            || (u >= 0x3A && u <= 0x40)
            || (u >= 0x5B && u <= 0x60)
            || (u >= 0x7B && u <= 0x7E)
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

    /// Code-unit key preserving canonical Unicode differences (e.g. NFD `e\u{0301}` vs NFC `é`)
    /// so Swift dictionary lookup matches JavaScript / `markdown-it` key identity (S2-19).
    static func referenceLabelKey(_ value: String) -> [UInt16] {
        Array(normalizeReferenceLabel(value).utf16)
    }

    /// Parses a CommonMark link/image destination starting at `start` (up to `limit`):
    /// - Angle-bracket form `<...>` allowing spaces and backslash escapes of ASCII punctuation (no raw `<`, `>`, or newline).
    /// - Bare form allowing balanced parentheses and backslash escapes of ASCII punctuation (never `\ `, S2-14/escaped-space).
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
                if units[p] == 0x5C && p + 1 < destLimit && isASCIIPunctuationUnit(units[p + 1]) { p += 2; continue }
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
                if u == 0x5C && p + 1 < destLimit && isASCIIPunctuationUnit(units[p + 1]) { p += 2; continue }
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

    /// Strips optional blockquote markers (`> `) from the start of a continuation line inside a multi-line label/inline link.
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

    /// Strips AT MOST `maxDepth` leading blockquote prefixes (`> ` with <= 3 leading spaces) and
    /// returns `nil` if the line starts a DEEPER nested blockquote (an extra `>` beyond `maxDepth`),
    /// preventing `[y]:\n> fake.png` from treating a new blockquote as a continuation line (S2-07).
    private static func stripBlockquoteContinuationForDef(
        units: [UInt16],
        from lineStart: Int,
        lineEnd: Int,
        maxDepth: Int
    ) -> Int? {
        var p = lineStart
        var stripped = 0
        while stripped < maxDepth && p < lineEnd {
            var q = p
            var spaces = 0
            while q < lineEnd && units[q] == 0x20 && spaces < 3 { spaces += 1; q += 1 }
            if q < lineEnd && units[q] == 0x3E {
                q += 1
                if q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) { q += 1 }
                p = q
                stripped += 1
                continue
            }
            break
        }
        var probe = p
        var ind = 0
        while probe < lineEnd && (units[probe] == 0x20 || units[probe] == 0x09) {
            ind += units[probe] == 0x09 ? 4 : 1
            if ind > 3 { break }
            probe += 1
        }
        if ind <= 3 && probe < lineEnd && units[probe] == 0x3E {
            return nil
        }
        return p
    }

    /// Strips leading container prefixes (nested blockquotes and nested list markers across arbitrary list depth)
    /// while reporting remaining column indentation (`indentCols`) and blockquote depth (`blockquoteDepth`) (S2-07).
    private static func stripContainerPrefixesForDef(
        units: [UInt16],
        from lineStart: Int,
        lineEnd: Int,
        activeBQDepth: Int,
        activeListCols: inout [Int]
    ) -> (contentStart: Int, indentCols: Int, blockquoteDepth: Int, openedContainer: Bool, isBlank: Bool) {
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09
        let cr: UInt16 = 0x0D
        let gt: UInt16 = 0x3E
        var p = lineStart
        var col = 0
        var opened = false
        var bqDepth = 0
        var virtualSpaces = 0

        // 1. Strip outer blockquote prefixes; only increasing depth opens a new container so
        // continuing `> paragraph\n> [x]: old.png` keeps paragraph state intact (Q9-12).
        while p < lineEnd {
            var q = p
            var spaces = virtualSpaces
            var qCol = col + virtualSpaces
            if spaces <= 3 {
                while q < lineEnd && (units[q] == space || units[q] == tab) {
                    let adv = units[q] == tab ? (4 - (qCol % 4)) : 1
                    if spaces + adv > 3 { break }
                    spaces += adv; qCol += adv; q += 1
                }
                if q < lineEnd && units[q] == gt {
                    p = q + 1
                    col = qCol + 1
                    virtualSpaces = 0
                    if p < lineEnd && units[p] == space {
                        col += 1
                        p += 1
                    } else if p < lineEnd && units[p] == tab {
                        let adv = 4 - (col % 4)
                        col += 1
                        virtualSpaces = max(0, adv - 1)
                        p += 1
                    }
                    bqDepth += 1
                    continue
                }
            }
            break
        }
        if bqDepth > activeBQDepth {
            opened = true
        }
        if bqDepth != activeBQDepth {
            activeListCols.removeAll(keepingCapacity: true)
        }

        // Check blank line after blockquote prefix.
        var blankProbe = p
        while blankProbe < lineEnd && (units[blankProbe] == space || units[blankProbe] == tab || units[blankProbe] == cr) {
            blankProbe += 1
        }
        if blankProbe >= lineEnd {
            return (lineEnd, 0, bqDepth, opened, true)
        }

        // 2. Match active nested list indentation columns using shared column-aware tab handling (Q18-03).
        var matchedLists = 0
        for contentCol in activeListCols {
            if consumeContainerColumns(
                units: units,
                lineEnd: lineEnd,
                pos: &p,
                col: &col,
                virtualSpaces: &virtualSpaces,
                targetCol: contentCol
            ) {
                matchedLists += 1
            } else {
                break
            }
        }
        if matchedLists < activeListCols.count {
            activeListCols.removeSubrange(matchedLists..<activeListCols.count)
        }

        // 3. Open any new nested blockquotes or list items (within <= 3 spaces of active container).
        while p < lineEnd {
            var q = p
            var ind = virtualSpaces
            var qCol = col + virtualSpaces
            while q < lineEnd && (units[q] == space || units[q] == tab) {
                let adv = units[q] == tab ? (4 - (qCol % 4)) : 1
                ind += adv; qCol += adv; q += 1
            }
            guard ind <= 3, q < lineEnd else {
                return (q, ind, bqDepth, opened, false)
            }
            let ch = units[q]
            if ch == gt {
                p = q + 1
                col = qCol + 1
                virtualSpaces = 0
                if p < lineEnd && units[p] == space {
                    col += 1
                    p += 1
                } else if p < lineEnd && units[p] == tab {
                    let adv = 4 - (col % 4)
                    col += 1
                    virtualSpaces = max(0, adv - 1)
                    p += 1
                }
                bqDepth += 1
                opened = true
                continue
            }
            // Unordered list marker `-`, `*`, `+` followed by space/tab (unless the line is a thematic break, S5-17).
            if (ch == 0x2D || ch == 0x2A || ch == 0x2B),
               !isThematicBreakLine(units: units, from: q, lineEnd: lineEnd),
               q + 1 < lineEnd, (units[q + 1] == space || units[q + 1] == tab) {
                var wsPos = q + 1
                var wsCols = 0
                var curCol = qCol + 1
                while wsPos < lineEnd && (units[wsPos] == space || units[wsPos] == tab) {
                    let adv = units[wsPos] == tab ? (4 - (curCol % 4)) : 1
                    if wsCols + adv > 4 { break }
                    wsCols += adv; curCol += adv; wsPos += 1
                }
                let contentCol = qCol + 1 + max(1, wsCols)
                activeListCols.append(contentCol)
                p = wsPos
                col = contentCol
                virtualSpaces = 0
                opened = true
                continue
            }
            // Ordered list marker `1.` or `1)` followed by space/tab.
            if ch >= 0x30 && ch <= 0x39 {
                var d = q
                while d < lineEnd && d - q < 9 && units[d] >= 0x30 && units[d] <= 0x39 { d += 1 }
                if d < lineEnd && (units[d] == 0x2E || units[d] == 0x29),
                   d + 1 < lineEnd, (units[d + 1] == space || units[d + 1] == tab) {
                    let markerWidth = (d + 1) - q
                    var wsPos = d + 1
                    var wsCols = 0
                    var curCol = qCol + markerWidth
                    while wsPos < lineEnd && (units[wsPos] == space || units[wsPos] == tab) {
                        let adv = units[wsPos] == tab ? (4 - (curCol % 4)) : 1
                        if wsCols + adv > 4 { break }
                        wsCols += adv; curCol += adv; wsPos += 1
                    }
                    let contentCol = qCol + markerWidth + max(1, wsCols)
                    activeListCols.append(contentCol)
                    p = wsPos
                    col = contentCol
                    opened = true
                    continue
                }
            }
            return (q, ind, bqDepth, opened, false)
        }
        return (p, 0, bqDepth, opened, true)
    }

    /// Returns true if `units[start..<lineEnd]` is a valid CommonMark ATX heading:
    /// 1 to 6 `#` characters followed by end-of-line, space (`0x20`), or tab (`0x09`) (S2-07).
    private static func isATXHeadingLine(units: [UInt16], from start: Int, lineEnd: Int) -> Bool {
        guard start < lineEnd, units[start] == 0x23 else { return false }
        var p = start
        while p < lineEnd && units[p] == 0x23 && (p - start) < 7 { p += 1 }
        let hashes = p - start
        guard hashes >= 1 && hashes <= 6 else { return false }
        if p == lineEnd { return true }
        return units[p] == 0x20 || units[p] == 0x09 || units[p] == 0x0D
    }

    /// Returns true if `units[start..<lineEnd]` is a CommonMark thematic break (`***`, `---`, `___`,
    /// with at least 3 matching markers and only optional spaces/tabs interspersed, S5-17).
    private static func isThematicBreakLine(units: [UInt16], from start: Int, lineEnd: Int) -> Bool {
        guard start < lineEnd else { return false }
        let marker = units[start]
        guard marker == 0x2A || marker == 0x2D || marker == 0x5F else { return false } // * - _
        var count = 0
        var p = start
        while p < lineEnd {
            let u = units[p]
            if u == marker {
                count += 1
            } else if u != 0x20 && u != 0x09 {
                return false
            }
            p += 1
        }
        return count >= 3
    }

    /// Returns true if `units[start..<lineEnd]` is a CommonMark Setext heading underline
    /// (one or more `=` or `-`, followed only by optional spaces/tabs, S5-17).
    private static func isSetextUnderlineLine(units: [UInt16], from start: Int, lineEnd: Int) -> Bool {
        guard start < lineEnd else { return false }
        let marker = units[start]
        guard marker == 0x3D || marker == 0x2D else { return false } // = or -
        var p = start
        while p < lineEnd && units[p] == marker { p += 1 }
        while p < lineEnd && (units[p] == 0x20 || units[p] == 0x09) { p += 1 }
        return p == lineEnd
    }

    /// Single-pass O(N) CommonMark reference definition collector supporting blockquotes, nested list items,
    /// paragraph-continuation exclusion (`S2-13`), valid optional title + trailing-whitespace validation (`S2-13`),
    /// single entity decoding (`S2-18`), and UTF-16 code-unit keying (`S2-19`).
    static func collectReferenceDefinitions(
        units: [UInt16],
        ops: inout Int,
        shouldCancel: (() -> Bool)?
    ) -> [[UInt16]: String] {
        collectReferenceDefinitionsWithRanges(units: units, ops: &ops, shouldCancel: shouldCancel).definitions
    }

    static func collectReferenceDefinitionsWithRanges(
        units: [UInt16],
        ops: inout Int,
        shouldCancel: (() -> Bool)?
    ) -> (definitions: [[UInt16]: String], consumedRanges: [Range<Int>]) {
        let len = units.count
        var definitions: [[UInt16]: String] = [:]
        var consumedRanges: [Range<Int>] = []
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

        func parseOptionalDefinitionTitle(from titleStart: Int, initialLineEnd: Int, maxBQDepth: Int) -> Int? {
            guard titleStart < initialLineEnd else { return nil }
            let open = units[titleStart]
            let close: UInt16
            if open == 0x22 { close = 0x22 }
            else if open == 0x27 { close = 0x27 }
            else if open == 0x28 { close = 0x29 }
            else { return nil }

            var p = titleStart + 1
            var curEnd = initialLineEnd
            let limit = min(len, titleStart + maxCandidateUnits)
            while p < limit {
                ops += 1
                if p == curEnd {
                    let afterNL = advancePastNewline(from: curEnd)
                    if afterNL >= len { return nil }
                    let nextEnd = findLineEnd(from: afterNL)
                    guard let stripped = stripBlockquoteContinuationForDef(units: units, from: afterNL, lineEnd: nextEnd, maxDepth: maxBQDepth) else {
                        return nil
                    }
                    var nonWS = stripped
                    while nonWS < nextEnd && isHorizontalWS(units[nonWS]) { nonWS += 1 }
                    if nonWS >= nextEnd { return nil }
                    p = stripped
                    curEnd = nextEnd
                    continue
                }
                let ch = units[p]
                if ch == backslash && p + 1 < curEnd && isASCIIPunctuationUnit(units[p + 1]) {
                    p += 2
                    continue
                }
                if open == 0x28 && ch == 0x28 { return nil }
                if ch == close {
                    var tail = p + 1
                    while tail < curEnd && isHorizontalWS(units[tail]) { tail += 1 }
                    return tail == curEnd ? curEnd : nil
                }
                p += 1
            }
            return nil
        }

        var activeBQDepth = 0
        var activeListCols: [Int] = []
        var canStartDef = true
        var lineStart = 0
        while lineStart < len {
            if (ops & 0x3FF) == 0, shouldCancel?() == true { break }
            ops += 1
            let lineEnd = findLineEnd(from: lineStart)
            let nextLineStart = advancePastNewline(from: lineEnd)
            let stripped = stripContainerPrefixesForDef(
                units: units,
                from: lineStart,
                lineEnd: lineEnd,
                activeBQDepth: activeBQDepth,
                activeListCols: &activeListCols
            )
            if stripped.isBlank {
                activeBQDepth = stripped.blockquoteDepth
                canStartDef = true
                lineStart = nextLineStart
                continue
            }
            if stripped.openedContainer {
                activeBQDepth = stripped.blockquoteDepth
                canStartDef = true
            } else if canStartDef || stripped.blockquoteDepth >= activeBQDepth {
                activeBQDepth = stripped.blockquoteDepth
            }
            let contentStart = stripped.contentStart
            let defBQDepth = stripped.blockquoteDepth

            if stripped.indentCols >= 4 {
                lineStart = nextLineStart
                continue
            }

            if contentStart < lineEnd {
                if isATXHeadingLine(units: units, from: contentStart, lineEnd: lineEnd)
                    || isThematicBreakLine(units: units, from: contentStart, lineEnd: lineEnd)
                    || (!canStartDef && isSetextUnderlineLine(units: units, from: contentStart, lineEnd: lineEnd)) {
                    activeBQDepth = stripped.blockquoteDepth
                    canStartDef = true
                    lineStart = nextLineStart
                    continue
                }
            }

            guard canStartDef, contentStart < lineEnd, units[contentStart] == lBracket else {
                canStartDef = false
                lineStart = nextLineStart
                continue
            }

            var labelUnits: [UInt16] = []
            labelUnits.reserveCapacity(64)
            var p = contentStart + 1
            var labelCodePoints = 0
            var foundCloseColon = -1
            var curLineEnd = lineEnd
            while p < len {
                ops += 1
                if p == curLineEnd {
                    guard labelCodePoints < maxReferenceLabelCodePoints else { break }
                    let afterNL = advancePastNewline(from: curLineEnd)
                    if afterNL >= len { break }
                    let nextEnd = findLineEnd(from: afterNL)
                    guard let nextContent = stripBlockquoteContinuationForDef(units: units, from: afterNL, lineEnd: nextEnd, maxDepth: defBQDepth) else {
                        break
                    }
                    var nonWS = nextContent
                    while nonWS < nextEnd && isHorizontalWS(units[nonWS]) { nonWS += 1 }
                    if nonWS >= nextEnd { break }
                    labelUnits.append(space)
                    labelCodePoints += 1
                    p = nextContent
                    curLineEnd = nextEnd
                    continue
                }
                let ch = units[p]
                if ch == rBracket {
                    if p + 1 < curLineEnd && units[p + 1] == colon {
                        foundCloseColon = p + 1
                    }
                    break
                }
                if ch == lBracket {
                    break
                }
                if ch == backslash && p + 1 < curLineEnd {
                    let nextUnit = units[p + 1]
                    let isSurrogatePair = (nextUnit >= 0xD800 && nextUnit <= 0xDBFF)
                        && (p + 2 < curLineEnd)
                        && (units[p + 2] >= 0xDC00 && units[p + 2] <= 0xDFFF)
                    guard labelCodePoints + 2 <= maxReferenceLabelCodePoints else { break }
                    labelUnits.append(ch)
                    labelUnits.append(nextUnit)
                    if isSurrogatePair {
                        labelUnits.append(units[p + 2])
                        p += 3
                    } else {
                        p += 2
                    }
                    labelCodePoints += 2
                    continue
                }
                guard labelCodePoints < maxReferenceLabelCodePoints else { break }
                if ch >= 0xD800 && ch <= 0xDBFF && p + 1 < curLineEnd && units[p + 1] >= 0xDC00 && units[p + 1] <= 0xDFFF {
                    labelUnits.append(ch)
                    labelUnits.append(units[p + 1])
                    p += 2
                } else {
                    labelUnits.append(ch)
                    p += 1
                }
                labelCodePoints += 1
            }

            guard foundCloseColon >= 0, !labelUnits.isEmpty else {
                canStartDef = false
                lineStart = nextLineStart
                continue
            }

            let rawLabel = String(utf16CodeUnits: labelUnits, count: labelUnits.count)
            let key = referenceLabelKey(rawLabel)
            guard !key.isEmpty else {
                canStartDef = false
                lineStart = nextLineStart
                continue
            }

            var destPos = foundCloseColon + 1
            var destLineEnd = curLineEnd
            while destPos < destLineEnd && isHorizontalWS(units[destPos]) { destPos += 1 }
            if destPos == destLineEnd {
                let afterNL = advancePastNewline(from: destLineEnd)
                if afterNL < len {
                    let nextEnd = findLineEnd(from: afterNL)
                    if var nextContent = stripBlockquoteContinuationForDef(units: units, from: afterNL, lineEnd: nextEnd, maxDepth: defBQDepth) {
                        while nextContent < nextEnd && isHorizontalWS(units[nextContent]) { nextContent += 1 }
                        if nextContent < nextEnd {
                            destPos = nextContent
                            destLineEnd = nextEnd
                        }
                    }
                }
            }

            guard destPos < destLineEnd,
                  let parsed = parseCommonMarkDestination(
                    units: units,
                    from: destPos,
                    limit: destLineEnd,
                    stopAtUnbalancedClosingParen: false,
                    ops: &ops
                  ) else {
                canStartDef = false
                lineStart = nextLineStart
                continue
            }

            var afterDest = parsed.nextIndex
            let hadWS = afterDest < destLineEnd && isHorizontalWS(units[afterDest])
            while afterDest < destLineEnd && isHorizontalWS(units[afterDest]) { afterDest += 1 }

            var consumedLineEnd = destLineEnd
            if afterDest < destLineEnd {
                guard hadWS,
                      let titleClosedEnd = parseOptionalDefinitionTitle(from: afterDest, initialLineEnd: destLineEnd, maxBQDepth: defBQDepth) else {
                    canStartDef = false
                    lineStart = nextLineStart
                    continue
                }
                consumedLineEnd = titleClosedEnd
            } else {
                let afterNL = advancePastNewline(from: destLineEnd)
                if afterNL < len {
                    let nextEnd = findLineEnd(from: afterNL)
                    if var nextTitleStart = stripBlockquoteContinuationForDef(units: units, from: afterNL, lineEnd: nextEnd, maxDepth: defBQDepth) {
                        while nextTitleStart < nextEnd && isHorizontalWS(units[nextTitleStart]) { nextTitleStart += 1 }
                        if nextTitleStart < nextEnd,
                           let titleClosedEnd = parseOptionalDefinitionTitle(from: nextTitleStart, initialLineEnd: nextEnd, maxBQDepth: defBQDepth) {
                            consumedLineEnd = titleClosedEnd
                        }
                    }
                }
            }

            let dest = parsed.destination
            if !dest.isEmpty && definitions[key] == nil {
                definitions[key] = dest
            }
            consumedRanges.append(lineStart..<consumedLineEnd)
            canStartDef = true
            lineStart = advancePastNewline(from: consumedLineEnd)
        }

        return (definitions, consumedRanges)
    }

    private static func scanImagePathMatches(
        in content: String,
        stripLeadingFrontMatter: Bool = true,
        shouldCancel: (() -> Bool)?
    ) -> ScanStats {
        // Fast path: every Markdown (`![...]`) and HTML/SVG (`<img`, `<source`, `<image`) image
        // syntax requires either ASCII `!` (0x21) or `<` (0x3C). Checking contiguous UTF-8 bytes
        // with `memchr` avoids a 40 MB UTF-16 copy and full CommonMark scan on large prose files.
        let mayContainImageSyntax: Bool = {
            if let fastResult = content.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
                guard let base = buf.baseAddress, buf.count > 0 else { return false }
                return memchr(base, 0x21, buf.count) != nil || memchr(base, 0x3C, buf.count) != nil
            }) {
                return fastResult
            }
            for byte in content.utf8 {
                if byte == 0x21 || byte == 0x3C { return true }
            }
            return false
        }()
        if !mayContainImageSyntax {
            return ScanStats(matches: [], operations: 0)
        }
        let maskResult = maskCodeAndCommentsWithStats(
            content,
            stripLeadingFrontMatter: stripLeadingFrontMatter,
            shouldCancel: shouldCancel
        )
        var ops = maskResult.operations
        var pathMatches: [(location: Int, path: String)] = []

        let blockUnits = maskResult.blockMaskedUnits
        var units = maskResult.maskedUnits
        let len = units.count
        // Q29-07: Exclude CommonMark HTML block bodies (e.g. `<pre>![example](a.png)</pre>`)
        // from Markdown reference-definition and bracket scanning while leaving the HTML/SVG pass
        // (`htmlUnits`) intact so genuine `<img src="...">` / `<svg><image>` tags still work.
        let markdownDefUnits: [UInt16]
        if maskResult.htmlBlockRanges.isEmpty {
            markdownDefUnits = blockUnits
        } else {
            var maskedForDefs = blockUnits
            for block in maskResult.htmlBlockRanges {
                let lo = max(0, block.lowerBound)
                let hi = min(maskedForDefs.count, block.upperBound)
                var idx = lo
                while idx < hi {
                    let ch = maskedForDefs[idx]
                    if ch != 0x0A && ch != 0x0D {
                        maskedForDefs[idx] = 0x20
                    }
                    idx += 1
                }
            }
            markdownDefUnits = maskedForDefs
        }
        let defResult = collectReferenceDefinitionsWithRanges(units: markdownDefUnits, ops: &ops, shouldCancel: shouldCancel)
        let definitions = defResult.definitions
        if !defResult.consumedRanges.isEmpty {
            for range in defResult.consumedRanges {
                for idx in range where units[idx] != 0x0A && units[idx] != 0x0D {
                    units[idx] = 0x20
                }
            }
        }

        let bang: UInt16 = 0x21
        let lBracket: UInt16 = 0x5B
        let rBracket: UInt16 = 0x5D
        let lParen: UInt16 = 0x28
        let backslash: UInt16 = 0x5C
        let lf: UInt16 = 0x0A
        let cr: UInt16 = 0x0D
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09

        /// Scans a CommonMark reference label starting right after `[` up to its closing `]` using
        /// `blockUnits` (so literal backticks inside `[label]` survive), bounding strictly by
        /// CommonMark's 999 Unicode code points while checking the closing `]` separately (R60 Q-F09).
        func scanReferenceLabel(from start: Int) -> (text: String, closeIndex: Int)? {
            var out: [UInt16] = []
            var k = start
            var codePoints = 0
            while k < len {
                ops += 1
                let ch = blockUnits[k]
                if ch == rBracket {
                    return (String(utf16CodeUnits: out, count: out.count), k)
                }
                if ch == lBracket {
                    return nil
                }
                if ch == backslash && k + 1 < len {
                    let nextUnit = blockUnits[k + 1]
                    if nextUnit == lf || nextUnit == cr {
                        guard codePoints < maxReferenceLabelCodePoints else { return nil }
                        out.append(ch)
                        codePoints += 1
                        k += 1
                        continue
                    }
                    let isSurrogatePair = (nextUnit >= 0xD800 && nextUnit <= 0xDBFF)
                        && (k + 2 < len)
                        && (blockUnits[k + 2] >= 0xDC00 && blockUnits[k + 2] <= 0xDFFF)
                    guard codePoints + 2 <= maxReferenceLabelCodePoints else { return nil }
                    out.append(ch)
                    out.append(nextUnit)
                    if isSurrogatePair {
                        out.append(blockUnits[k + 2])
                        k += 3
                    } else {
                        k += 2
                    }
                    codePoints += 2
                    continue
                }
                if ch == lf || ch == cr {
                    guard codePoints < maxReferenceLabelCodePoints else { return nil }
                    let afterNL = (ch == cr && k + 1 < len && blockUnits[k + 1] == lf) ? k + 2 : k + 1
                    var nextEnd = afterNL
                    while nextEnd < len && blockUnits[nextEnd] != lf && blockUnits[nextEnd] != cr { nextEnd += 1 }
                    let stripped = stripBlockquoteContinuationPrefix(units: blockUnits, from: afterNL, lineEnd: nextEnd)
                    var nonWS = stripped
                    while nonWS < nextEnd && (blockUnits[nonWS] == space || blockUnits[nonWS] == tab) { nonWS += 1 }
                    if nonWS >= nextEnd { return nil }
                    out.append(space)
                    codePoints += 1
                    k = stripped
                    continue
                }
                guard codePoints < maxReferenceLabelCodePoints else { return nil }
                if ch >= 0xD800 && ch <= 0xDBFF && k + 1 < len && blockUnits[k + 1] >= 0xDC00 && blockUnits[k + 1] <= 0xDFFF {
                    out.append(ch)
                    out.append(blockUnits[k + 1])
                    k += 2
                } else {
                    out.append(ch)
                    k += 1
                }
                codePoints += 1
            }
            return nil
        }

        /// Extracts collapsed/shortcut label text from `blockUnits[start..<end]` while stripping
        /// blockquote continuation prefixes (`> `) on continuation lines (S2-14/quoted-short).
        func extractLabelText(from start: Int, to end: Int) -> String {
            var out: [UInt16] = []
            out.reserveCapacity(end - start)
            var k = start
            while k < end {
                let ch = blockUnits[k]
                if ch == lf || ch == cr {
                    let afterNL = (ch == cr && k + 1 < end && blockUnits[k + 1] == lf) ? k + 2 : k + 1
                    let stripped = stripBlockquoteContinuationPrefix(units: blockUnits, from: afterNL, lineEnd: end)
                    out.append(space)
                    k = stripped
                    continue
                }
                out.append(ch)
                k += 1
            }
            return String(utf16CodeUnits: out, count: out.count)
        }

        let rawHTMLTagRanges = maskResult.rawHTMLTagRanges
        let htmlBlockRanges = maskResult.htmlBlockRanges
        var rawTagIdx = 0
        var htmlBlockIdx = 0
        var bracketStack: [(index: Int, isImage: Bool)] = []
        var consumedMarkdownInlineParenRanges: [Range<Int>] = []
        var lineHasContent = false
        var i = 0
        while i < len {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            ops += 1
            while htmlBlockIdx < htmlBlockRanges.count && htmlBlockRanges[htmlBlockIdx].upperBound <= i {
                htmlBlockIdx += 1
            }
            if htmlBlockIdx < htmlBlockRanges.count && i >= htmlBlockRanges[htmlBlockIdx].lowerBound && i < htmlBlockRanges[htmlBlockIdx].upperBound {
                // Q29-07: Skip entire CommonMark HTML block regions in the Markdown bracket pass
                // so literal Markdown inside `<pre>...</pre>` or `<div>...</div>` never consumes
                // image slots or reproduction references, while keeping `htmlUnits` intact for HTML tags.
                bracketStack.removeAll(keepingCapacity: true)
                lineHasContent = false
                i = htmlBlockRanges[htmlBlockIdx].upperBound
                htmlBlockIdx += 1
                continue
            }
            while rawTagIdx < rawHTMLTagRanges.count && rawHTMLTagRanges[rawTagIdx].upperBound <= i {
                rawTagIdx += 1
            }
            if rawTagIdx < rawHTMLTagRanges.count && i >= rawHTMLTagRanges[rawTagIdx].lowerBound && i < rawHTMLTagRanges[rawTagIdx].upperBound {
                // Skip raw HTML tag spans in the Markdown bracket pass so Markdown image examples
                // inside HTML attributes (e.g. `<span title="![demo](example.png)">`) never displace
                // real images, while leaving the unmasked tags intact for the HTML/SVG pass (Q21-05).
                lineHasContent = true
                i = rawHTMLTagRanges[rawTagIdx].upperBound
                rawTagIdx += 1
                continue
            }
            let u = units[i]
            let rawU = blockUnits[i]

            if u == lf || u == cr {
                if !lineHasContent {
                    bracketStack.removeAll(keepingCapacity: true)
                }
                lineHasContent = false
                if u == cr && i + 1 < len && units[i + 1] == lf {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            // Check raw block-masked units (before inline code masking) so lines containing only
            // an inline code span inside multi-line alt text do not look blank (S5-19).
            if rawU != space && rawU != tab && rawU != cr && rawU != 0x3E {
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
                    var parsedOuterImage = false
                    var nextScanIndex: Int? = nil
                    if closeBracket + 1 < len && blockUnits[closeBracket + 1] == lParen {
                        if let parsed = parseInlineDestinationWithEnd(units: blockUnits, openParen: closeBracket + 1, ops: &ops) {
                            parsedOuterImage = true
                            pathMatches.append((opener.index, parsed.destination))
                            consumedMarkdownInlineParenRanges.append((closeBracket + 1)..<parsed.nextIndex)
                            nextScanIndex = parsed.nextIndex
                        }
                    } else {
                        func altWithinReferenceLabelCodePointLimit() -> Bool {
                            var cp = 0
                            var uIdx = altStart
                            while uIdx < closeBracket {
                                if cp >= maxReferenceLabelCodePoints { return false }
                                let u = blockUnits[uIdx]
                                if u >= 0xD800 && u <= 0xDBFF
                                    && uIdx + 1 < closeBracket
                                    && blockUnits[uIdx + 1] >= 0xDC00 && blockUnits[uIdx + 1] <= 0xDFFF {
                                    uIdx += 2
                                } else {
                                    uIdx += 1
                                }
                                cp += 1
                            }
                            return true
                        }
                        var handledExplicitRef = false
                        if closeBracket + 1 < len && blockUnits[closeBracket + 1] == lBracket,
                           let scanned = scanReferenceLabel(from: closeBracket + 2) {
                            handledExplicitRef = true
                            let labelSource: String?
                            if scanned.text.isEmpty {
                                labelSource = altWithinReferenceLabelCodePointLimit()
                                    ? extractLabelText(from: altStart, to: closeBracket)
                                    : nil
                            } else {
                                labelSource = scanned.text
                            }
                            if let labelSource {
                                let key = referenceLabelKey(labelSource)
                                if let path = definitions[key] {
                                    parsedOuterImage = true
                                    pathMatches.append((opener.index, path))
                                    nextScanIndex = scanned.closeIndex + 1
                                }
                            }
                        }
                        if !handledExplicitRef && altWithinReferenceLabelCodePointLimit() {
                            let altText = extractLabelText(from: altStart, to: closeBracket)
                            let key = referenceLabelKey(altText)
                            if let path = definitions[key] {
                                parsedOuterImage = true
                                pathMatches.append((opener.index, path))
                            }
                        }
                    }
                    if parsedOuterImage {
                        // R43 F-06: Nested image tokens inside an outer image's alt text provide
                        // alt text only in CommonMark / markdown-it (no inner `<img>` is rendered),
                        // so drop nested matches wholly inside `altStart..<closeBracket` and mask
                        // any raw HTML inside the alt range while preserving inner images of
                        // ordinary links (`[![icon](icon.png)](page.md)`) and failed outer images.
                        let outerMatch = pathMatches.removeLast()
                        while let prev = pathMatches.last,
                              prev.location >= altStart && prev.location < closeBracket {
                            pathMatches.removeLast()
                        }
                        pathMatches.append(outerMatch)
                        if altStart < closeBracket {
                            consumedMarkdownInlineParenRanges.append(altStart..<closeBracket)
                        }
                    }
                    if let nextIdx = nextScanIndex {
                        i = nextIdx
                        continue
                    }
                } else if i + 1 < len && blockUnits[i + 1] == lParen {
                    // Consume a valid inline link's destination and title (e.g. `![See [docs](ref.md "a]")](chart.png)`
                    // or `[docs](guide.md '<img src="example.png">')`) and mask the consumed paren span before the
                    // HTML tokenizer runs so HTML examples inside link titles never extract spurious images (Q12-16, Q20-07).
                    if let parsed = parseInlineDestinationWithEnd(units: blockUnits, openParen: i + 1, ops: &ops) {
                        consumedMarkdownInlineParenRanges.append((i + 1)..<parsed.nextIndex)
                        i = parsed.nextIndex
                        continue
                    }
                }
                i += 1
                continue
            }
            i += 1
        }

        // Mask consumed Markdown inline destination/title ranges (preserving line endings & exact
        // source offsets) so literal `<img ...>` inside link/image titles cannot displace real images (Q20-07).
        // R46 F-07: Sort and merge overlapping/nested intervals first so deeply nested image alt
        // text (`![![...](a.png)](a.png)`) visits each UTF-16 code unit at most once (strict O(N))
        // and respects cancellation + operation accounting.
        let htmlUnits: [UInt16]
        if consumedMarkdownInlineParenRanges.isEmpty {
            htmlUnits = units
        } else {
            let sortedRanges = consumedMarkdownInlineParenRanges.sorted {
                if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
                return $0.upperBound < $1.upperBound
            }
            var mergedRanges: [Range<Int>] = []
            mergedRanges.reserveCapacity(sortedRanges.count)
            for rawRange in sortedRanges {
                let lo = max(0, rawRange.lowerBound)
                let hi = min(units.count, rawRange.upperBound)
                guard lo < hi else { continue }
                if let last = mergedRanges.last, lo <= last.upperBound {
                    if hi > last.upperBound {
                        mergedRanges[mergedRanges.count - 1] = last.lowerBound..<hi
                    }
                } else {
                    mergedRanges.append(lo..<hi)
                }
            }
            var masked = units
            var cancelledDuringMask = false
            for range in mergedRanges {
                var idx = range.lowerBound
                let hi = range.upperBound
                while idx < hi {
                    if (ops & 0x3FFF) == 0, shouldCancel?() == true {
                        cancelledDuringMask = true
                        break
                    }
                    ops += 1
                    let ch = masked[idx]
                    if ch != 0x0A && ch != 0x0D {
                        masked[idx] = 0x20
                    }
                    idx += 1
                }
                if cancelledDuringMask { break }
            }
            htmlUnits = masked
        }

        // Single-pass O(N) HTML tag & attribute tokenizer for `<img src/srcset>`, `<source srcset>`,
        // and SVG `<image href/xlink:href>`, skipping non-image tags and their quoted attributes so
        // literal `<img src="...">` inside tooltips/attributes is never counted as a resource (Q22-27).
        extractHTMLImageAttributes(
            units: htmlUnits,
            blockquoteMarkerIndices: maskResult.blockquoteMarkerIndices,
            rawHTMLTagRanges: rawHTMLTagRanges,
            into: &pathMatches,
            ops: &ops,
            shouldCancel: shouldCancel
        )

        return ScanStats(matches: pathMatches, operations: ops)
    }

    /// Proper single-pass HTML start-tag attribute tokenizer.
    /// Correctly handles `>` inside quoted attribute values (`alt="a > b"`), skips structural
    /// blockquote `>` markers on continuation lines without prematurely closing multiline tags
    /// (Q18-04), skips quoted attributes of non-image outer tags (Q22-27), and matches only exact
    /// attribute names (`src`, `srcset` — never `data-src`).
    private static func extractHTMLImageAttributes(
        units: [UInt16],
        blockquoteMarkerIndices: [Int],
        rawHTMLTagRanges: [Range<Int>] = [],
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
        let bqMarkers = Set(blockquoteMarkerIndices)

        func isASCIIWS(_ u: UInt16) -> Bool {
            u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0C || u == 0x0D
        }
        func isWSOrBQMarker(_ idx: Int) -> Bool {
            isASCIIWS(units[idx]) || bqMarkers.contains(idx)
        }
        func extractAttrString(from start: Int, to end: Int) -> String {
            guard end > start else { return "" }
            if bqMarkers.isEmpty {
                return String(utf16CodeUnits: Array(units[start..<end]), count: end - start)
            }
            var filtered: [UInt16] = []
            filtered.reserveCapacity(end - start)
            var idx = start
            while idx < end {
                if !bqMarkers.contains(idx) {
                    filtered.append(units[idx])
                }
                idx += 1
            }
            return String(utf16CodeUnits: filtered, count: filtered.count)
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

        // R61 Q-F05: Raw-text and escapable raw-text HTML elements whose inner characters are
        // never parsed into child `<img>`/`<source>`/`<image>` elements in HTML5 (`textarea`,
        // `title`, `script`, `style`, `xmp`, `iframe`, `noembed`, `noframes`, `plaintext`).
        // Ordinary containers like `<pre>` and `<code>` are NOT in this set because browsers DO
        // parse child `<img>` elements inside them.
        let rawTextTagUTF16: [[UInt16]] = [
            Array("textarea".utf16),
            Array("title".utf16),
            Array("script".utf16),
            Array("style".utf16),
            Array("xmp".utf16),
            Array("iframe".utf16),
            Array("noembed".utf16),
            Array("noframes".utf16),
            Array("plaintext".utf16),
        ]
        let plaintextUTF16 = Array("plaintext".utf16)
        let svgSelfClosingRawTextUTF16: [[UInt16]] = [
            Array("title".utf16),
            Array("style".utf16),
            Array("script".utf16),
        ]
        func matchRawTextTagName(at pos: Int) -> [UInt16]? {
            for target in rawTextTagUTF16 {
                let tLen = target.count
                guard pos + tLen <= len else { continue }
                var matched = true
                for k in 0..<tLen {
                    if lowerASCII(units[pos + k]) != target[k] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let next = pos + tLen
                    if next < len && (isWSOrBQMarker(next) || units[next] == slash || units[next] == gt) {
                        return target
                    }
                }
            }
            return nil
        }
        func isSelfClosingTag(endingAt afterGT: Int, openStart: Int) -> Bool {
            var k = afterGT - 2
            while k > openStart && isWSOrBQMarker(k) { k -= 1 }
            return k > openStart && units[k] == slash
        }
        func skipRawTextBody(afterOpenTag: Int, tag: [UInt16]) -> Int {
            if tag == plaintextUTF16 {
                return len
            }
            let tLen = tag.count
            var scan = afterOpenTag
            while scan + 2 + tLen <= len {
                if (ops & 0x3FFF) == 0, shouldCancel?() == true { return len }
                ops += 1
                if units[scan] == lt && units[scan + 1] == slash {
                    var matched = true
                    for k in 0..<tLen {
                        if lowerASCII(units[scan + 2 + k]) != tag[k] {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        let afterName = scan + 2 + tLen
                        if afterName < len && (isWSOrBQMarker(afterName) || units[afterName] == slash || units[afterName] == gt) {
                            var closePos = afterName
                            while closePos < len {
                                if (ops & 0x3FFF) == 0, shouldCancel?() == true { return len }
                                ops += 1
                                if units[closePos] == gt && !bqMarkers.contains(closePos) {
                                    return closePos + 1
                                }
                                closePos += 1
                            }
                            return len
                        }
                    }
                }
                scan += 1
            }
            return len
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
                if units[k] == gt && !bqMarkers.contains(k) {
                    cachedGT = k
                    return k
                }
                k += 1
            }
            cachedGT = len
            return len
        }

        let maxTagSpan = maxCandidateUnits * 4
        var rawRangeIdx = 0
        var i = 0
        while i < len {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            ops += 1
            guard units[i] == lt else { i += 1; continue }
            let tagLocation = i
            while rawRangeIdx < rawHTMLTagRanges.count && rawHTMLTagRanges[rawRangeIdx].upperBound <= i {
                rawRangeIdx += 1
            }
            let matchedRawRange: Range<Int>? = (rawRangeIdx < rawHTMLTagRanges.count
                && rawHTMLTagRanges[rawRangeIdx].lowerBound == i) ? rawHTMLTagRanges[rawRangeIdx] : nil

            guard i + 1 < len, isASCIIAlpha(units[i + 1]) else {
                if let r = matchedRawRange {
                    i = r.upperBound
                    rawRangeIdx += 1
                } else {
                    i += 1
                }
                continue
            }
            guard let (tagKind, afterName) = matchTagName(at: i + 1) else {
                // Non-image HTML start tag (e.g. `<span title='Example <img src="sample.png">'>`
                // or raw-text `<textarea>...</textarea>`): skip the entire outer tag including its
                // quoted attributes, and for raw-text / escapable raw-text elements skip the entire
                // literal body up to its matching closing tag so literal `<img ...>` examples never
                // consume Quick Look image slots (Q22-27, R61 Q-F05).
                let rawTextTag = matchRawTextTagName(at: i + 1)
                if let r = matchedRawRange {
                    var nextPos = r.upperBound
                    rawRangeIdx += 1
                    if let rawTextTag,
                       !(svgSelfClosingRawTextUTF16.contains(rawTextTag) && isSelfClosingTag(endingAt: nextPos, openStart: tagLocation)) {
                        nextPos = skipRawTextBody(afterOpenTag: nextPos, tag: rawTextTag)
                    }
                    i = nextPos
                    continue
                }
                // Fallback attribute-aware skip for non-image tags not in rawHTMLTagRanges (e.g. multiline/BQ).
                var p = i + 1
                let tagLimit = min(len, tagLocation + maxTagSpan)
                while p < tagLimit && (isASCIIAlpha(units[p]) || (units[p] >= 0x30 && units[p] <= 0x39) || units[p] == 0x2D || units[p] == 0x3A) {
                    p += 1
                    ops += 1
                }
                if p < tagLimit && (isWSOrBQMarker(p) || units[p] == gt || units[p] == slash) {
                    var inQuote: UInt16 = 0
                    var closedOuter = false
                    var q = p
                    while q < tagLimit {
                        if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                        ops += 1
                        let ch = units[q]
                        if inQuote != 0 {
                            if ch == inQuote { inQuote = 0 }
                            q += 1
                            continue
                        }
                        if ch == dQuote || ch == sQuote {
                            inQuote = ch
                            q += 1
                            continue
                        }
                        if ch == gt && !bqMarkers.contains(q) {
                            closedOuter = true
                            q += 1
                            break
                        }
                        if ch == lt {
                            break
                        }
                        q += 1
                    }
                    if closedOuter {
                        var nextPos = q
                        if let rawTextTag,
                           !(svgSelfClosingRawTextUTF16.contains(rawTextTag) && isSelfClosingTag(endingAt: nextPos, openStart: tagLocation)) {
                            nextPos = skipRawTextBody(afterOpenTag: nextPos, tag: rawTextTag)
                        }
                        i = nextPos
                        continue
                    }
                }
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
            var hasHrefAttr = false
            var foundHref: String? = nil
            var foundXlinkHref: String? = nil
            var closed = false
            var restartedAtLT: Int? = nil

            while p < tagLimit {
                if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                ops += 1
                while p < tagLimit && (isWSOrBQMarker(p) || units[p] == slash) { p += 1; ops += 1 }
                guard p < tagLimit else { break }
                if units[p] == gt && !bqMarkers.contains(p) {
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

                while p < tagLimit && isWSOrBQMarker(p) { p += 1; ops += 1 }
                guard p < tagLimit && units[p] == eq else {
                    // Boolean attribute without value.
                    continue
                }
                p += 1 // skip '='
                while p < tagLimit && isWSOrBQMarker(p) { p += 1; ops += 1 }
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
                    while p < tagLimit && !isWSOrBQMarker(p) && units[p] != gt && units[p] != lt {
                        if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                        p += 1
                        ops += 1
                    }
                    valEnd = p
                }

                let nameLen = nameEnd - nameStart
                let valLen = valEnd - valStart
                if tagKind == 3 {
                    // Track SVG `href` and legacy `xlink:href` independently so `href` always
                    // takes precedence by presence (including empty `href=""`) regardless of
                    // attribute order (Q9-13).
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
                    if isHref && !hasHrefAttr {
                        hasHrefAttr = true
                        if valLen > 0 && valLen <= maxCandidateUnits {
                            foundHref = extractAttrString(from: valStart, to: valEnd)
                        }
                    } else if isXlinkHref && foundXlinkHref == nil {
                        if valLen > 0 && valLen <= maxCandidateUnits {
                            foundXlinkHref = extractAttrString(from: valStart, to: valEnd)
                        }
                    }
                } else if valLen > 0 && valLen <= maxCandidateUnits {
                    if nameLen == 3
                        && lowerASCII(units[nameStart]) == 0x73
                        && lowerASCII(units[nameStart + 1]) == 0x72
                        && lowerASCII(units[nameStart + 2]) == 0x63 {
                        if tagKind == 1 && foundSrc == nil {
                            foundSrc = extractAttrString(from: valStart, to: valEnd)
                        }
                    } else if nameLen == 6
                        && lowerASCII(units[nameStart]) == 0x73
                        && lowerASCII(units[nameStart + 1]) == 0x72
                        && lowerASCII(units[nameStart + 2]) == 0x63
                        && lowerASCII(units[nameStart + 3]) == 0x73
                        && lowerASCII(units[nameStart + 4]) == 0x65
                        && lowerASCII(units[nameStart + 5]) == 0x74 {
                        if (tagKind == 1 || tagKind == 2) && foundSrcset == nil {
                            foundSrcset = extractAttrString(from: valStart, to: valEnd)
                        }
                    }
                }
                if p >= tagLimit { break }
            }

            if closed {
                if let rawSrc = foundSrc {
                    let decoded = decodeHTMLAttributeEntities(rawSrc).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !decoded.isEmpty {
                        matches.append((tagLocation, decoded))
                    }
                }
                if let rawSrcset = foundSrcset {
                    let decoded = decodeHTMLAttributeEntities(rawSrcset)
                    for candidate in extractSrcsetURLs(from: decoded) {
                        matches.append((tagLocation, candidate))
                    }
                }
                let effectiveHref = hasHrefAttr ? foundHref : foundXlinkHref
                if let rawHref = effectiveHref {
                    let decoded = decodeHTMLAttributeEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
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
    /// including multi-line blockquote continuations (`> ![cat](\n> <cat photo.png>\n> )`),
    /// balanced parentheses in paths, and `"..."` / `'...'` / `(...)` titles (S2-14).
    static func parseInlineDestination(units: [UInt16], openParen: Int, ops: inout Int) -> String? {
        parseInlineDestinationWithEnd(units: units, openParen: openParen, ops: &ops)?.destination
    }

    static func parseInlineDestinationWithEnd(units: [UInt16], openParen: Int, ops: inout Int) -> (destination: String, nextIndex: Int)? {
        let len = units.count
        let limit = min(len, openParen + maxCandidateUnits + 256)
        var p = openParen + 1
        @inline(__always) func isHorizWS(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 }
        func skipWSAndBlockquoteContinuations(_ idx: inout Int) -> Bool {
            var sawBlankLine = false
            while idx < limit {
                ops += 1
                let u = units[idx]
                if isHorizWS(u) {
                    idx += 1
                    continue
                }
                if u == 0x0A || u == 0x0D {
                    let afterNL = (u == 0x0D && idx + 1 < limit && units[idx + 1] == 0x0A) ? idx + 2 : idx + 1
                    var nextEnd = afterNL
                    while nextEnd < limit && units[nextEnd] != 0x0A && units[nextEnd] != 0x0D { nextEnd += 1 }
                    let stripped = stripBlockquoteContinuationPrefix(units: units, from: afterNL, lineEnd: nextEnd)
                    var nonWS = stripped
                    while nonWS < nextEnd && isHorizWS(units[nonWS]) { nonWS += 1 }
                    if nonWS >= nextEnd && nextEnd < limit {
                        sawBlankLine = true
                        return false
                    }
                    idx = nonWS
                    continue
                }
                break
            }
            return !sawBlankLine
        }
        guard skipWSAndBlockquoteContinuations(&p), p < limit,
              let parsed = parseCommonMarkDestination(
                units: units,
                from: p,
                limit: limit,
                stopAtUnbalancedClosingParen: true,
                ops: &ops
              ) else { return nil }
        let destination = parsed.destination
        p = parsed.nextIndex

        let hadWSBeforeTitle = p < limit && (units[p] == 0x20 || units[p] == 0x09 || units[p] == 0x0A || units[p] == 0x0D)
        guard skipWSAndBlockquoteContinuations(&p), p < limit else { return nil }
        if units[p] == 0x29 {
            return (destination, p + 1)
        }
        guard hadWSBeforeTitle else { return nil }

        let openQuote = units[p]
        let closeQuote: UInt16
        if openQuote == 0x22 { closeQuote = 0x22 }
        else if openQuote == 0x27 { closeQuote = 0x27 }
        else if openQuote == 0x28 { closeQuote = 0x29 }
        else { return nil }

        p += 1
        var titleParenDepth = 0
        var closedTitle = false
        while p < limit {
            ops += 1
            let u = units[p]
            if u == 0x0A || u == 0x0D {
                let afterNL = (u == 0x0D && p + 1 < limit && units[p + 1] == 0x0A) ? p + 2 : p + 1
                var nextEnd = afterNL
                while nextEnd < limit && units[nextEnd] != 0x0A && units[nextEnd] != 0x0D { nextEnd += 1 }
                let stripped = stripBlockquoteContinuationPrefix(units: units, from: afterNL, lineEnd: nextEnd)
                var nonWS = stripped
                while nonWS < nextEnd && isHorizWS(units[nonWS]) { nonWS += 1 }
                if nonWS >= nextEnd {
                    return nil
                }
                p = stripped
                continue
            }
            if u == 0x5C && p + 1 < limit && isASCIIPunctuationUnit(units[p + 1]) { p += 2; continue }
            if openQuote == 0x28 {
                if u == 0x28 { titleParenDepth += 1 }
                else if u == 0x29 {
                    if titleParenDepth == 0 { p += 1; closedTitle = true; break }
                    titleParenDepth -= 1
                }
            } else if u == closeQuote {
                p += 1
                closedTitle = true
                break
            }
            p += 1
        }
        guard closedTitle, skipWSAndBlockquoteContinuations(&p), p < limit, units[p] == 0x29 else { return nil }
        return (destination, p + 1)
    }

    /// Matches markdown-it's `isValidEntityCode` for numeric character references (S5-20).
    private static func isValidEntityCode(_ code: UInt32) -> Bool {
        if code >= 0xD800 && code <= 0xDFFF { return false }
        if code >= 0xFDD0 && code <= 0xFDEF { return false }
        if (code & 0xFFFF) == 0xFFFF || (code & 0xFFFF) == 0xFFFE { return false }
        if code <= 0x08 || code == 0x0B || (code >= 0x0E && code <= 0x1F) || (code >= 0x7F && code <= 0x9F) { return false }
        if code > 0x10FFFF { return false }
        return true
    }

    /// Decodes a single HTML character reference starting at `chars[start] == "&"` using the full
    /// HTML5 named character reference table matching bundled `markdown-it` + `entities` (S5-20).
    /// Returns the decoded text and the index immediately after `;`, or nil if invalid.
    private static func decodeOneHTMLEntity(in chars: [Character], at start: Int) -> (decoded: String, nextIndex: Int)? {
        guard start + 2 < chars.count, chars[start] == "&" else { return nil }
        let limit = min(chars.count, start + 1 + HTMLEntitiesTable.maxNameLength + 1)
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
                code = !hex.isEmpty && hex.count <= 8 ? UInt32(hex, radix: 16) : nil
            } else {
                let dec = String(digits)
                code = !dec.isEmpty && dec.count <= 8 ? UInt32(dec, radix: 10) : nil
            }
            guard let code, isValidEntityCode(code), let scalar = UnicodeScalar(code) else { return nil }
            return (String(scalar), semi + 1)
        }
        if let mapped = HTMLEntitiesTable.named[body] {
            return (mapped, semi + 1)
        }
        return nil
    }

    private static let html5C1Replacements: [UInt32: UInt32] = [
        0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026,
        0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160,
        0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019,
        0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
        0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153,
        0x9E: 0x017E, 0x9F: 0x0178,
    ]

    /// HTML5 attribute-value character reference decoder supporting semicolon-less numeric references
    /// (`<img src="a&#46png">` -> `a.png`, matching WebKit/JSDOM/`entities.decodeHTMLAttribute`)
    /// while keeping Markdown destinations strict via `decodeHTMLEntities` (S2-11).
    static func decodeHTMLAttributeEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        let chars = Array(value)
        var out = ""
        out.reserveCapacity(value.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "&" {
                if i + 2 < chars.count && chars[i + 1] == "#" {
                    var p = i + 2
                    let isHex = chars[p] == "x" || chars[p] == "X"
                    if isHex { p += 1 }
                    let digitsStart = p
                    var code: UInt32 = 0
                    var overflow = false
                    while p < chars.count {
                        let c = chars[p]
                        let digit: UInt32?
                        if let ascii = c.asciiValue {
                            if ascii >= 48 && ascii <= 57 { digit = UInt32(ascii - 48) }
                            else if isHex && ascii >= 65 && ascii <= 70 { digit = UInt32(ascii - 55) }
                            else if isHex && ascii >= 97 && ascii <= 102 { digit = UInt32(ascii - 87) }
                            else { digit = nil }
                        } else {
                            digit = nil
                        }
                        guard let d = digit else { break }
                        if !overflow {
                            let base: UInt32 = isHex ? 16 : 10
                            if code > 0x10FFFF { overflow = true }
                            else { code = code &* base &+ d }
                        }
                        p += 1
                    }
                    if p > digitsStart {
                        if p < chars.count && chars[p] == ";" { p += 1 }
                        let resolved: UInt32
                        if overflow || code == 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF) {
                            resolved = 0xFFFD
                        } else if let mapped = html5C1Replacements[code] {
                            resolved = mapped
                        } else {
                            resolved = code
                        }
                        if let scalar = UnicodeScalar(resolved) {
                            out.append(Character(scalar))
                        } else {
                            out.append("\u{FFFD}")
                        }
                        i = p
                        continue
                    }
                }
                if let (decoded, next) = decodeOneHTMLEntity(in: chars, at: i) {
                    out.append(decoded)
                    i = next
                    continue
                }
                // HTML5 legacy semicolon-optional named character references in attribute values (Q11-20),
                // matching parse5 / WebKit / `entities.decodeHTMLAttribute` with longest-match and the
                // ASCII alphanumeric / '=' trailing-character exception.
                let maxLegacyLen = min(HTMLEntitiesTable.maxLegacyNameLength, chars.count - (i + 1))
                if maxLegacyLen >= 2 {
                    var matchedLegacy: (String, Int)? = nil
                    for len in stride(from: maxLegacyLen, through: 2, by: -1) {
                        let candidate = String(chars[(i + 1)..<(i + 1 + len)])
                        if let mapped = HTMLEntitiesTable.legacyNamed[candidate] {
                            let afterIdx = i + 1 + len
                            if afterIdx < chars.count, let ascii = chars[afterIdx].asciiValue {
                                let isAlnumOrEquals = ascii == 61
                                    || (ascii >= 48 && ascii <= 57)
                                    || (ascii >= 65 && ascii <= 90)
                                    || (ascii >= 97 && ascii <= 122)
                                if isAlnumOrEquals {
                                    // Per HTML5 §13.2.5.73 inside attribute values, suppress decode
                                    // when followed by ASCII alphanumeric or '='.
                                    break
                                }
                            }
                            matchedLegacy = (mapped, afterIdx)
                            break
                        }
                    }
                    if let (decoded, next) = matchedLegacy {
                        out.append(decoded)
                        i = next
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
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

    /// CommonMark ASCII punctuation only — space is NOT backslash-escapable (S2-14/escaped-space).
    private static let markdownEscapableChars = Set(##"!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~"##)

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

    /// Validates a WHATWG HTML `srcset` descriptor token to match the web renderer's `parseSrcset` /
    /// `isValidSrcsetDescriptor` semantics (R40 F-12):
    /// - Empty descriptor (implicit `1x`) is valid.
    /// - Exactly one whitespace-separated token: either positive integer width (`[1-9][0-9]*w`) or
    ///   strictly positive finite pixel density (`(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?x`).
    static func isValidSrcsetDescriptor(_ rawDescriptor: String) -> Bool {
        func isASCIIWS(_ s: Unicode.Scalar) -> Bool {
            s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}"
        }
        let scalars = Array(rawDescriptor.unicodeScalars)
        var tokens: [[Unicode.Scalar]] = []
        var i = 0
        while i < scalars.count {
            while i < scalars.count && isASCIIWS(scalars[i]) { i += 1 }
            if i >= scalars.count { break }
            let start = i
            while i < scalars.count && !isASCIIWS(scalars[i]) { i += 1 }
            tokens.append(Array(scalars[start..<i]))
        }
        if tokens.isEmpty { return true }
        guard tokens.count == 1 else { return false }
        let tok = tokens[0]
        guard tok.count >= 2, let suffix = tok.last else { return false }
        let body = tok.dropLast()
        func isDigit(_ s: Unicode.Scalar) -> Bool { s >= "0" && s <= "9" }

        if suffix == "w" || suffix == "W" {
            guard let first = body.first, first >= "1" && first <= "9" else { return false }
            return body.allSatisfy(isDigit)
        }

        if suffix == "x" || suffix == "X" {
            var idx = body.startIndex
            let end = body.endIndex
            var hasIntDigits = false
            while idx < end && isDigit(body[idx]) {
                hasIntDigits = true
                idx = body.index(after: idx)
            }
            var hasFracDigits = false
            if idx < end && body[idx] == "." {
                idx = body.index(after: idx)
                while idx < end && isDigit(body[idx]) {
                    hasFracDigits = true
                    idx = body.index(after: idx)
                }
                guard hasFracDigits else { return false }
            }
            guard hasIntDigits || hasFracDigits else { return false }
            if idx < end && (body[idx] == "e" || body[idx] == "E") {
                idx = body.index(after: idx)
                if idx < end && (body[idx] == "+" || body[idx] == "-") {
                    idx = body.index(after: idx)
                }
                var hasExpDigits = false
                while idx < end && isDigit(body[idx]) {
                    hasExpDigits = true
                    idx = body.index(after: idx)
                }
                guard hasExpDigits else { return false }
            }
            guard idx == end else { return false }
            let numStr = String(String.UnicodeScalarView(body))
            guard let value = Double(numStr), value.isFinite, value > 0 else { return false }
            return true
        }

        return false
    }

    /// Implements the WHATWG HTML `srcset` parsing algorithm and filters out candidates with invalid
    /// descriptors (e.g. `0x`, `-1x`, `0w`, `1x 2x`) so discarded entries never consume Quick Look's
    /// image budget or trigger false missing-image diagnostics (R40 F-12):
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
            let descStart = i
            var descEnd = i
            var inParens = false
            while i < len {
                let s = scalars[i]
                if !inParens {
                    if s == "," {
                        descEnd = i
                        i += 1
                        break
                    } else if s == "(" {
                        inParens = true
                    }
                } else if s == ")" {
                    inParens = false
                }
                i += 1
                descEnd = i
            }

            let descriptor = String(String.UnicodeScalarView(scalars[descStart..<descEnd]))
            if !url.isEmpty && isValidSrcsetDescriptor(descriptor) {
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

    /// Cached filesystem probe outcome reused between authorization and unreadable-cause guidance (Q22-28).
    private enum StatProbeOutcome {
        case existing
        case missing
        case otherError
    }

    /// Optional testing hook instrumenting filesystem stat calls during image discovery/budgeting (Q22-28).
    static var statSecureNoFollowForTesting: ((URL, [String]) throws -> (identity: FileIdentity, size: UInt64, stat: stat, rootIdentity: FileIdentity))?
    static var isMissingFileForTesting: ((URL) -> Bool)?

    /// Tri-state fast in-memory classification of local image references (Q34-10):
    /// - `.none`: guaranteed no local image markup.
    /// - `.confirmedLocal`: scanned in-memory (<= 512 KiB) and confirmed to reference at least one local image destination.
    /// - `.inconclusive`: > 512 KiB document containing image markup syntax (could be remote-only HTTPS), so analysis runs off-main and a timeout reports incomplete analysis rather than a false local-file error.
    enum LocalImageCandidateClassification: Equatable {
        case none
        case confirmedLocal
        case inconclusive
    }

    /// Cheap O(N) UI-thread hint check (zero bracket/HTML scanning) indicating whether `content`
    /// contains any image markup syntax worth classifying off the main thread (R46 F-07).
    static func hasImageMarkupHint(
        in content: String,
        isMarkdownSource: Bool = true
    ) -> Bool {
        guard isMarkdownSource, !content.isEmpty else { return false }
        return content.contains("![")
            || content.range(of: "<img", options: .caseInsensitive) != nil
            || content.range(of: "<image", options: .caseInsensitive) != nil
            || content.range(of: "<source", options: .caseInsensitive) != nil
            || content.range(of: "<picture", options: .caseInsensitive) != nil
    }

    static func classifyLocalImageCandidate(
        in content: String,
        isMarkdownSource: Bool = true,
        stripLeadingFrontMatter: Bool = true,
        shouldCancel: (() -> Bool)? = nil
    ) -> LocalImageCandidateClassification {
        guard hasImageMarkupHint(in: content, isMarkdownSource: isMarkdownSource) else { return .none }
        if content.utf8.count > 512 * 1024 {
            return .inconclusive
        }
        // QS-10: Filter out non-local schemes (http/https/data) so remote-only Markdown documents
        // return `.none` instead of triggering false local-image warnings when analysis slots stall.
        let destinations = extractDocumentImageDestinations(
            in: content,
            stripLeadingFrontMatter: stripLeadingFrontMatter,
            shouldCancel: shouldCancel
        )
        if shouldCancel?() == true {
            return .inconclusive
        }
        let hasLocalDestination = destinations.contains { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            let lower = trimmed.lowercased()
            // F-10: Exclude protocol-relative remote URLs (`//cdn.example.org/...`) alongside
            // explicit http/https/data schemes, matching filesystem collection exactly.
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") || lower.hasPrefix("//") {
                return false
            }
            return true
        }
        return hasLocalDestination ? .confirmedLocal : .none
    }

    /// Fast pure-in-memory check (zero filesystem I/O) indicating whether `content` could reference
    /// any local image resource. Keeps prose-only documents from waiting on blocked physical image
    /// analysis slots or surfacing false missing-image warnings on analysis timeout (Q33-08).
    static func hasLocalImageCandidate(
        in content: String,
        isMarkdownSource: Bool = true,
        stripLeadingFrontMatter: Bool = true
    ) -> Bool {
        classifyLocalImageCandidate(
            in: content,
            isMarkdownSource: isMarkdownSource,
            stripLeadingFrontMatter: stripLeadingFrontMatter
        ) != .none
    }

    private static func resolveAndBudget(
        matches: [(location: Int, path: String)],
        canonicalBaseDirectory: URL,
        folderPairs: [(rawComponents: [String], canonicalRoot: URL, canonicalComponents: [String])],
        limits: Limits,
        shouldCancel: (() -> Bool)?
    ) -> [LocalImageReference] {
        var outcomes: [URL: StatProbeOutcome] = [:]
        var remainingProbes = max(limits.maxImageCount * 2, 64)
        return resolveAndBudget(
            matches: matches,
            canonicalBaseDirectory: canonicalBaseDirectory,
            folderPairs: folderPairs,
            limits: limits,
            shouldCancel: shouldCancel,
            statOutcomesByCanonicalURL: &outcomes,
            remainingFilesystemProbes: &remainingProbes
        )
    }

    private static func resolveAndBudget(
        matches: [(location: Int, path: String)],
        canonicalBaseDirectory: URL,
        folderPairs: [(rawComponents: [String], canonicalRoot: URL, canonicalComponents: [String])],
        limits: Limits,
        shouldCancel: (() -> Bool)?,
        statOutcomesByCanonicalURL: inout [URL: StatProbeOutcome],
        remainingFilesystemProbes: inout Int
    ) -> [LocalImageReference] {
        var seenPaths = Set<String>()
        var authorizedByCanonicalURL: [URL: AuthorizedLocalResource] = [:]
        var rejectedCanonicalURLs = Set<URL>()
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

            // Deduplicate failed/budget-rejected canonical targets AND check the image count cap
            // BEFORE performing filesystem stat I/O so catalogs with thousands of references or
            // repeated paths cannot exhaust the analysis budget (Q22-28).
            if rejectedCanonicalURLs.contains(canonicalURL) {
                continue
            }
            guard authorizedByCanonicalURL.count < limits.maxImageCount,
                  totalBytes < limits.maxTotalBytes,
                  remainingFilesystemProbes > 0 else {
                continue
            }
            remainingFilesystemProbes -= 1

            // Descriptor-safe stat with O_NOFOLLOW from `/` through trusted root and every relative component.
            let statInfo: (identity: FileIdentity, size: UInt64, stat: stat, rootIdentity: FileIdentity)
            do {
                if let testStat = statSecureNoFollowForTesting {
                    statInfo = try testStat(trustedRoot, relComponents)
                } else {
                    statInfo = try BoundedFileReader.statSecureNoFollow(
                        relativeTo: trustedRoot,
                        relativeComponents: relComponents
                    )
                }
                statOutcomesByCanonicalURL[canonicalURL] = .existing
            } catch {
                let ns = error as NSError
                let isMissing = (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoSuchFile.rawValue)
                    || (ns.domain == NSPOSIXErrorDomain && (ns.code == Int(ENOENT) || ns.code == Int(ENOTDIR)))
                statOutcomesByCanonicalURL[canonicalURL] = isMissing ? .missing : .otherError
                rejectedCanonicalURLs.insert(canonicalURL)
                LocalResourceDiagnostics.log(error, operation: "image-stat")
                continue
            }

            let bytes = statInfo.size
            guard authorizedByCanonicalURL.count < limits.maxImageCount,
                  bytes <= limits.maxImageBytes,
                  bytes <= limits.maxTotalBytes,
                  totalBytes <= limits.maxTotalBytes - bytes else {
                rejectedCanonicalURLs.insert(canonicalURL)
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
            priorStatOutcomes: [:],
            maxFilesystemProbes: 64,
            shouldCancel: nil
        )
    }

    private static func computeUnreadableImageCause(
        matches: [(location: Int, path: String)],
        canonicalBaseDirectory: URL,
        readableRoots: [URL],
        priorStatOutcomes: [URL: StatProbeOutcome] = [:],
        maxFilesystemProbes: Int = 64,
        shouldCancel: (() -> Bool)?
    ) -> UnreadableImageCause? {
        let roots = readableRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        var causes = Set<UnreadableImageCause>()
        var seenCanonicalURLs = Set<URL>()
        var probeCount = 0
        for match in matches {
            if shouldCancel?() == true { break }
            // `.outsideReadableFolders` has highest priority — stop scanning once found (Q22-28).
            if causes.contains(.outsideReadableFolders) { break }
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
            // Deduplicate normalized candidates before any filesystem I/O (Q22-28).
            guard seenCanonicalURLs.insert(imageURL).inserted else { continue }
            if !roots.isEmpty && !roots.contains(where: { imageURL.pathComponents.starts(with: $0) }) {
                causes.insert(.outsideReadableFolders)
                break
            }
            // Reuse prior stat outcomes from `resolveAndBudget` to avoid redundant syscalls (Q22-28).
            if let prior = priorStatOutcomes[imageURL] {
                switch prior {
                case .existing:
                    // Already opened/verified with O_NOFOLLOW inside `imageURL`, which is already under `roots`.
                    continue
                case .missing:
                    causes.insert(.notFound)
                    continue
                case .otherError:
                    break
                }
            }
            guard probeCount < maxFilesystemProbes else { continue }
            probeCount += 1
            let resolvedTarget = imageURL.resolvingSymlinksInPath().standardizedFileURL
            if !roots.isEmpty && !roots.contains(where: { resolvedTarget.pathComponents.starts(with: $0) }) {
                causes.insert(.outsideReadableFolders)
                break
            } else if !causes.contains(.notFound), isMissingFile(at: imageURL) {
                causes.insert(.notFound)
            }
        }
        return UnreadableImageCause.allCases.first(where: causes.contains)
    }

    /// Distinguishes genuinely absent paths (ENOENT/ENOTDIR) from permission or sandbox errors (EACCES/EPERM).
    private static func isMissingFile(at url: URL) -> Bool {
        if let testHook = isMissingFileForTesting {
            return testHook(url)
        }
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
