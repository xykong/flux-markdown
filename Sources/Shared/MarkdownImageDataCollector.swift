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

enum MarkdownImageDataCollector {
    struct Limits {
        let maxImageCount: Int
        let maxImageBytes: UInt64
        let maxTotalBytes: UInt64

        /// Conservative inline budget for sandboxed Quick Look base64 IPC and legacy defaults.
        static let `default` = Limits(
            maxImageCount: 32,
            // Keep the per-resource guard aligned with the document-wide budget.
            // A fixed 2 MiB cutoff hid legitimate assets such as the project's
            // README demo GIF; the aggregate budget still bounds memory use.
            maxImageBytes: 8 * 1024 * 1024,
            maxTotalBytes: 8 * 1024 * 1024
        )

        /// Streaming budget for the Host App and CLI, where raster images load on demand
        /// through `LocalSchemeHandler` rather than being base64-inlined into JS IPC.
        static let hostApp = Limits(
            maxImageCount: 256,
            maxImageBytes: 32 * 1024 * 1024,
            maxTotalBytes: 256 * 1024 * 1024
        )
    }

    static func collectImageData(
        from markdownURL: URL,
        content: String,
        limits: Limits = .default,
        fileExtensions: Set<String>? = nil,
        absoluteImageFolders: [URL] = []
    ) -> [String: String] {
        var imageData: [String: String] = [:]
        var collectedImageCount = 0
        var collectedBytes: UInt64 = 0
        for reference in budgetedReferences(from: markdownURL, content: content, limits: limits, absoluteImageFolders: absoluteImageFolders) {
            guard collectedImageCount < limits.maxImageCount else { break }
            let imagePath = reference.path
            let imageURL = reference.url
            if let fileExtensions, !fileExtensions.contains(imageURL.pathExtension.lowercased()) { continue }
            guard let mimeType = mimeType(for: imageURL) else { continue }
            guard let fileSize = fileSize(of: imageURL) else { continue }
            guard fileSize <= limits.maxImageBytes else { continue }
            guard fileSize <= limits.maxTotalBytes else { continue }
            guard collectedBytes <= limits.maxTotalBytes - fileSize else { continue }
            let data: Data
            do { data = try BoundedFileReader.read(imageURL, maxBytes: Int(limits.maxImageBytes)) }
            catch { LocalResourceDiagnostics.log(error, operation: "inline-read"); continue }

            let dataURL = "data:\(mimeType);base64,\(data.base64EncodedString())"
            let strippedPath = stripLocalImageSuffix(imagePath)
            var keys = [imagePath]
            if strippedPath != imagePath { keys.append(strippedPath) }

            for key in keys {
                imageData[key] = dataURL
                if key.hasPrefix("./") {
                    imageData[String(key.dropFirst(2))] = dataURL
                } else if !key.hasPrefix("/"), !key.lowercased().hasPrefix("file://") {
                    imageData["./\(key)"] = dataURL
                }
            }
            collectedImageCount += 1
            collectedBytes += UInt64(data.count)
        }

        return imageData
    }

    static func referencedLocalImageURLs(
        from markdownURL: URL,
        content: String,
        limits: Limits = .default,
        absoluteImageFolders: [URL] = []
    ) -> Set<URL> {
        Set(budgetedReferences(from: markdownURL, content: content, limits: limits, absoluteImageFolders: absoluteImageFolders).map(\.url))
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
    static func stripLocalImageSuffix(_ raw: String) -> String {
        for index in raw.indices {
            let ch = raw[index]
            if ch == "?" || ch == "#" {
                let prefix = String(raw[..<index])
                if mimeType(for: URL(fileURLWithPath: prefix)) != nil {
                    return prefix
                }
            }
        }
        return raw
    }

    private static func budgetedReferences(from url: URL, content: String, limits: Limits, absoluteImageFolders: [URL]) -> [LocalImageReference] {
        var sizes: [URL: UInt64] = [:]
        var total: UInt64 = 0
        return localImageReferences(from: url, content: content, absoluteImageFolders: absoluteImageFolders).filter { reference in
            if sizes[reference.url] != nil { return true }
            guard let bytes = fileSize(of: reference.url) else { return false }
            guard sizes.count < limits.maxImageCount, bytes <= limits.maxImageBytes,
                  bytes <= limits.maxTotalBytes, total <= limits.maxTotalBytes - bytes else {
                LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "image-budget")
                return false
            }
            sizes[reference.url] = bytes
            total += bytes
            return true
        }
    }

