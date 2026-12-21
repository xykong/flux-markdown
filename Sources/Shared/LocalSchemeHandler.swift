import WebKit
import os.log

class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "LocalSchemeHandler")
    private let stateLock = NSLock()
    private var authorizedResourcesByPath: [String: AuthorizedLocalResource] = [:]
    private var prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = []
    private var activeLimits: MarkdownImageDataCollector.Limits = .default
    private let resourceQueue = DispatchQueue(label: "com.xykong.Markdown.images", qos: .userInitiated)
    private var activeTasks: [ObjectIdentifier: (token: UUID, generation: Int)] = [:]
    private var loadedBytes: [String: Int] = [:]
    private var resourceGeneration = 0
    private var _baseDirectory: URL?

    var onReadFailure: (() -> Void)?
    /// Generation-scoped read failure callback so callers can ignore stale image failures
    /// from superseded documents or renders and deduplicate/respect dismissal per generation.
    var onReadFailureWithGeneration: ((Int) -> Void)?

    /// Test hook for deterministic async cancellation and I/O boundary testing.
    var readResourceOverride: ((AuthorizedLocalResource, Int, @escaping () -> Bool) throws -> Data)?

    var baseDirectory: URL? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _baseDirectory
        }
        set {
            stateLock.lock()
            _baseDirectory = newValue
            stateLock.unlock()
        }
    }

    var limits: MarkdownImageDataCollector.Limits {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return activeLimits
        }
        set {
            stateLock.lock()
            activeLimits = newValue
            stateLock.unlock()
        }
    }

    /// Immediately revokes all current image authorizations and advances the resource generation
    /// so any queued or in-flight scheme reads for the previous document abort without firing callbacks.
    func invalidateResources() {
        stateLock.lock()
        resourceGeneration += 1
        loadedBytes.removeAll()
        authorizedResourcesByPath.removeAll()
        prefixAliases.removeAll()
        _baseDirectory = nil
        stateLock.unlock()
    }

    /// Atomically installs a pre-validated, descriptor-bound resource snapshot computed off the main thread.
    /// Performs zero filesystem I/O on the calling thread. Returns the new resource generation.
    @discardableResult
    func setAuthorizedResources(
        _ resources: [AuthorizedLocalResource],
        baseDirectory: URL?,
        prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = []
    ) -> Int {
        var map: [String: AuthorizedLocalResource] = [:]
        map.reserveCapacity(resources.count)
        for resource in resources {
            map[resource.canonicalPath] = resource
        }
        stateLock.lock()
        resourceGeneration += 1
        let assigned = resourceGeneration
        loadedBytes.removeAll()
        _baseDirectory = baseDirectory
        authorizedResourcesByPath = map
        self.prefixAliases = prefixAliases
        stateLock.unlock()
        return assigned
    }

    struct AuthorizedResourcesSnapshot: Sendable {
        let generation: Int
        let resources: [String: AuthorizedLocalResource]
        let prefixAliases: [(rawPrefix: String, canonicalPrefix: String)]
        let limits: MarkdownImageDataCollector.Limits

        func resolve(rawTarget: String) -> AuthorizedLocalResource? {
            let unescaped = rawTarget.replacingOccurrences(of: "&amp;", with: "&")
            let stripped: String
            if unescaped.lowercased().hasPrefix("local-md://") {
                stripped = String(unescaped.dropFirst("local-md://".count))
            } else if unescaped.lowercased().hasPrefix("file://") {
                stripped = String(unescaped.dropFirst("file://".count))
            } else {
                stripped = unescaped
            }
            // Strip query and fragment without losing literal commas/spaces/quotes in filenames.
            let withoutFragment = stripped.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? stripped
            let rawPath = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment
            let decodedPath = MarkdownImageDataCollector.decodePercentEscapesLenient(rawPath)
            let normalized = decodedPath.hasPrefix("/") ? decodedPath : "/" + decodedPath
            let standardized = URL(fileURLWithPath: normalized).standardizedFileURL.path
            if let direct = resources[standardized] {
                return direct
            }
            for alias in prefixAliases {
                if standardized == alias.rawPrefix, let hit = resources[alias.canonicalPrefix] {
                    return hit
                }
                let rawWithSlash = alias.rawPrefix.hasSuffix("/") ? alias.rawPrefix : alias.rawPrefix + "/"
                if standardized.hasPrefix(rawWithSlash) {
                    let suffix = String(standardized.dropFirst(rawWithSlash.count))
                    let remapped = (alias.canonicalPrefix.hasSuffix("/") ? alias.canonicalPrefix : alias.canonicalPrefix + "/") + suffix
                    if let hit = resources[remapped] {
                        return hit
                    }
                }
            }
            return nil
        }
    }

    /// Snapshot of currently authorized resources for revision-consistent exports.
    func currentAuthorizedResourcesSnapshot() -> AuthorizedResourcesSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return AuthorizedResourcesSnapshot(
            generation: resourceGeneration,
            resources: authorizedResourcesByPath,
            prefixAliases: prefixAliases,
            limits: activeLimits
        )
    }

    /// Legacy/test convenience property. Prefer `setAuthorizedResources(_:baseDirectory:prefixAliases:)`
    /// in production paths to avoid resolving symlinks on the main thread.
    var allowedFileURLs: Set<URL> {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return Set(authorizedResourcesByPath.values.map(\.canonicalURL))
        }
        set {
            var map: [String: AuthorizedLocalResource] = [:]
            var aliases: [(rawPrefix: String, canonicalPrefix: String)] = []
            for rawURL in newValue {
                let standardizedRaw = rawURL.standardizedFileURL
                let canonical = standardizedRaw.resolvingSymlinksInPath().standardizedFileURL
                guard let mime = MarkdownImageDataCollector.mimeType(for: canonical) else { continue }
                let parent = canonical.deletingLastPathComponent().standardizedFileURL
                let leaf = canonical.lastPathComponent
                guard !leaf.isEmpty else { continue }
                guard let statInfo = try? BoundedFileReader.statSecureNoFollow(
                    relativeTo: parent,
                    relativeComponents: [leaf]
                ) else { continue }
                let resource = AuthorizedLocalResource(
                    canonicalURL: canonical,
                    trustedRootURL: parent,
                    relativeComponents: [leaf],
                    identity: statInfo.identity,
                    size: statInfo.size,
                    mimeType: mime,
                    modifiedSec: statInfo.stat.st_mtimespec.tv_sec,
                    modifiedNsec: statInfo.stat.st_mtimespec.tv_nsec
                )
                map[canonical.path] = resource
                let rawParent = standardizedRaw.deletingLastPathComponent().path
                if rawParent != parent.path {
                    aliases.append((rawParent, parent.path))
                }
            }
            stateLock.lock()
            resourceGeneration += 1
            loadedBytes.removeAll()
            authorizedResourcesByPath = map
            prefixAliases = aliases
            stateLock.unlock()
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }

        stateLock.lock()
        let hasBase = _baseDirectory != nil
        let generation = resourceGeneration
        let readLimits = activeLimits
        let resource = hasBase ? lookupAuthorizedResourceLocked(for: url) : nil
        stateLock.unlock()

        guard hasBase else {
            os_log("🔴 Base directory not set", log: logger, type: .error)
            urlSchemeTask.didFailWithError(NSError(domain: "LocalSchemeHandler", code: -1, userInfo: [NSLocalizedDescriptionKey: "Base directory not set"]))
            return
        }

        let filePath = resolveFilePath(from: url)
        os_log("🔵 Start loading resource: %{private}@", log: logger, type: .debug, filePath)

        guard let resource else {
            os_log("Local image unavailable or not in the document allowlist", log: logger, type: .error)
            onReadFailure?()
            onReadFailureWithGeneration?(generation)
            urlSchemeTask.didFailWithError(NSError(domain: "LocalSchemeHandler", code: -3, userInfo: [NSLocalizedDescriptionKey: "Resource unavailable or not allowed"]))
            return
        }

        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        stateLock.lock()
        activeTasks[key] = (token: token, generation: generation)
        stateLock.unlock()

        let readOverride = self.readResourceOverride

        resourceQueue.async { [weak self] in
            guard let self else { return }

            let isCancelled: () -> Bool = { [weak self] in
                guard let self else { return true }
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                guard self.resourceGeneration == generation,
                      let active = self.activeTasks[key],
                      active.token == token else {
                    return true
                }
                return false
            }

            // Skip opening or reading if task was already stopped or document generation changed.
            if isCancelled() {
                DispatchQueue.main.async {
                    self.finishIfSuperseded(task: urlSchemeTask, key: key, token: token, generation: generation)
                }
                return
            }

            // Compute remaining aggregate budget before reading so an oversized or growing file cannot overrun it.
            let maxReadBytes: Int
            do {
                self.stateLock.lock()
                let currentGen = self.resourceGeneration
                let alreadyCount = self.loadedBytes.count
                let alreadyBytes = self.loadedBytes.values.reduce(0, +)
                let alreadyHasKey = self.loadedBytes[resource.canonicalPath] != nil
                let currentLimits = self.activeLimits
                self.stateLock.unlock()

                guard currentGen == generation else {
                    DispatchQueue.main.async {
                        self.finishIfSuperseded(task: urlSchemeTask, key: key, token: token, generation: generation)
                    }
                    return
                }
                if !alreadyHasKey && alreadyCount >= currentLimits.maxImageCount {
                    throw CocoaError(.fileReadTooLarge)
                }
                let existingSize = self.existingLoadedSize(for: resource.canonicalPath, generation: generation)
                let adjustedUsed = max(0, alreadyBytes - existingSize)
                let totalLimit = Int(min(currentLimits.maxTotalBytes, UInt64(Int.max)))
                guard adjustedUsed <= totalLimit else {
                    throw CocoaError(.fileReadTooLarge)
                }
                let remainingTotal = totalLimit - adjustedUsed
                let perImageLimit = Int(min(readLimits.maxImageBytes, UInt64(Int.max)))
                maxReadBytes = min(perImageLimit, remainingTotal)
            } catch {
                DispatchQueue.main.async {
                    self.completeTask(urlSchemeTask, key: key, token: token, generation: generation, url: url, resource: resource, result: .failure(error))
                }
                return
            }

            let result = Result<Data, Error> {
                if let readOverride {
                    return try readOverride(resource, maxReadBytes, isCancelled)
                }
                return try resource.readBounded(maxBytes: maxReadBytes, shouldCancel: isCancelled)
            }

            // Re-check cancellation before hopping to main thread.
            if isCancelled() {
                DispatchQueue.main.async {
                    self.finishIfSuperseded(task: urlSchemeTask, key: key, token: token, generation: generation)
                }
                return
            }

            DispatchQueue.main.async {
                self.completeTask(urlSchemeTask, key: key, token: token, generation: generation, url: url, resource: resource, result: result)
            }
        }
    }

    private func existingLoadedSize(for path: String, generation: Int) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard resourceGeneration == generation else { return 0 }
        return loadedBytes[path] ?? 0
    }

    private func finishIfSuperseded(task: WKURLSchemeTask, key: ObjectIdentifier, token: UUID, generation: Int) {
        stateLock.lock()
        guard let active = activeTasks[key], active.token == token else {
            stateLock.unlock()
            return
        }
        activeTasks.removeValue(forKey: key)
        let currentGen = resourceGeneration
        stateLock.unlock()
        if currentGen != generation {
            task.didFailWithError(CocoaError(.userCancelled))
        }
    }

    private func completeTask(
        _ urlSchemeTask: WKURLSchemeTask,
        key: ObjectIdentifier,
        token: UUID,
        generation: Int,
        url: URL,
        resource: AuthorizedLocalResource,
        result: Result<Data, Error>
    ) {
        stateLock.lock()
        guard let active = activeTasks[key], active.token == token else {
            stateLock.unlock()
            return
        }
        activeTasks.removeValue(forKey: key)
        let currentGeneration = resourceGeneration
        var budget = loadedBytes
        let currentLimits = activeLimits
        stateLock.unlock()

        guard currentGeneration == generation else {
            urlSchemeTask.didFailWithError(CocoaError(.userCancelled))
            return
        }

        do {
            let data = try result.get()
            budget[resource.canonicalPath] = data.count
            guard budget.count <= currentLimits.maxImageCount,
                  UInt64(budget.values.reduce(0, +)) <= currentLimits.maxTotalBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            stateLock.lock()
            if resourceGeneration == generation {
                loadedBytes = budget
            }
            stateLock.unlock()
            urlSchemeTask.didReceive(buildResponse(for: url, data: data))
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue {
                urlSchemeTask.didFailWithError(error)
                return
            }
            LocalResourceDiagnostics.log(error, operation: "scheme-read")
            onReadFailure?()
            onReadFailureWithGeneration?(generation)
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        stateLock.lock()
        activeTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
        stateLock.unlock()
    }

    func resolveFilePath(from url: URL) -> String {
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            if let host = components.host, !host.isEmpty {
                return "/" + host + components.path
            }
            return components.path
        }

        if let host = url.host, !host.isEmpty {
            return "/" + host + url.path
        }
        return url.path
    }

    /// Pure in-memory lookup (zero filesystem syscalls) resolving pre-validated resources.
    func resolveContainedFileURL(from url: URL) -> URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _baseDirectory != nil else { return nil }
        return lookupAuthorizedResourceLocked(for: url)?.canonicalURL
    }

    func resolveAuthorizedResource(for url: URL) -> AuthorizedLocalResource? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard _baseDirectory != nil else { return nil }
        return lookupAuthorizedResourceLocked(for: url)
    }

    private func lookupAuthorizedResourceLocked(for url: URL) -> AuthorizedLocalResource? {
        let rawPath = resolveFilePath(from: url)
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard MarkdownImageDataCollector.mimeType(for: URL(fileURLWithPath: standardized)) != nil else {
            return nil
        }
        if let direct = authorizedResourcesByPath[standardized] {
            return direct
        }
        for alias in prefixAliases {
            let prefixWithSlash = alias.rawPrefix.hasSuffix("/") ? alias.rawPrefix : alias.rawPrefix + "/"
            if standardized.hasPrefix(prefixWithSlash) {
                let suffix = String(standardized.dropFirst(alias.rawPrefix.count))
                let mapped = alias.canonicalPrefix + suffix
                if let resource = authorizedResourcesByPath[mapped] {
                    return resource
                }
            }
        }
        for osPrefix in ["/tmp/", "/var/", "/etc/"] {
            if standardized.hasPrefix(osPrefix) {
                let mapped = "/private" + standardized
                if let resource = authorizedResourcesByPath[mapped] {
                    return resource
                }
            }
        }
        return nil
    }

    func buildResponse(for url: URL, data: Data) -> URLResponse {
        let mime = mimeType(for: url)
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache, no-store, must-revalidate"
        ]

        if let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            return httpResponse
        }

        return URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
    }

    private func mimeType(for url: URL) -> String {
        let fileURL = URL(fileURLWithPath: resolveFilePath(from: url))
        return MarkdownImageDataCollector.mimeType(for: fileURL) ?? "application/octet-stream"
    }
}
