import Foundation
import Combine

/// Host-only history, independent of LaunchServices' code-signing requirement.
/// An explicitly empty array is a tombstone: never migrate old system entries again.
final class RecentDocumentHistory: ObservableObject {
    static let shared = RecentDocumentHistory()
    private let defaults: UserDefaults
    private let limit: Int
    private let key = "FluxRecentDocumentPaths.v1"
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

    init(defaults: UserDefaults = .standard, limit: Int = 20) {
        self.defaults = defaults
        self.limit = max(1, limit)
    }

    var urls: [URL] {
        (defaults.stringArray(forKey: key) ?? []).map { URL(fileURLWithPath: $0) }
    }

    func migrate(_ systemURLs: [URL]) {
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
                    self.pruneRecordedSequences(retaining: self.defaults.stringArray(forKey: self.key) ?? [])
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
        lastRecordedSequenceByPath.removeAll()
        overflowPaths.removeAll()
        preProbeBaselinePaths.removeAll()
        objectWillChange.send()
        defaults.set([String](), forKey: key)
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
        defaults.set(persisted, forKey: key)
    }
}