    private struct LocalImageReference {
        let location: Int
        let path: String
        let url: URL
    }

    /// Replaces fenced code blocks, inline code spans, and HTML comments with ASCII spaces
    /// (preserving newlines and UTF-16 length) so example syntax never steals image budget
    /// or triggers false unreadable-image warnings.
    static func maskCodeAndComments(_ content: String) -> String {
        var units = Array(content.utf16)
        let count = units.count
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
        }

        // Pass 1: Mask fenced code blocks (supporting optional blockquote `>` prefixes).
        var inFence = false
        var fenceChar: UInt16 = 0
        var fenceLen = 0
        var lineStart = 0
        while lineStart < count {
            var lineEnd = lineStart
            while lineEnd < count && units[lineEnd] != lf { lineEnd += 1 }
            let nextLineStart = lineEnd < count ? lineEnd + 1 : count

            var p = lineStart
            // Skip optional blockquote prefixes and up to 3 leading spaces.
            while p < lineEnd {
                var spaces = 0
                while p < lineEnd && units[p] == space && spaces < 3 { p += 1; spaces += 1 }
                if p < lineEnd && units[p] == gt {
                    p += 1
                    if p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                } else {
                    break
                }
            }

            if !inFence {
                if p < lineEnd && (units[p] == backtick || units[p] == tilde) {
                    let ch = units[p]
                    var run = 0
                    while p + run < lineEnd && units[p + run] == ch { run += 1 }
                    if run >= 3 {
                        var validInfo = true
                        if ch == backtick {
                            var q = p + run
                            while q < lineEnd {
                                if units[q] == backtick { validInfo = false; break }
                                q += 1
                            }
                        }
                        if validInfo {
                            inFence = true
                            fenceChar = ch
                            fenceLen = run
                            maskRange(lineStart, lineEnd)
                        }
                    }
                }
            } else {
                var closes = false
                if p < lineEnd && units[p] == fenceChar {
                    var run = 0
                    while p + run < lineEnd && units[p + run] == fenceChar { run += 1 }
                    if run >= fenceLen {
                        var q = p + run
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
                }
            }

            lineStart = nextLineStart
        }

        // Pass 2: Mask inline code spans (`...`) and HTML comments (<!-- ... -->).
        var i = 0
        while i < count {
            if units[i] == backtick {
                var run = 0
                while i + run < count && units[i + run] == backtick { run += 1 }
                var j = i + run
                var closedAt: Int? = nil
                while j < count {
                    if units[j] == backtick {
                        var closeRun = 0
                        while j + closeRun < count && units[j + closeRun] == backtick { closeRun += 1 }
                        if closeRun == run {
                            closedAt = j + closeRun
                            break
                        }
                        j += closeRun
                    } else {
                        j += 1
                    }
                }
                if let end = closedAt {
                    maskRange(i, end)
                    i = end
                    continue
                }
                i += run
                continue
            }

            if i + 3 < count && units[i] == lt && units[i + 1] == bang && units[i + 2] == dash && units[i + 3] == dash {
                var j = i + 4
                var closedAt: Int? = nil
                while j + 2 < count {
                    if units[j] == dash && units[j + 1] == dash && units[j + 2] == gt {
                        closedAt = j + 3
                        break
                    }
                    j += 1
                }
                if let end = closedAt {
                    maskRange(i, end)
                    i = end
                    continue
                }
            }
            i += 1
        }

        return String(utf16CodeUnits: units, count: units.count)
    }

