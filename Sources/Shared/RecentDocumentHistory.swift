import Foundation
import Combine

/// Host-only history, independent of LaunchServices' code-signing requirement.
/// An explicitly empty array is a tombstone: never migrate old system entries again.
final class RecentDocumentHistory: ObservableObject {
    static let shared = RecentDocumentHistory(defaults: .standard, limit: 20, deferDefaultsIO: true)
    private let defaults: UserDefaults
    private let limit: Int
    private let key = "FluxRecentDocumentPaths.v1"
    private let deferDefaultsIO: Bool
    private let ioQueue = DispatchQueue(label: "com.xykong.Markdown.RecentDocumentHistory.IO", qos: .utility)
    private let persistenceLock = NSLock()
    private var cachedPaths: [String]?
    private var hasHydratedFromDefaults: Bool = false
    private var hasLocalWriteBeforeHydration: Bool = false
    private var pendingMigrationURLs: [URL]?
    private var pendingWriteSequence: UInt64 = 0
    private var completedWriteSequence: UInt64 = 0
    private var flushWaiters: [(targetSeq: UInt64, completion: (Bool) -> Void)] = []
    private var clearGeneration: UInt64 = 0
    private var pathRecordSequence: UInt64 = 0
    private var lastRecordedSequenceByPath: [String: UInt64] = [:]
    /// Ordered entries displaced past `limit` while one or more mounted move probes are still in flight (Q18-12).
    private var pendingMoveProbeCount: Int = 0
    private var activeMoveProbePaths: [String: Int] = [:]
    private var overflowPaths: [String] = []
    /// Pre-probe baseline preserved while move probes are in flight so a long rename burst on one
    /// file never evicts unrelated recent documents before probes settle (R42 F-15).
    private var preProbeBaselinePaths: [String] = []
    /// Exposed for regression testing bounded sequence-map retention (Q29-30).
    internal var recordedSequenceKeyCountForTesting: Int { lastRecordedSequenceByPath.count }
    /// Exposed for regression testing whether this instance defers UserDefaults I/O off-main (R58 Q-04).
    internal var usesDeferredDefaultsIOForTesting: Bool { deferDefaultsIO }
    /// Optional test seams for off-main hydration & persistence verification (R58 Q-04).
    internal var defaultsReaderForTesting: (() -> [String]?)?
    internal var defaultsWriterForTesting: (([String]) -> Void)?

    init(defaults: UserDefaults = .standard, limit: Int = 20, deferDefaultsIO: Bool = false) {
        self.defaults = defaults
        self.limit = max(1, limit)
        self.deferDefaultsIO = deferDefaultsIO
        if deferDefaultsIO {
            self.cachedPaths = []
            hydrateFromDefaultsAsync()
        }
    }

