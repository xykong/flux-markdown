import Foundation

enum DocumentPosition: Equatable {
    case line(Int)
    case anchor(String)
    case search
    var arguments: [String: Any] {
        switch self {
        case .line(let line): return ["line": min(line, 9_007_199_254_740_991)]
        case .anchor(let anchor): return ["anchor": anchor]
        case .search: return ["find": true]
        }
    }
}

struct DocumentOpenRequest {
    let fileURL: URL
    let position: DocumentPosition?
    let wantsSearch: Bool
    let windowPlacement: SearchWindowPlacement?

    static func searchURL(for fileURL: URL, placement: SearchWindowPlacement? = nil) -> URL? {
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/"), !fileURL.path.contains("\0") else { return nil }
        var components = URLComponents()
        components.scheme = "markdownpreview"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: fileURL.path), URLQueryItem(name: "find", value: "1")]
        if let placement { components.queryItems?.append(contentsOf: placement.queryItems) }
        return components.url
    }
    private static let allowedQueryNames: Set<String> = ["path", "find", "line", "frame", "screen"]
    private static let maxURLLengthBytes = 8192

    init?(url: URL) {
        guard url.absoluteString.utf8.count <= Self.maxURLLengthBytes,
              url.scheme?.lowercased() == "markdownpreview",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == "open",
              components.path.isEmpty || components.path == "/" else { return nil }
        let queryItems = components.queryItems ?? []
        guard queryItems.allSatisfy({ Self.allowedQueryNames.contains($0.name) }) else { return nil }
        let paths = queryItems.filter { $0.name == "path" }
        guard paths.count == 1, let path = paths.first?.value,
              path.hasPrefix("/"), !path.contains("\0") else { return nil }
        fileURL = URL(fileURLWithPath: path).standardizedFileURL
        let searches = queryItems.filter { $0.name == "find" }
        wantsSearch = searches.count == 1 && searches.first?.value == "1"
        windowPlacement = wantsSearch ? SearchWindowPlacement.decode(queryItems) : nil
        let lines = queryItems.filter { $0.name == "line" }
        if lines.count == 1, let value = lines.first?.value, !value.isEmpty,
           value.utf8.allSatisfy({ (48...57).contains($0) }), let line = Int(value), line > 0 {
            position = .line(line)
        } else if let anchor = components.fragment, !anchor.isEmpty, anchor.utf8.count <= 1024 {
            position = .anchor(anchor)
        } else { position = nil }
    }
}

/// File-scoped, bounded, single-use explicit navigation. UUIDs prevent failed
/// older opens from removing a newer request for the same document.
final class DocumentPositionStore {
    static let shared = DocumentPositionStore()
    static let searchRequests = DocumentPositionStore()
    static let notification = Notification.Name("FluxMarkdown.documentPositionRequested")
    private var requests: [String: (UUID, DocumentPosition)] = [:]
    private var standardizedToCanonical: [String: String] = [:]
    private var order: [String] = []
    private let lock = NSLock()
    /// Test hook invoked whenever synchronous filesystem `resolvingSymlinksInPath()` runs (H12-23).
    var onBlockingSymlinkResolveForTesting: ((Bool) -> Void)?

    private func resolveKey(_ url: URL, canonicalPath: String?, allowBlockingResolve: Bool = true) -> String? {
        if let canonicalPath { return canonicalPath }
        let std = url.standardizedFileURL.path
        lock.lock()
        let mapped = standardizedToCanonical[std] ?? (requests[std] != nil ? std : nil)
        lock.unlock()
        if let mapped { return mapped }
        guard allowBlockingResolve else { return nil }
        onBlockingSymlinkResolveForTesting?(Thread.isMainThread)
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    var hasPendingRequests: Bool {
        lock.lock(); defer { lock.unlock() }
        return !requests.isEmpty
    }
    @discardableResult func set(_ position: DocumentPosition, for url: URL, canonicalPath: String? = nil) -> UUID {
        // Resolve symlinks OUTSIDE the lock so a slow volume never stalls unrelated callers (H9-14).
        let std = url.standardizedFileURL.path
        let path: String
        if let canonicalPath {
            path = canonicalPath
        } else {
            onBlockingSymlinkResolveForTesting?(Thread.isMainThread)
            path = url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        lock.lock(); defer { lock.unlock() }
        let id = UUID()
        requests[path] = (id, position)
        if std != path {
            standardizedToCanonical[std] = path
        } else {
            // Clear any stale alias mapping when standardized and canonical paths coincide again,
            // preserving any pending canonical entry for the former symlink target (Q20-06).
            standardizedToCanonical.removeValue(forKey: std)
        }
        order.removeAll { $0 == path }; order.append(path)
        while order.count > 100 {
            let evicted = order.removeFirst()
            requests.removeValue(forKey: evicted)
            standardizedToCanonical = standardizedToCanonical.filter { $0.value != evicted }
        }
        return id
    }
    func peek(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> (id: UUID, position: DocumentPosition)? {
        guard hasPendingRequests else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = requests[path] else { return nil }
        return (id: entry.0, position: entry.1)
    }
    func consume(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> DocumentPosition? {
        guard hasPendingRequests else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        order.removeAll { $0 == path }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
        return requests.removeValue(forKey: path)?.1
    }
    func discard(for url: URL, id: UUID, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) {
        guard hasPendingRequests else { return }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return }
        lock.lock(); defer { lock.unlock() }
        guard requests[path]?.0 == id else { return }
        requests.removeValue(forKey: path)
        order.removeAll { $0 == path }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
    }
}