    /// Every image reference in the document (Markdown inline with balanced alt brackets,
    /// reference-style, HTML `<img src>`, and HTML `<source>/<img srcset>`), with its position.
    private static func imagePathMatches(in content: String) -> [(location: Int, path: String)] {
        let masked = maskCodeAndComments(content)
        let nsContent = masked as NSString
        let fullRange = NSRange(location: 0, length: nsContent.length)
        var pathMatches: [(location: Int, path: String)] = []

        func label(_ value: String) -> String {
            value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }

        // Collect reference definitions (supporting single optional newline after ':').
        var definitions: [String: String] = [:]
        let definitionPattern = #"(?m)^[ \t]{0,3}\[([^\]\r\n]+)\]:[ \t]*(?:\r?\n[ \t]*)?(<[^>\r\n]+>|[^\s]+)"#
        if let regex = try? NSRegularExpression(pattern: definitionPattern) {
            for match in regex.matches(in: masked, range: fullRange) {
                let key = label(nsContent.substring(with: match.range(at: 1)))
                if definitions[key] == nil {
                    definitions[key] = stripMarkdownImageTitle(from: nsContent.substring(with: match.range(at: 2)))
                }
            }
        }

        // Scan Markdown images with balanced brackets in alt text (`![See [Fig 1]](pic.png)`
        // and nested images `![[![badge](b.svg)](url)](a.png)`).
        let units = Array(masked.utf16)
        let len = units.count
        let bang: UInt16 = 0x21
        let lBracket: UInt16 = 0x5B
        let rBracket: UInt16 = 0x5D
        let lParen: UInt16 = 0x28
        let backslash: UInt16 = 0x5C

        var i = 0
        while i + 1 < len {
            if units[i] == backslash {
                i += 2
                continue
            }
            if units[i] == bang && units[i + 1] == lBracket {
                // Find matching closing `]` allowing balanced `[...]` inside alt text.
                var depth = 1
                var j = i + 2
                while j < len && depth > 0 {
                    if units[j] == backslash {
                        j += 2
                        continue
                    }
                    if units[j] == lBracket { depth += 1 }
                    else if units[j] == rBracket { depth -= 1 }
                    j += 1
                }
                if depth == 0 {
                    let closeBracket = j - 1
                    if closeBracket + 1 < len && units[closeBracket + 1] == lParen {
                        if let dest = parseInlineDestination(units: units, openParen: closeBracket + 1) {
                            pathMatches.append((i, dest))
                        }
                    } else if closeBracket + 1 < len && units[closeBracket + 1] == lBracket {
                        // Full or collapsed reference: `![alt][label]` or `![alt][]`
                        var k = closeBracket + 2
                        while k < len && units[k] != rBracket && units[k] != 0x0A && units[k] != 0x0D {
                            if units[k] == backslash { k += 2; continue }
                            k += 1
                        }
                        if k < len && units[k] == rBracket {
                            let altText = nsContent.substring(with: NSRange(location: i + 2, length: closeBracket - (i + 2)))
                            let refText = nsContent.substring(with: NSRange(location: closeBracket + 2, length: k - (closeBracket + 2)))
                            let key = label(refText.isEmpty ? altText : refText)
                            if let path = definitions[key] {
                                pathMatches.append((i, path))
                            }
                        }
                    } else {
                        // Shortcut reference: `![label]`
                        let altText = nsContent.substring(with: NSRange(location: i + 2, length: closeBracket - (i + 2)))
                        let key = label(altText)
                        if let path = definitions[key] {
                            pathMatches.append((i, path))
                        }
                    }
                }
                // Advance by 2 (past `![`) so nested images inside alt text are also discovered.
                i += 2
                continue
            }
            i += 1
        }

        // Raw HTML `<img src=...>`
        let htmlSrcPattern = #"<img\b[^>]*?\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))[^>]*>"#
        if let regex = try? NSRegularExpression(pattern: htmlSrcPattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: masked, range: fullRange) {
                for captureIndex in 1..<match.numberOfRanges where match.range(at: captureIndex).location != NSNotFound {
                    let raw = nsContent.substring(with: match.range(at: captureIndex))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    pathMatches.append((match.range.location, decodeHTMLEntities(raw)))
                    break
                }
            }
        }