    /// True while one or more serialized off-main `UserDefaults` writes are still pending (R58 Q-04).
    var hasPendingPersistence: Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        return pendingWriteSequence > completedWriteSequence
    }

    /// Waits boundedly for all currently queued recent-document history writes to finish off-main (R58 Q-04).
    func waitForPendingPersistenceAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        persistenceLock.lock()
        let targetSeq = pendingWriteSequence
        if completedWriteSequence >= targetSeq {
            persistenceLock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        func finish(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer
            timer = nil
            settleLock.unlock()
            t?.cancel()
            DispatchQueue.main.async { completion(ok) }
        }
        flushWaiters.append((targetSeq: targetSeq, completion: finish))
        persistenceLock.unlock()

        let work = DispatchWorkItem { finish(false) }
        settleLock.lock()
        if !settled {
            timer = work
            settleLock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: work)
        } else {
            settleLock.unlock()
        }
    }

    private func hydrateFromDefaultsAsync() {
        let targetDefaults = defaults
        let storageKey = key
        let reader = defaultsReaderForTesting
        ioQueue.async { [weak self] in
            let stored = reader?() ?? targetDefaults.stringArray(forKey: storageKey)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasHydratedFromDefaults = true
                let pendingMigration = self.pendingMigrationURLs
                self.pendingMigrationURLs = nil
                if self.hasLocalWriteBeforeHydration {
                    // User already recorded/cleared on this launch: preserve local entries ahead of
                    // any hydrated older entries unless history was explicitly cleared.
                    if self.clearGeneration == 0, let stored, !stored.isEmpty {
                        let current = self.cachedPaths ?? []
                        var seen = Set(current)
                        let merged = current + stored.filter { seen.insert($0).inserted }
                        self.savePaths(merged)
                    }
                    return
                }
                if let stored {
                    self.cachedPaths = Array(stored.prefix(self.limit))
                    self.objectWillChange.send()
                } else if let pendingMigration {
                    self.save(pendingMigration)
                }
            }
        }
    }

    private func persistPaths(_ persisted: [String]) {
        cachedPaths = persisted
        if deferDefaultsIO {
            hasLocalWriteBeforeHydration = true
            persistenceLock.lock()
            pendingWriteSequence &+= 1
            let seq = pendingWriteSequence
            persistenceLock.unlock()
            let targetDefaults = defaults
            let storageKey = key
            let writer = defaultsWriterForTesting
            ioQueue.async { [weak self] in
                if let writer {
                    writer(persisted)
                } else {
                    targetDefaults.set(persisted, forKey: storageKey)
                }
                guard let self else { return }
                var toNotify: [(Bool) -> Void] = []
                self.persistenceLock.lock()
                if seq > self.completedWriteSequence {
                    self.completedWriteSequence = seq
                }
                var remaining: [(targetSeq: UInt64, completion: (Bool) -> Void)] = []
                for waiter in self.flushWaiters {
                    if self.completedWriteSequence >= waiter.targetSeq {
                        toNotify.append(waiter.completion)
                    } else {
                        remaining.append(waiter)
                    }
                }
                self.flushWaiters = remaining
                self.persistenceLock.unlock()
                for cb in toNotify { cb(true) }
            }
        } else {
            if let writer = defaultsWriterForTesting {
                writer(persisted)
            } else {
                defaults.set(persisted, forKey: key)
            }
        }
    }

    private func currentPathsSnapshot() -> [String] {
        if deferDefaultsIO {
            return cachedPaths ?? []
        }
        if let cached = cachedPaths {
            return cached
        }
        let loaded = defaultsReaderForTesting?() ?? defaults.stringArray(forKey: key) ?? []
        cachedPaths = loaded
        return loaded
    }

    var urls: [URL] {
        currentPathsSnapshot().map { URL(fileURLWithPath: $0) }
    }

    func migrate(_ systemURLs: [URL]) {
        if deferDefaultsIO {
            if !hasHydratedFromDefaults {
                if !hasLocalWriteBeforeHydration && pendingMigrationURLs == nil {
                    pendingMigrationURLs = systemURLs
                }
                return
            }
            guard !hasLocalWriteBeforeHydration, (cachedPaths ?? []).isEmpty else { return }
            save(systemURLs)
            return
        }
        guard defaults.object(forKey: key) == nil else { return }
        save(systemURLs)
    }

    func record(_ url: URL, replacing previousURL: URL? = nil) {
        guard url.isFileURL else { return }
        let newPath = url.standardizedFileURL.path
        let existing: [URL]
        if let previousURL, previousURL.isFileURL {
            let previousPath = previousURL.standardizedFileURL.path
            existing = urls.filter { $0.standardizedFileURL.path != previousPath }
            if previousPath != newPath {
                overflowPaths.removeAll { $0 == previousPath }
                preProbeBaselinePaths.removeAll { $0 == previousPath }
                lastRecordedSequenceByPath.removeValue(forKey: previousPath)
            }
        } else {
            existing = urls
        }
        pathRecordSequence &+= 1
        lastRecordedSequenceByPath[newPath] = pathRecordSequence
        save([url] + existing)
    }

    /// Removes `path` in place without re-inserting or reordering other entries, backfilling any
    /// slot freed below `limit` from ordered overflow entries captured while move probes were in flight (Q16-05, H16-12, Q17-13, Q18-12).
    private func removePathInPlace(_ path: String) {
        let current = urls
        var combinedPaths = current.map { $0.standardizedFileURL.path }
        var seen = Set(combinedPaths)
        for extra in overflowPaths where seen.insert(extra).inserted {
            combinedPaths.append(extra)
        }
        for base in preProbeBaselinePaths where seen.insert(base).inserted {
            combinedPaths.append(base)
        }
        preProbeBaselinePaths.removeAll { $0 == path }
        let filteredPaths = combinedPaths.filter { $0 != path }
        guard filteredPaths.count != combinedPaths.count else { return }
        lastRecordedSequenceByPath.removeValue(forKey: path)
        savePaths(filteredPaths)
    }

    /// Test-injectable off-main classifier distinguishing a confirmed same-document rename/move
    /// (`true`, so `previousURL` is replaced) from a Save As copy (`false`, keeping both entries) (H15-20).
    static var mountedMoveClassifierForTesting: ((URL, URL) -> Bool)?

    private static let moveProbeQueue = DispatchQueue(label: "com.xykong.Markdown.RecentMoveProbe", qos: .utility)

    /// Records a mounted document URL transition without performing synchronous disk I/O on the
    /// view callback. Immediately records `newURL` once, then off-main checks whether `previousURL`
    /// moved/renamed to `newURL` (old path absent OR identical physical `(dev, ino)`). A late
    /// positive classification only removes `previousURL` in place if history has not been cleared
    /// and `previousURL` has not been independently re-recorded since (H15-20, Q16-05, H16-12, Q17-13, Q18-12).
    func recordMountedDocumentURLChange(
        from previousURL: URL?,
        to newURL: URL?,
        completion: (() -> Void)? = nil
    ) {
        guard let newURL, newURL.isFileURL else {
            completion?()
            return
        }
        let newPath = newURL.standardizedFileURL.path
        let previousPath = previousURL?.isFileURL == true ? previousURL!.standardizedFileURL.path : nil
        let expectedPreviousSeq = previousPath.flatMap { lastRecordedSequenceByPath[$0] }
        let willProbeMove = previousURL != nil && previousPath != nil && previousPath != newPath
        if willProbeMove, let previousPath {
            if pendingMoveProbeCount == 0 {
                preProbeBaselinePaths = urls.map { $0.standardizedFileURL.path }
            }
            pendingMoveProbeCount += 1
            activeMoveProbePaths[previousPath, default: 0] += 1
        }
        record(newURL)
        let expectedClearGen = clearGeneration
        guard let previousURL, let previousPath,
              previousPath != newPath else {
            completion?()
            return
        }
        let classifier = Self.mountedMoveClassifierForTesting ?? Self.isConfirmedFileMoveOffMain
        Self.moveProbeQueue.async { [weak self] in
            let moved = classifier(previousURL, newURL)
            DispatchQueue.main.async {
                if let self {
                    if moved,
                       self.clearGeneration == expectedClearGen,
                       self.lastRecordedSequenceByPath[previousPath] == expectedPreviousSeq {
                        self.removePathInPlace(previousPath)
                    }
                    if let remaining = self.activeMoveProbePaths[previousPath] {
                        if remaining <= 1 {
                            self.activeMoveProbePaths.removeValue(forKey: previousPath)
                        } else {
                            self.activeMoveProbePaths[previousPath] = remaining - 1
                        }
                    }
                    self.pendingMoveProbeCount = max(0, self.pendingMoveProbeCount - 1)
                    if self.pendingMoveProbeCount == 0 {
                        self.overflowPaths.removeAll()
                        self.preProbeBaselinePaths.removeAll()
                    }
                    self.pruneRecordedSequences(retaining: self.currentPathsSnapshot())
                }
                completion?()
            }
        }
    }

    private static func isConfirmedFileMoveOffMain(from oldURL: URL, to newURL: URL) -> Bool {
        var oldStat = stat()
        let oldExists = oldURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &oldStat) == 0
        }
        if !oldExists {
            return errno == ENOENT || errno == ENOTDIR
        }
        var newStat = stat()
        let newExists = newURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &newStat) == 0
        }
        if newExists && oldStat.st_dev == newStat.st_dev && oldStat.st_ino == newStat.st_ino {
            // Case-only rename on a case-insensitive APFS volume (same inode!).
            return true
        }
        // Both distinct files exist on disk (e.g. Save As copy): keep both entries.
        return false
    }

    func clear() {
        clearGeneration &+= 1
        pendingMigrationURLs = nil
        lastRecordedSequenceByPath.removeAll()
        overflowPaths.removeAll()
        preProbeBaselinePaths.removeAll()
        objectWillChange.send()
        persistPaths([])
    }

    private func save(_ urls: [URL]) {
        var combined = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
        if pendingMoveProbeCount > 0 {
            if !overflowPaths.isEmpty {
                combined.append(contentsOf: overflowPaths)
            }
            if !preProbeBaselinePaths.isEmpty {
                combined.append(contentsOf: preProbeBaselinePaths)
            }
        }
        savePaths(combined)
    }

    private func pruneRecordedSequences(retaining visiblePaths: [String]) {
        var retain = Set(visiblePaths)
        retain.formUnion(overflowPaths)
        retain.formUnion(preProbeBaselinePaths)
        retain.formUnion(activeMoveProbePaths.keys)
        lastRecordedSequenceByPath = lastRecordedSequenceByPath.filter { retain.contains($0.key) }
    }

    private func savePaths(_ rawPaths: [String]) {
        var seen = Set<String>()
        let unique = rawPaths.filter { seen.insert($0).inserted }
        if pendingMoveProbeCount > 0 {
            // R42 F-15: Preserve displaced baseline entries in overflow alongside recent overflow
            // without letting a burst of chained renames of a single file evict unrelated entries.
            let tail = Array(unique.dropFirst(limit))
            let regularCap = max(limit, 20)
            let baselineSet = Set(preProbeBaselinePaths)
            var kept: [String] = []
            var nonBaselineCount = 0
            for p in tail {
                if baselineSet.contains(p) {
                    kept.append(p)
                } else if nonBaselineCount < regularCap {
                    kept.append(p)
                    nonBaselineCount += 1
                }
            }
            overflowPaths = kept
        } else {
            overflowPaths.removeAll()
        }
        let persisted = Array(unique.prefix(limit))
        pruneRecordedSequences(retaining: persisted)
        objectWillChange.send()
        persistPaths(persisted)
    }
}
