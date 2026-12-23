import Darwin
import Foundation

/// A clicked local link resolved against the current document.
struct LocalLinkTarget: Equatable {
    let url: URL
    /// Percent-decoded `#fragment` from the original href, when present.
    let fragment: String?
    /// 1-based source line taken from an editor-style `path:line[:column]` suffix.
    let line: Int?
}

/// What clicking a resolved local link asks FluxMarkdown to do.
enum LocalLinkAction: Equatable {
    /// Open the file in FluxMarkdown itself, optionally at a source line or anchor.
    case openFluxMarkdown(DocumentPosition?)
    /// Hand an existing non-document file to its macOS application.
    case openExternally
}

/// Classified destination for any clicked href from the renderer.
enum LinkDestinationRoute: Equatable {
    case externalURL(URL)
    case localLink(LocalLinkTarget)
    case localProbeTimedOut(String)
    case unsupportedScheme(String)
    case ignore
}

enum LinkNavigation {
    /// Bounded concurrent queue for local filesystem probes so a slow mounted volume never
    /// blocks unrelated external URLs or clicks in other windows (Q16-09).
    private static let localProbeQueue = DispatchQueue(
        label: "com.xykong.Markdown.LinkNavigation.LocalProbe",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let localProbeCapLock = NSLock()
    private static var activeLocalProbes = 0
    private static let maxConcurrentLocalProbes = 4
    static let defaultLocalProbeTimeout: TimeInterval = 5.0
    /// Test hooks for verifying non-blocking external clicks and bounded local probe timeouts (Q16-09).
    static var localProbeTimeoutForTesting: TimeInterval?
    static var localFileExistsForTesting: ((String) -> Bool)?

    private static func tryAcquireLocalProbeSlot() -> Bool {
        localProbeCapLock.lock()
        defer { localProbeCapLock.unlock() }
        guard activeLocalProbes < maxConcurrentLocalProbes else { return false }
        activeLocalProbes += 1
        return true
    }

    private static func releaseLocalProbeSlot() {
        localProbeCapLock.lock()
        activeLocalProbes = max(0, activeLocalProbes - 1)
        localProbeCapLock.unlock()
    }

    /// Document types that FluxMarkdown both hosts and can position inside.
    static let documentExtensions: Set<String> = ["md", "mdx", "markdown", "mdown", "mkd", "mkdn", "mkdown", "mdwn", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "tsv"]

    /// Pure non-blocking classification for destinations that require zero filesystem access
    /// (`#anchor`, `//...`, `http://`, `https://`, `mailto:`, and unsupported URI schemes) (Q16-09).
    /// Returns `nil` only for local link candidates that require filesystem resolution.
    static func classifyNonLocalHref(_ href: String) -> LinkDestinationRoute? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignore }
        if trimmed.hasPrefix("#") { return .ignore }

        // Protocol-relative URL (e.g. `//example.org/docs`) -> HTTPS external URL, never local path.
        if trimmed.hasPrefix("//") {
            if let url = URL(string: "https:" + trimmed), url.host != nil {
                return .externalURL(url)
            }
            return .unsupportedScheme(trimmed)
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            if let url = URL(string: trimmed) {
                return .externalURL(url)
            }
            return .unsupportedScheme(trimmed)
        }

        // Detect non-file URI schemes (`scheme:...`) while preserving editor-style `file:line[:col]` targets.
        if !lower.hasPrefix("file://"), let scheme = leadingURIScheme(in: trimmed) {
            let afterColon = trimmed[trimmed.index(after: trimmed.firstIndex(of: ":")!)...]
            let isEditorLineTarget = !afterColon.hasPrefix("//") && isEditorLineOrColumnSuffix(afterColon)
            if !isEditorLineTarget {
                _ = scheme
                return .unsupportedScheme(trimmed)
            }
        }