        // Raw HTML `<source srcset=...>` and `<img srcset=...>` (e.g. GitHub `<picture>` dark/light themes)
        let htmlSrcsetPattern = #"<(?:source|img)\b[^>]*?\bsrcset\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))[^>]*>"#
        if let regex = try? NSRegularExpression(pattern: htmlSrcsetPattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: masked, range: fullRange) {
                for captureIndex in 1..<match.numberOfRanges where match.range(at: captureIndex).location != NSNotFound {
                    let rawSrcset = decodeHTMLEntities(nsContent.substring(with: match.range(at: captureIndex)))
                    for candidate in extractSrcsetURLs(from: rawSrcset) {
                        pathMatches.append((match.range.location, candidate))
                    }
                    break
                }
            }
        }

        return pathMatches
    }

    /// Parses `( <dest> | dest [title] )` starting at `openParen` following CommonMark rules,
    /// including balanced parentheses in paths and `"..."` / `'...'` / `(...)` titles.
    private static func parseInlineDestination(units: [UInt16], openParen: Int) -> String? {
        let len = units.count
        var p = openParen + 1
        func isWS(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D }
        while p < len && isWS(units[p]) { p += 1 }
        guard p < len else { return nil }

        let destination: String
        if units[p] == 0x3C { // `<...>`
            p += 1
            let start = p
            while p < len && units[p] != 0x3E && units[p] != 0x0A && units[p] != 0x0D {
                if units[p] == 0x5C { p += 2; continue }
                p += 1
            }
            guard p < len && units[p] == 0x3E else { return nil }
            let raw = String(utf16CodeUnits: Array(units[start..<p]), count: p - start)
            destination = unescapeMarkdownDestination(raw)
            p += 1
        } else {
            let start = p
            var parenDepth = 0
            while p < len && !isWS(units[p]) {
                let u = units[p]
                if u == 0x5C && p + 1 < len { p += 2; continue }
                if u == 0x28 { parenDepth += 1 }
                else if u == 0x29 {
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                }
                p += 1
            }
            guard p > start else { return nil }
            let raw = String(utf16CodeUnits: Array(units[start..<p]), count: p - start)
            destination = unescapeMarkdownDestination(raw)
        }

        while p < len && isWS(units[p]) { p += 1 }
        guard p < len else { return nil }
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
        while p < len {
            let u = units[p]
            if u == 0x5C && p + 1 < len { p += 2; continue }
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
        while p < len && isWS(units[p]) { p += 1 }
        guard p < len && units[p] == 0x29 else { return nil }
        return destination
    }

    private static func unescapeMarkdownDestination(_ raw: String) -> String {
        raw.replacingOccurrences(of: ##"\\([!"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~ ])"##, with: "$1", options: .regularExpression)
    }

    private static func decodeHTMLEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var result = value
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        // Numeric entities: &#39; / &#x27;
        let pattern = #"&#(?:x([0-9A-Fa-f]+)|([0-9]+));"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let code: UInt32?
                if match.range(at: 1).location != NSNotFound {
                    code = UInt32(ns.substring(with: match.range(at: 1)), radix: 16)
                } else if match.range(at: 2).location != NSNotFound {
                    code = UInt32(ns.substring(with: match.range(at: 2)), radix: 10)
                } else {
                    code = nil
                }
                if let code, let scalar = UnicodeScalar(code), let range = Range(match.range, in: result) {
                    result.replaceSubrange(range, with: String(scalar))
                }
            }
        }
        return result
    }

    private static func extractSrcsetURLs(from srcset: String) -> [String] {
        var urls: [String] = []
        let chars = Array(srcset)
        let len = chars.count
        var i = 0
        while i < len {
            while i < len && (chars[i] == " " || chars[i] == "\t" || chars[i] == "\n" || chars[i] == "\r" || chars[i] == ",") {
                i += 1
            }
            if i >= len { break }
            let urlStart = i
            while i < len && chars[i] != " " && chars[i] != "\t" && chars[i] != "\n" && chars[i] != "\r" {
                if chars[i] == "," {
                    let prefix = String(chars[urlStart...i]).lowercased()
                    if !prefix.hasPrefix("data:") { break }
                }
                i += 1
            }
            var rawURL = String(chars[urlStart..<i])
            if i < len && chars[i] == "," {
                i += 1
            } else {
                var parenDepth = 0
                while i < len {
                    if chars[i] == "(" { parenDepth += 1 }
                    else if chars[i] == ")" && parenDepth > 0 { parenDepth -= 1 }
                    else if chars[i] == "," && parenDepth == 0 { i += 1; break }
                    i += 1
                }
            }
            if !rawURL.lowercased().hasPrefix("data:") {
                while rawURL.hasSuffix(",") { rawURL.removeLast() }
            }
            if !rawURL.isEmpty {
                urls.append(rawURL)
            }
        }
        return urls
    }

    private static func extractAbsoluteLocalPath(from rawPath: String) -> String? {
        let stripped = stripLocalImageSuffix(rawPath)
        if stripped.hasPrefix("/") {
            guard !stripped.hasPrefix("//") else { return nil }
            return stripped.removingPercentEncoding ?? stripped
        }
        let lowercased = stripped.lowercased()
        if lowercased.hasPrefix("file://") {
            var remainder = String(stripped.dropFirst("file://".count))
            if remainder.lowercased().hasPrefix("localhost/") {
                remainder = String(remainder.dropFirst("localhost".count))
            }
            guard remainder.hasPrefix("/") else { return nil }
            return remainder.removingPercentEncoding ?? remainder
        }
        return nil
    }

    private static func isSymbolicLink(at url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return lstat(path, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func localImageReferences(from markdownURL: URL, content: String, absoluteImageFolders: [URL]) -> [LocalImageReference] {
        let pathMatches = imagePathMatches(in: content)
        let resolvedBaseDirectory = markdownURL.deletingLastPathComponent()
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let roots = absoluteImageFolders.map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        var seenPaths = Set<String>()

        return pathMatches
            .sorted { $0.location < $1.location }
            .compactMap { match in
                guard seenPaths.insert(match.path).inserted else { return nil }

                let imageURL: URL
                if let absolutePath = extractAbsoluteLocalPath(from: match.path) {
                    guard !roots.isEmpty else { return nil }
                    let rawURL = URL(fileURLWithPath: absolutePath).standardizedFileURL
                    // Reject file-level symlinks while resolving OS/workspace ancestor symlinks (e.g. /tmp -> /private/tmp).
                    guard !isSymbolicLink(at: rawURL) else { return nil }
                    let resolvedParent = rawURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    imageURL = resolvedParent.appendingPathComponent(rawURL.lastPathComponent).standardizedFileURL
                    guard !isSymbolicLink(at: imageURL) else { return nil }
                    guard roots.contains(where: { imageURL.pathComponents.starts(with: $0) }) else { return nil }
                } else {
                    guard shouldInline(match.path) else { return nil }
                    let stripped = stripLocalImageSuffix(match.path)
                    imageURL = resolveImageURL(stripped, relativeTo: resolvedBaseDirectory).standardizedFileURL
                    // Do not turn a symlink in the relative subpath or target into an implicit escape.
                    guard imageURL.resolvingSymlinksInPath().standardizedFileURL == imageURL else { return nil }
                }
                guard mimeType(for: imageURL) != nil else { return nil }

                return LocalImageReference(location: match.location, path: match.path, url: imageURL)
            }
    }

    /// Why Quick Look leaves a local image of this document out, when the reason is known:
    /// the image is outside the folders the extension can read, it is named by an absolute
    /// path (Quick Look shows document-relative images only), or the file does not exist.
    /// Returns the most useful one when several apply, or nil when none does.
    static func unreadableImageCause(from markdownURL: URL, content: String, readableRoots: [URL]) -> UnreadableImageCause? {
        let base = markdownURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let roots = readableRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        var causes = Set<UnreadableImageCause>()
        for match in imagePathMatches(in: content) {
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
            let imageURL = resolveImageURL(stripped, relativeTo: base).standardizedFileURL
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
        var normalizedPath = imagePath.removingPercentEncoding ?? imagePath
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

    private static func fileSize(of url: URL) -> UInt64? {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size >= 0 else { return nil }
            return UInt64(size)
        } catch {
            LocalResourceDiagnostics.log(error, operation: "image-stat")
            return nil
        }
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
