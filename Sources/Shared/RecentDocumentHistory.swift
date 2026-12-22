import Foundation
import Combine

/// Host-only history, independent of LaunchServices' code-signing requirement.
/// An explicitly empty array is a tombstone: never migrate old system entries again.
final class RecentDocumentHistory: ObservableObject {
    static let shared = RecentDocumentHistory()
    private let defaults: UserDefaults
    private let limit: Int
    private let key = "FluxRecentDocumentPaths.v1"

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
        let existing: [URL]
        if let previousURL, previousURL.isFileURL {
            let previousPath = previousURL.standardizedFileURL.path
            existing = urls.filter { $0.standardizedFileURL.path != previousPath }
        } else {
            existing = urls
        }
        save([url] + existing)
    }

    /// Test-injectable off-main classifier distinguishing a confirmed same-document rename/move
    /// (`true`, so `previousURL` is replaced) from a Save As copy (`false`, keeping both entries) (H15-20).
    static var mountedMoveClassifierForTesting: ((URL, URL) -> Bool)?

    private static let moveProbeQueue = DispatchQueue(label: "com.xykong.Markdown.RecentMoveProbe", qos: .utility)

    /// Records a mounted document URL transition without performing synchronous disk I/O on the
    /// view callback. Immediately records `newURL`, then off-main checks whether `previousURL`
    /// moved/renamed to `newURL` (old path absent OR identical physical `(dev, ino)`), replacing
    /// `previousURL` on a confirmed move while retaining both entries for a Save As copy (H15-20).
    func recordMountedDocumentURLChange(
        from previousURL: URL?,
        to newURL: URL?,
        completion: (() -> Void)? = nil
    ) {
        guard let newURL, newURL.isFileURL else {
            completion?()
            return
        }
        record(newURL)
        guard let previousURL, previousURL.isFileURL,
              previousURL.standardizedFileURL.path != newURL.standardizedFileURL.path else {
            completion?()
            return
        }
        let classifier = Self.mountedMoveClassifierForTesting ?? Self.isConfirmedFileMoveOffMain
        Self.moveProbeQueue.async { [weak self] in
            let moved = classifier(previousURL, newURL)
            DispatchQueue.main.async {
                if moved, let self {
                    self.record(newURL, replacing: previousURL)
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

    func clear() { objectWillChange.send(); defaults.set([String](), forKey: key) }

    private func save(_ urls: [URL]) {
        var seen = Set<String>()
        let paths = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
            .filter { seen.insert($0).inserted }
        objectWillChange.send()
        defaults.set(Array(paths.prefix(limit)), forKey: key)
    }
}
