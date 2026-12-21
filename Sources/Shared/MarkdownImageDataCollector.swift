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

        static let `default` = Limits(
            maxImageCount: 32,
            // Keep the per-resource guard aligned with the document-wide budget.
            // A fixed 2 MiB cutoff hid legitimate assets such as the project's
            // README demo GIF; the aggregate budget still bounds memory use.
            maxImageBytes: 8 * 1024 * 1024,
            maxTotalBytes: 8 * 1024 * 1024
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
            imageData[imagePath] = dataURL
            collectedImageCount += 1
            collectedBytes += UInt64(data.count)

            if imagePath.hasPrefix("./") {
                imageData[String(imagePath.dropFirst(2))] = dataURL
            } else if !imagePath.hasPrefix("/") {
                imageData["./\(imagePath)"] = dataURL
            }
        }

        return imageData
    }

    static func referencedLocalImageURLs(from markdownURL: URL, content: String, absoluteImageFolders: [URL] = []) -> Set<URL> {
        Set(budgetedReferences(from: markdownURL, content: content, limits: .default, absoluteImageFolders: absoluteImageFolders).map(\.url))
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

    /// Every image reference in the document, Markdown, reference-style and HTML, with its position.
    private static func imagePathMatches(in content: String) -> [(location: Int, path: String)] {
        let nsContent = content as NSString
        let fullRange = NSRange(location: 0, length: nsContent.length)
        var pathMatches: [(location: Int, path: String)] = []

        let markdownPattern = #"!\[[^\]]*\]\(\s*(<[^>\r\n]+>|(?:\\.|[^()\\\r\n]|\([^()\r\n]*\))+)\s*\)"#
        if let regex = try? NSRegularExpression(pattern: markdownPattern) {
            for match in regex.matches(in: content, range: fullRange) where match.numberOfRanges >= 2 {
                let originalReference = nsContent.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                pathMatches.append((match.range.location, stripMarkdownImageTitle(from: originalReference)))
            }
        }

        // Reference-style images use the same resolved source as markdown-it.
        func label(_ value: String) -> String {
            value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }
        var definitions: [String: String] = [:]
        let definitionPattern = #"(?m)^[ \t]{0,3}\[([^\]\r\n]+)\]:[ \t]*(<[^>\r\n]+>|[^\s]+)"#
        if let regex = try? NSRegularExpression(pattern: definitionPattern) {
            for match in regex.matches(in: content, range: fullRange) {
                let key = label(nsContent.substring(with: match.range(at: 1)))
                if definitions[key] == nil { definitions[key] = stripMarkdownImageTitle(from: nsContent.substring(with: match.range(at: 2))) }
            }
        }
        let referencePattern = #"!\[([^\]]*)\](?:\[([^\]]*)\])?(?!\()"#
        if let regex = try? NSRegularExpression(pattern: referencePattern) {
            for match in regex.matches(in: content, range: fullRange) {
                let alternate = match.range(at: 2).location != NSNotFound ? nsContent.substring(with: match.range(at: 2)) : ""
                let key = label(alternate.isEmpty ? nsContent.substring(with: match.range(at: 1)) : alternate)
                if let path = definitions[key] { pathMatches.append((match.range.location, path)) }
            }
        }

        let htmlPattern = #"<img\b[^>]*?\bsrc\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'=<>`]+))[^>]*>"#
        if let regex = try? NSRegularExpression(pattern: htmlPattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: content, range: fullRange) {
                for captureIndex in 1..<match.numberOfRanges where match.range(at: captureIndex).location != NSNotFound {
                    let path = nsContent.substring(with: match.range(at: captureIndex))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    pathMatches.append((match.range.location, path))
                    break
                }
            }
        }

        return pathMatches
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
                if match.path.hasPrefix("/") {
                    guard !match.path.hasPrefix("//"), !roots.isEmpty,
                          let decoded = match.path.removingPercentEncoding else { return nil }
                    imageURL = URL(fileURLWithPath: decoded).standardizedFileURL
                    guard roots.contains(where: { imageURL.pathComponents.starts(with: $0) }) else { return nil }
                } else {
                    guard shouldInline(match.path) else { return nil }
                    imageURL = resolveImageURL(match.path, relativeTo: resolvedBaseDirectory).standardizedFileURL
                }
                guard mimeType(for: imageURL) != nil else { return nil }

                // Do not turn a symlink into an implicit escape from the explicitly named path.
                guard imageURL.resolvingSymlinksInPath().standardizedFileURL == imageURL else { return nil }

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
            if lowercased.hasPrefix("file://") {
                if let fileURL = URL(string: match.path), fileURL.isFileURL, mimeType(for: fileURL) != nil {
                    causes.insert(.absolutePath)
                }
                continue
            }
            if match.path.hasPrefix("/") {
                let decoded = match.path.removingPercentEncoding ?? match.path
                if mimeType(for: URL(fileURLWithPath: decoded)) != nil { causes.insert(.absolutePath) }
                continue
            }
            let imageURL = resolveImageURL(match.path, relativeTo: base).standardizedFileURL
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
            return String(path[path.index(after: path.startIndex)..<end])
        }
        if let range = path.range(of: #"\s+(?:"[^"]*"|'[^']*')$"#, options: .regularExpression) {
            path.removeSubrange(range)
        }
        return path.replacingOccurrences(of: #"\\([() ])"#, with: "$1", options: .regularExpression)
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

    private static func mimeType(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        default: return nil
        }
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
