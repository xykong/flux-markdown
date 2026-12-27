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
    private static let globalArrivalLock = NSLock()
    private static var globalArrivalSequence: UInt64 = 0

    /// Allocates a process-wide monotonic arrival sequence shared across external URL events
    /// and in-app cross-file link clicks so resolution order never overrides user click order (H24-32).
    static func nextArrivalSequence() -> UInt64 {
        globalArrivalLock.lock()
        defer { globalArrivalLock.unlock() }
        globalArrivalSequence &+= 1
        return globalArrivalSequence
    }
    private var requests: [String: (UUID, DocumentPosition)] = [:]
    private var claimsByPath: [String: (requestID: UUID, claimantID: UUID)] = [:]
    private var standardizedToCanonical: [String: String] = [:]
    private var order: [String] = []
    /// Per-canonical-document arrival high-water marks retained across consumption/discard so a
    /// late-resolving URL alias can never overtake a newer document handoff (H22-06).
    private var highWaterByPath: [String: UInt64] = [:]
    private var highWaterOrder: [String] = []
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
    /// Sets a pending position/search request (unconditional API for direct callers).
    @discardableResult func set(
        _ position: DocumentPosition,
        for url: URL,
        canonicalPath: String? = nil
    ) -> UUID {
        setIfNewer(position, for: url, canonicalPath: canonicalPath, arrivalSequence: nil) ?? UUID()
    }
    /// Maintains a strict 1-to-1 invariant between `highWaterByPath` and `highWaterOrder`,
    /// retaining all currently pending requests while capping non-pending recent history at 256
    /// entries so consumed, discarded, or capacity-evicted paths never leak outside eviction order (Q33-17).
    private func pruneHighWaterHistoryLocked() {
        var nonPendingCount = 0
        for path in highWaterOrder where requests[path] == nil {
            nonPendingCount += 1
        }
        guard nonPendingCount > 256 else { return }
        var toEvict = nonPendingCount - 256
        var idx = 0
        while toEvict > 0 && idx < highWaterOrder.count {
            let candidate = highWaterOrder[idx]
            if requests[candidate] == nil {
                highWaterOrder.remove(at: idx)
                highWaterByPath.removeValue(forKey: candidate)
                toEvict -= 1
            } else {
                idx += 1
            }
        }
    }

    internal var highWaterCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return highWaterByPath.count
    }

    internal var highWaterOrderCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return highWaterOrder.count
    }

    /// Sets a pending position/search request, returning `nil` if `arrivalSequence` is older than
    /// a newer arrival already recorded for the same canonical path (even if already consumed) (H22-06).
    @discardableResult func setIfNewer(
        _ position: DocumentPosition,
        for url: URL,
        canonicalPath: String? = nil,
        arrivalSequence: UInt64?
    ) -> UUID? {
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
        if let arrivalSequence {
            if let existingHigh = highWaterByPath[path], arrivalSequence < existingHigh {
                return nil
            }
            highWaterByPath[path] = arrivalSequence
            highWaterOrder.removeAll { $0 == path }
            highWaterOrder.append(path)
        }
        let id = UUID()
        requests[path] = (id, position)
        claimsByPath.removeValue(forKey: path)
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
            claimsByPath.removeValue(forKey: evicted)
            standardizedToCanonical = standardizedToCanonical.filter { $0.value != evicted }
        }
        pruneHighWaterHistoryLocked()
        return id
    }
    /// Records a position-less arrival (e.g. clicking a cross-file link without a heading/line)
    /// against the same per-canonical-path high-water mark, returning `false` if superseded by
    /// a newer arrival and clearing any older pending position when accepted (H24-32).
    @discardableResult func recordArrivalIfNewer(
        for url: URL,
        canonicalPath: String,
        arrivalSequence: UInt64
    ) -> Bool {
        let std = url.standardizedFileURL.path
        lock.lock(); defer { lock.unlock() }
        if let existingHigh = highWaterByPath[canonicalPath], arrivalSequence < existingHigh {
            return false
        }
        highWaterByPath[canonicalPath] = arrivalSequence
        highWaterOrder.removeAll { $0 == canonicalPath }
        highWaterOrder.append(canonicalPath)
        requests.removeValue(forKey: canonicalPath)
        claimsByPath.removeValue(forKey: canonicalPath)
        order.removeAll { $0 == canonicalPath }
        // Q29-14: Retire ALL alias mappings targeting the invalidated canonical path (and any stale
        // alias for the arriving spelling) so a retargeted symlink can never consume a later request for A.
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != canonicalPath }
        standardizedToCanonical.removeValue(forKey: std)
        pruneHighWaterHistoryLocked()
        return true
    }

    func isArrivalCurrent(_ arrivalSequence: UInt64, forCanonicalPath canonicalPath: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let existingHigh = highWaterByPath[canonicalPath] else { return true }
        return arrivalSequence >= existingHigh
    }

    func resetHighWaterForTesting() {
        lock.lock(); defer { lock.unlock() }
        highWaterByPath.removeAll()
        highWaterOrder.removeAll()
    }
    func peek(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> (id: UUID, position: DocumentPosition)? {
        guard hasPendingRequests else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = requests[path] else { return nil }
        return (id: entry.0, position: entry.1)
    }
    /// Atomically claims a pending request for `claimantID` before evaluating JavaScript so two
    /// windows viewing the same canonical file never both execute navigation or Find for the same
    /// request (H34-05). Returns `true` if unclaimed or already claimed by `claimantID`.
    @discardableResult
    func claim(
        for url: URL,
        id: UUID,
        claimantID: UUID,
        canonicalPath: String? = nil,
        allowBlockingResolve: Bool = true
    ) -> Bool {
        guard hasPendingRequests else { return false }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard requests[path]?.0 == id else { return false }
        if let existing = claimsByPath[path], existing.requestID == id {
            return existing.claimantID == claimantID
        }
        claimsByPath[path] = (requestID: id, claimantID: claimantID)
        return true
    }

    /// Returns `true` when `id` is actively claimed by a different coordinator/window (H34-05).
    func isClaimedByOther(
        for url: URL,
        id: UUID,
        claimantID: UUID,
        canonicalPath: String? = nil,
        allowBlockingResolve: Bool = true
    ) -> Bool {
        guard hasPendingRequests else { return false }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let existing = claimsByPath[path], existing.requestID == id else { return false }
        return existing.claimantID != claimantID
    }

    /// Releases a previously held claim if the claimant disappears before completing execution (H34-05).
    func releaseClaim(
        for url: URL,
        id: UUID,
        claimantID: UUID,
        canonicalPath: String? = nil,
        allowBlockingResolve: Bool = true
    ) {
        guard hasPendingRequests else { return }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return }
        lock.lock(); defer { lock.unlock() }
        if let existing = claimsByPath[path], existing.requestID == id, existing.claimantID == claimantID {
            claimsByPath.removeValue(forKey: path)
        }
    }

    func consume(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> DocumentPosition? {
        guard hasPendingRequests else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        order.removeAll { $0 == path }
        claimsByPath.removeValue(forKey: path)
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
        let removed = requests.removeValue(forKey: path)?.1
        pruneHighWaterHistoryLocked()
        return removed
    }
    /// Discards pending request `id` for `url`. When `claimantID` is provided, atomically refuses
    /// to discard a request actively claimed by a different coordinator/window so closing a second
    /// window viewing the same file cannot wipe the first window's Find or jump request (H35-06).
    func discard(
        for url: URL,
        id: UUID,
        claimantID: UUID? = nil,
        canonicalPath: String? = nil,
        allowBlockingResolve: Bool = true
    ) {
        guard hasPendingRequests else { return }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return }
        lock.lock(); defer { lock.unlock() }
        guard requests[path]?.0 == id else { return }
        if let claimantID,
           let existingClaim = claimsByPath[path],
           existingClaim.requestID == id,
           existingClaim.claimantID != claimantID {
            return
        }
        requests.removeValue(forKey: path)
        claimsByPath.removeValue(forKey: path)
        order.removeAll { $0 == path }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
        pruneHighWaterHistoryLocked()
    }
}
