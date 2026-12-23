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
                lastRecordedSequenceByPath.removeValue(forKey: previousPath)
            }
        } else {
            existing = urls
        }
        pathRecordSequence &+= 1
        lastRecordedSequenceByPath[newPath] = pathRecordSequence
        save([url] + existing)
    }

    /// Removes `path` in place without re-inserting or reordering other entries, optionally
    /// backfilling a tail entry displaced during a pending move classification when still eligible (Q16-05, H16-12, Q17-13).
    private func removePathInPlace(_ path: String, backfillDisplacedTail displaced: URL? = nil) {
        let current = urls
        var filtered = current.filter { $0.standardizedFileURL.path != path }
        guard filtered.count != current.count else { return }
        lastRecordedSequenceByPath.removeValue(forKey: path)
        if let displaced, displaced.isFileURL, filtered.count < limit {
            let displacedPath = displaced.standardizedFileURL.path
            if displacedPath != path && !filtered.contains(where: { $0.standardizedFileURL.path == displacedPath }) {
                filtered.append(displaced)
            }
        }
        save(filtered)
    }

    /// Test-injectable off-main classifier distinguishing a confirmed same-document rename/move
    /// (`true`, so `previousURL` is replaced) from a Save As copy (`false`, keeping both entries) (H15-20).
    static var mountedMoveClassifierForTesting: ((URL, URL) -> Bool)?

    private static let moveProbeQueue = DispatchQueue(label: "com.xykong.Markdown.RecentMoveProbe", qos: .utility)

    /// Records a mounted document URL transition without performing synchronous disk I/O on the
    /// view callback. Immediately records `newURL` once, then off-main checks whether `previousURL`
    /// moved/renamed to `newURL` (old path absent OR identical physical `(dev, ino)`). A late
    /// positive classification only removes `previousURL` in place if history has not been cleared
    /// and `previousURL` has not been independently re-recorded since (H15-20, Q16-05, H16-12, Q17-13).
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
        let priorURLs = urls
        // Capture any tail entry that `record(newURL)` is about to displace at the capacity limit
        // while `previousPath` is still pending move classification, so confirming the move
        // backfills the freed slot instead of losing an unrelated recent document (Q17-13).
        let displacedTailURL: URL? = {
            guard let previousPath, previousPath != newPath,
                  priorURLs.count >= limit,
                  !priorURLs.contains(where: { $0.standardizedFileURL.path == newPath }),
                  let prevIdx = priorURLs.firstIndex(where: { $0.standardizedFileURL.path == previousPath }),
                  prevIdx < limit - 1 else {
                return nil
            }
            return priorURLs[limit - 1]
        }()
        let expectedPreviousSeq = previousPath.flatMap { lastRecordedSequenceByPath[$0] }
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
                if moved, let self,
                   self.clearGeneration == expectedClearGen,
                   self.lastRecordedSequenceByPath[previousPath] == expectedPreviousSeq {
                    self.removePathInPlace(previousPath, backfillDisplacedTail: displacedTailURL)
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
        objectWillChange.send()
        defaults.set([String](), forKey: key)
    }

    private func save(_ urls: [URL]) {
        var seen = Set<String>()
        let paths = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
            .filter { seen.insert($0).inserted }
        objectWillChange.send()
        defaults.set(Array(paths.prefix(limit)), forKey: key)
    }
}