        return nil
    }

    /// Routes an href with case-insensitive scheme matching (`http:`, `https:`, `mailto:`, `file:`,
    /// protocol-relative `//...`) and rejects unknown schemes without turning them into local paths.
    static func routeHref(_ href: String, relativeTo fileURL: URL?) -> LinkDestinationRoute {
        if let nonLocal = classifyNonLocalHref(href) {
            return nonLocal
        }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fileURL else { return .ignore }
        guard let target = resolveLocalLink(href: trimmed, relativeTo: fileURL) else { return .ignore }
        return .localLink(target)
    }

    /// Resolves a clicked href without stalling unrelated clicks: pure external/ignored/unsupported
    /// destinations classify immediately without entering any filesystem queue, while local probes
    /// run on a bounded concurrent queue under a per-click deadline and settle at most once (Q16-09).
    static func routeHrefAsync(
        _ href: String,
        relativeTo fileURL: URL?,
        timeout: TimeInterval? = nil,
        completion: @escaping (LinkDestinationRoute) -> Void
    ) {
        if let nonLocal = classifyNonLocalHref(href) {
            DispatchQueue.main.async {
                completion(nonLocal)
            }
            return
        }
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fileURL else {
            DispatchQueue.main.async {
                completion(.ignore)
            }
            return
        }
        guard tryAcquireLocalProbeSlot() else {
            DispatchQueue.main.async {
                completion(.localProbeTimedOut(trimmed))
            }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timeoutTimer: DispatchSourceTimer?

        func settleOnce(_ route: LinkDestinationRoute) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let timer = timeoutTimer
            timeoutTimer = nil
            settleLock.unlock()
            timer?.cancel()
            DispatchQueue.main.async {
                completion(route)
            }
        }

        let effectiveTimeout = max(0.05, timeout ?? localProbeTimeoutForTesting ?? defaultLocalProbeTimeout)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + effectiveTimeout)
        timer.setEventHandler {
            settleOnce(.localProbeTimedOut(trimmed))
        }
        settleLock.lock()
        timeoutTimer = timer
        settleLock.unlock()
        timer.resume()

        localProbeQueue.async {
            defer { releaseLocalProbeSlot() }
            let route: LinkDestinationRoute
            if let target = resolveLocalLink(href: trimmed, relativeTo: fileURL) {
                route = .localLink(target)
            } else {
                route = .ignore
            }
            settleOnce(route)
        }
    }

    /// Resolves a clicked local href, accepting the `path:line[:column]` form that
    /// editors and chat tools emit (e.g. `/src/Foo.java:57`). The suffix is only
    /// stripped when the literal target is missing and the stripped file exists, so
    /// a real file whose name contains a colon keeps winning.
    static func resolveLocalLink(href: String, relativeTo fileURL: URL) -> LocalLinkTarget? {
        let parts = splitRawHref(href)
        guard !parts.path.isEmpty else { return nil }
        guard let target = resolveLocalURL(href: parts.path, relativeTo: fileURL) else { return nil }
        let existsCheck = localFileExistsForTesting ?? { FileManager.default.fileExists(atPath: $0) }
        if existsCheck(target.path) {
            return LocalLinkTarget(url: target, fragment: parts.fragment, line: nil)
        }
        guard let reference = lineReference(in: target), isRegularFile(reference.url) else {
            return LocalLinkTarget(url: target, fragment: parts.fragment, line: nil)
        }
        return LocalLinkTarget(url: reference.url, fragment: parts.fragment, line: reference.line)
    }

    /// Resolves a local href (without re-parsing a percent-decoded string as a URL, so `%23`/`%3F`
    /// remain literal filename characters) while preserving POSIX symlink traversal for `..`.
    static func resolveLocalURL(href: String, relativeTo fileURL: URL) -> URL? {
        guard !href.isEmpty, !href.hasPrefix("#") else { return nil }

        let rawPath = splitRawHref(href).path
        guard !rawPath.isEmpty else { return nil }

        // Parse `file://` URLs directly from their raw percent-encoded representation so `%23` / `%3F`
        // do not split the filename into a fragment or query.
        if rawPath.lowercased().hasPrefix("file://") {
            let afterScheme = String(rawPath.dropFirst("file://".count))
            let pathPortion: String
            if afterScheme.hasPrefix("/") {
                pathPortion = afterScheme
            } else if afterScheme.lowercased().hasPrefix("localhost/") {
                pathPortion = String(afterScheme.dropFirst("localhost".count))
            } else if let url = URL(string: rawPath), url.isFileURL {
                return resolveIfContainsParentSegments(url)
            } else {
                return nil
            }
            let decodedPath = MarkdownImageDataCollector.decodePercentEscapesLenient(pathPortion)
            guard !decodedPath.isEmpty else { return nil }
            return resolveIfContainsParentSegments(URL(fileURLWithPath: decodedPath))
        }

        let decoded = MarkdownImageDataCollector.decodePercentEscapesLenient(rawPath)
        guard !decoded.isEmpty else { return nil }

        if decoded.hasPrefix("/") {
            return resolveIfContainsParentSegments(URL(fileURLWithPath: decoded))
        }

        // Preserve uncollapsed `..` segments when joining relative to `baseDir` so POSIX `realpath`
        // traverses directory symlinks before resolving `..` (e.g. `symlink_dir/../index.md`).
        let hasParentSegment = decoded.split(separator: "/").contains("..")
        if hasParentSegment {
            let baseDirPath = fileURL.deletingLastPathComponent().path
            let rawJoined = (baseDirPath.hasSuffix("/") ? baseDirPath : baseDirPath + "/") + decoded
            if let resolved = posixRealpath(rawJoined) {
                return URL(fileURLWithPath: resolved)
            }
            let nsJoined = rawJoined as NSString
            let parentRaw = nsJoined.deletingLastPathComponent
            let leaf = nsJoined.lastPathComponent
            if !leaf.isEmpty, leaf != ".", leaf != "..", let resolvedParent = posixRealpath(parentRaw) {
                return URL(fileURLWithPath: resolvedParent).appendingPathComponent(leaf)
            }
        }

        // Pure lexical path join preserving original prefix (e.g. `/tmp` or `/var/folders`) when no symlink `..` traversal is needed.
        var targetURL = fileURL.deletingLastPathComponent()
        for component in decoded.split(separator: "/") {
            let componentStr = String(component)
            if componentStr == ".." {
                targetURL.deleteLastPathComponent()
            } else if componentStr != "." {
                targetURL.appendPathComponent(componentStr)
            }
        }
        return targetURL
    }

    /// Text to place on the pasteboard for a destination that could not be opened:
    /// a plain filesystem path for local files, the full URL otherwise.
    static func clipboardText(for url: URL) -> String {
        url.isFileURL ? url.path : url.absoluteString
    }

    /// Chooses between in-app document navigation (line or anchor) and handing the
    /// file to macOS. Editor-style line suffixes only apply to documents, so a source
    /// file such as `Foo.java:57` opens its file instead of failing.
    static func action(for link: LocalLinkTarget) -> LocalLinkAction {
        guard documentExtensions.contains(link.url.pathExtension.lowercased()) else { return .openExternally }
        if let line = link.line { return .openFluxMarkdown(.line(line)) }
        if let fragment = link.fragment, !fragment.isEmpty { return .openFluxMarkdown(.anchor(fragment)) }
        return .openFluxMarkdown(nil)
    }

    // MARK: - Helpers

    private static func resolveIfContainsParentSegments(_ url: URL) -> URL {
        guard url.pathComponents.contains("..") else { return url }
        if let resolved = posixRealpath(url.path) {
            return URL(fileURLWithPath: resolved)
        }
        let parent = url.deletingLastPathComponent().path
        let leaf = url.lastPathComponent
        if !leaf.isEmpty, leaf != ".", leaf != "..", let resolvedParent = posixRealpath(parent) {
            return URL(fileURLWithPath: resolvedParent).appendingPathComponent(leaf)
        }
        return url.standardizedFileURL
    }

    private static func posixRealpath(_ path: String) -> String? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        guard let ptr = Darwin.realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    /// Splits raw href into `(pathWithoutQueryOrFragment, percentDecodedFragment)` BEFORE decoding the path.
    private static func splitRawHref(_ href: String) -> (path: String, fragment: String?) {
        let withoutFragment: String
        let rawFragment: String?
        if let hashIndex = href.firstIndex(of: "#") {
            withoutFragment = String(href[href.startIndex..<hashIndex])
            rawFragment = String(href[href.index(after: hashIndex)...])
        } else {
            withoutFragment = href
            rawFragment = nil
        }

        let pathOnly: String
        if let queryIndex = withoutFragment.firstIndex(of: "?") {
            pathOnly = String(withoutFragment[withoutFragment.startIndex..<queryIndex])
        } else {
            pathOnly = withoutFragment
        }

        let decodedFragment = rawFragment.map { MarkdownImageDataCollector.decodePercentEscapesLenient($0) }
        return (pathOnly, decodedFragment)
    }

    private static func leadingURIScheme(in value: String) -> String? {
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let prefix = value[value.startIndex..<colon]
        guard let first = prefix.first, first.isASCII && first.isLetter else { return nil }
        for ch in prefix {
            let valid = ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
            if !valid { return nil }
        }
        // Reject file names with dots when followed by a numeric line reference (`Foo.java:57`).
        return String(prefix)
    }

    private static func isEditorLineOrColumnSuffix(_ remainder: Substring) -> Bool {
        let withoutFrag = remainder.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? remainder
        let withoutQuery = withoutFrag.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? withoutFrag
        let fields = withoutQuery.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 1 || fields.count == 2 else { return false }
        return fields.allSatisfy { numericField($0) != nil }
    }

    // MARK: - Editor-style suffixes

    /// Splits `name:line[:column]` into the real file name and its 1-based line.
    private static func splitLineSuffix(_ component: String) -> (name: String, line: Int)? {
        let fields = component.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2 || fields.count == 3 else { return nil }
        let name = String(fields[0])
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        guard let line = numericField(fields[1]) else { return nil }
        if fields.count == 3, numericField(fields[2]) == nil { return nil }
        return (name, line)
    }

    private static func lineReference(in url: URL) -> (url: URL, line: Int)? {
        guard let split = splitLineSuffix(url.lastPathComponent) else { return nil }
        return (url.deletingLastPathComponent().appendingPathComponent(split.name), split.line)
    }

    private static func numericField(_ field: Substring) -> Int? {
        guard !field.isEmpty, field.count <= 9,
              field.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(field), value > 0, value <= 9_999_999 else { return nil }
        return value
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }
}
