import Foundation

struct SearchWindowPlacement: Equatable {
    struct Screen { let id: UInt32; let visibleFrame: CGRect }
    let frame: CGRect
    let displayID: UInt32
    init?(frame: CGRect, displayID: UInt32) {
        guard displayID > 0, !frame.isNull, !frame.isInfinite,
              [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height].allSatisfy({ $0.isFinite }),
              abs(frame.minX) <= 100_000, abs(frame.minY) <= 100_000,
              frame.size.width > 0, frame.size.height > 0, frame.size.width <= 20_000, frame.size.height <= 20_000 else { return nil }
        self.frame = frame; self.displayID = displayID
    }
    var queryItems: [URLQueryItem] {
        [URLQueryItem(name: "frame", value: [frame.origin.x, frame.origin.y, frame.width, frame.height].map { String(Double($0)) }.joined(separator: ",")),
         URLQueryItem(name: "screen", value: String(displayID))]
    }
    static func decode(_ items: [URLQueryItem]) -> SearchWindowPlacement? {
        let frames = items.filter { $0.name == "frame" }, screens = items.filter { $0.name == "screen" }
        guard frames.count == 1, screens.count == 1, let text = frames[0].value,
              let screen = screens[0].value, let id = UInt32(screen) else { return nil }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let values = parts.compactMap { Double($0) }
        guard parts.count == 4, values.count == 4 else { return nil }
        return SearchWindowPlacement(frame: CGRect(x: values[0], y: values[1], width: values[2], height: values[3]), displayID: id)
    }
    func fittedFrame(screens: [Screen]) -> CGRect? {
        let usable = screens.filter { !$0.visibleFrame.isNull && !$0.visibleFrame.isInfinite && $0.visibleFrame.width >= 320 && $0.visibleFrame.height >= 200 }
        guard !usable.isEmpty else { return nil }
        func area(_ screen: Screen) -> CGFloat {
            let intersection = frame.intersection(screen.visibleFrame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        func distance(_ screen: Screen) -> CGFloat {
            let dx = frame.midX - screen.visibleFrame.midX, dy = frame.midY - screen.visibleFrame.midY
            return dx * dx + dy * dy
        }
        let target = usable.first(where: { $0.id == displayID }) ?? usable.sorted {
            area($0) == area($1) ? distance($0) < distance($1) : area($0) > area($1)
        }[0]
        let visible = target.visibleFrame
        let width = min(max(frame.width, 320), visible.width), height = min(max(frame.height, 200), visible.height)
        return CGRect(x: min(max(frame.minX, visible.minX), visible.maxX - width),
                      y: min(max(frame.minY, visible.minY), visible.maxY - height), width: width, height: height)
    }
}

final class DocumentWindowPlacementStore {
    static let shared = DocumentWindowPlacementStore()
    private let lock = NSLock()
    private var items: [String: (id: UUID, placement: SearchWindowPlacement, sequence: UInt64)] = [:]
    private var standardizedToCanonical: [String: String] = [:]
    private var order: [String] = []
    private var nextSequence: UInt64 = 0
    /// Per-canonical-document arrival high-water marks retained across consumption/discard so a
    /// late-resolving URL alias can never undo a newer placement request (H22-06).
    private var highWaterByPath: [String: UInt64] = [:]
    private var highWaterOrder: [String] = []
    /// Test hook invoked whenever synchronous filesystem `resolvingSymlinksInPath()` runs (H12-23).
    var onBlockingSymlinkResolveForTesting: ((Bool) -> Void)?

    var currentSequence: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return nextSequence
    }

    private func resolveKey(_ url: URL, canonicalPath: String?, allowBlockingResolve: Bool = true) -> String? {
        if let canonicalPath { return canonicalPath }
        let std = url.standardizedFileURL.path
        lock.lock()
        let mapped = standardizedToCanonical[std] ?? (items[std] != nil ? std : nil)
        lock.unlock()
        if let mapped { return mapped }
        guard allowBlockingResolve else { return nil }
        onBlockingSymlinkResolveForTesting?(Thread.isMainThread)
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    var hasPendingPlacements: Bool {
        lock.lock(); defer { lock.unlock() }
        return !items.isEmpty
    }
    @discardableResult func set(
        _ placement: SearchWindowPlacement,
        for url: URL,
        canonicalPath: String? = nil
    ) -> UUID {
        setIfNewer(placement, for: url, canonicalPath: canonicalPath, arrivalSequence: nil) ?? UUID()
    }
    /// Maintains a strict 1-to-1 invariant between `highWaterByPath` and `highWaterOrder`,
    /// retaining all currently pending placements while capping non-pending recent history at 256
    /// entries so consumed, discarded, or capacity-evicted paths never leak outside eviction order (Q33-17).
    private func pruneHighWaterHistoryLocked() {
        var nonPendingCount = 0
        for path in highWaterOrder where items[path] == nil {
            nonPendingCount += 1
        }
        guard nonPendingCount > 256 else { return }
        var toEvict = nonPendingCount - 256
        var idx = 0
        while toEvict > 0 && idx < highWaterOrder.count {
            let candidate = highWaterOrder[idx]
            if items[candidate] == nil {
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

    @discardableResult func setIfNewer(
        _ placement: SearchWindowPlacement,
        for url: URL,
        canonicalPath: String? = nil,
        arrivalSequence: UInt64?
    ) -> UUID? {
        // Resolve symlinks outside the lock so slow volumes never stall lock holders (H9-14).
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
        // Share the global arrival sequence clock with URL receipt and manual window interaction
        // cutoffs so a placement whose URL arrived BEFORE a manual move never passes the cutoff
        // just because async canonical path resolution finished afterward (H25-23).
        let effectiveSequence = arrivalSequence ?? DocumentPositionStore.nextArrivalSequence()
        nextSequence = max(nextSequence, effectiveSequence)
        items[path] = (id: id, placement: placement, sequence: effectiveSequence)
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
            items.removeValue(forKey: evicted)
            standardizedToCanonical = standardizedToCanonical.filter { $0.value != evicted }
        }
        pruneHighWaterHistoryLocked()
        return id
    }

    /// Records a placement-less arrival against the per-canonical-path high-water mark,
    /// returning `false` if superseded by a newer arrival and clearing any older pending
    /// placement when accepted (H26-10).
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
        nextSequence = max(nextSequence, arrivalSequence)
        items.removeValue(forKey: canonicalPath)
        order.removeAll { $0 == canonicalPath }
        // Q29-14: Retire ALL alias mappings targeting the invalidated canonical path (and any stale
        // alias for the arriving spelling) so a retargeted symlink can never consume a later placement for A.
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
    func peekID(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> UUID? {
        guard hasPendingPlacements else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return items[path]?.id
    }
    func peekEntry(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> (id: UUID, sequence: UInt64)? {
        guard hasPendingPlacements else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = items[path] else { return nil }
        return (id: entry.id, sequence: entry.sequence)
    }
    func consume(for url: URL, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) -> SearchWindowPlacement? {
        guard hasPendingPlacements else { return nil }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return nil }
        lock.lock(); defer { lock.unlock() }
        order.removeAll { $0 == path }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
        let removed = items.removeValue(forKey: path)?.placement
        pruneHighWaterHistoryLocked()
        return removed
    }
    func discard(for url: URL, id: UUID, canonicalPath: String? = nil, allowBlockingResolve: Bool = true) {
        guard hasPendingPlacements else { return }
        guard let path = resolveKey(url, canonicalPath: canonicalPath, allowBlockingResolve: allowBlockingResolve) else { return }
        lock.lock(); defer { lock.unlock() }
        guard items[path]?.id == id else { return }
        items.removeValue(forKey: path)
        order.removeAll { $0 == path }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != path }
        pruneHighWaterHistoryLocked()
    }

    /// Discards a pending placement strictly by its stable request ID without performing any
    /// filesystem symlink resolution on the calling thread (H30-10).
    func discard(id: UUID) {
        guard hasPendingPlacements else { return }
        lock.lock(); defer { lock.unlock() }
        guard let matchedPath = items.first(where: { $0.value.id == id })?.key else { return }
        items.removeValue(forKey: matchedPath)
        order.removeAll { $0 == matchedPath }
        standardizedToCanonical = standardizedToCanonical.filter { $0.value != matchedPath }
        pruneHighWaterHistoryLocked()
    }
}
