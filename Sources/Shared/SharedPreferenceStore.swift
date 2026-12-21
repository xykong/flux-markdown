import Foundation
import Darwin
import os.log

/// A file-based preference store for sharing settings between the main app
/// and the sandboxed QuickLook extension without requiring App Group entitlements.
///
/// On macOS 26 (Tahoe), ad-hoc signed apps can no longer use App Group containers
/// because `containermanagerd` requires a valid Team ID prefix. This store replaces
/// `UserDefaults(suiteName:)` with a plist file at a known location.
///
/// - The main app (unsandboxed) writes to:
///   `~/Library/Application Support/FluxMarkdown/shared-preferences.plist`
/// - The QuickLook extension (sandboxed) reads from that file via a read-only
///   temporary exception for the app's Application Support directory.
///
/// Both processes resolve the path via `getpwuid(getuid())` to ensure the real
/// home directory is used, bypassing sandbox container redirection.
///
/// **Thread safety:** All access is serialized through a serial DispatchQueue.
/// This matches the thread-safety guarantee of the `UserDefaults` API it replaces.
///
/// **Reload strategy:** The extension re-reads the plist from disk on every read
/// call. The file is small (~1 KB) and the extension's lifetime is short (one preview),
/// so the I/O cost is negligible and avoids stale-cache issues from same-second writes.
/// The main app skips redundant reloads using file modification date checks.
///
/// See: https://github.com/xykong/flux-markdown/issues/13
public class SharedPreferenceStore {

    private static let relativePath = "Library/Application Support/FluxMarkdown/shared-preferences.plist"

    /// Legacy App Group identifier — used for one-time migration of preferences
    /// from pre-Tahoe versions that used App Group UserDefaults.
    static let legacyAppGroupIdentifier = "group.com.xykong.Markdown"
    private static let migrationDoneKey = "_didMigrateFromAppGroup"

    private struct FileFingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "SharedPreferenceStore")
    private var cache: [String: Any]
    private var dirtyValues: [String: Any] = [:]
    private var dirtyRemovals: Set<String> = []
    private let fileURL: URL
    private var canWrite: Bool
    private var lastFingerprint: FileFingerprint?
    private let queue = DispatchQueue(label: "com.xykong.Markdown.SharedPreferenceStore")

    /// Retained for source compatibility; both host and extension now use fast
    /// stat-fingerprint (inode + nanosecond mtime/ctime + size) invalidation.
    private let alwaysReload: Bool

    /// Test hooks to deterministically exercise simultaneous two-writer merge ordering and reader races.
    var beforeDiskReadInSynchronize: (() -> Void)?
    var afterDiskReadBeforeWriteInSynchronize: (() -> Void)?
    var afterDiskReadBeforeFingerprintCapture: (() -> Void)?

    private static let processLockTableLock = NSLock()
    private static var processLocksByPath: [String: NSLock] = [:]

    private static func processLock(for lockPath: String) -> NSLock {
        processLockTableLock.lock()
        defer { processLockTableLock.unlock() }
        if let existing = processLocksByPath[lockPath] { return existing }
        let lock = NSLock()
        processLocksByPath[lockPath] = lock
        return lock
    }

    private func withFileWriteLock<T>(_ body: () -> T) -> T? {
        let dir = fileURL.deletingLastPathComponent()
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let lockKey = lockURL.standardizedFileURL.path
        let localLock = Self.processLock(for: lockKey)
        localLock.lock()
        defer { localLock.unlock() }

        let fd = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            os_log("Failed to open preference lock file (errno=%d)", log: logger, type: .error, errno)
            return nil
        }
        var locked = false
        defer {
            if locked { _ = flock(fd, LOCK_UN) }
            Darwin.close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            os_log("Failed to acquire preference lock file (errno=%d)", log: logger, type: .error, errno)
            return nil
        }
        locked = true
        return body()
    }

    private func ensureWritableLocked() -> Bool {
        if canWrite { return true }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.isWritableFile(atPath: dir.path) {
            canWrite = true
            return true
        }
        return false
    }

    private static func loadValidatedSnapshot(
        from fileURL: URL,
        afterReadHook: (() -> Void)? = nil
    ) -> (dict: [String: Any]?, fingerprint: FileFingerprint?, fileExists: Bool) {
        for attempt in 0..<2 {
            let before = fileFingerprint(of: fileURL)
            let dict = NSDictionary(contentsOf: fileURL) as? [String: Any]
            if attempt == 0 { afterReadHook?() }
            let after = fileFingerprint(of: fileURL)
            if before == after {
                let exists = (after != nil) || FileManager.default.fileExists(atPath: fileURL.path)
                return (dict, after, exists)
            }
            if attempt == 1 {
                let exists = (after != nil) || FileManager.default.fileExists(atPath: fileURL.path)
                return (dict, nil, exists)
            }
        }
        return (nil, nil, FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// Creates a store backed by the default shared plist location.
    /// - Parameter alwaysReload: When true, re-reads from disk on every read.
    ///   Use `true` for the QuickLook extension (short-lived, needs latest settings).
    ///   Use `false` for the main app (long-lived, writes settings itself).
    public convenience init(alwaysReload: Bool = false) {
        let url = Self.defaultFileURL()
        self.init(fileURL: url, alwaysReload: alwaysReload)
    }

    /// Creates a store backed by a specific file URL (for testing).
    public init(fileURL: URL, alwaysReload: Bool = false) {
        self.fileURL = fileURL
        self.alwaysReload = alwaysReload

        // Ensure the parent directory exists (succeeds for unsandboxed main app;
        // may fail for sandboxed extension — that's expected).
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Use an explicit writability check rather than inferring from directory creation,
        // since createDirectory can succeed for an existing directory even without write access.
        self.canWrite = FileManager.default.isWritableFile(atPath: dir.path)

        // Load existing preferences from file with before/after fingerprint validation so
        // an intervening atomic replacement never pairs old values with a new fingerprint.
        let initial = Self.loadValidatedSnapshot(from: fileURL)
        if let dict = initial.dict {
            self.cache = dict
            self.lastFingerprint = initial.fingerprint
        } else {
            self.cache = [:]
            self.lastFingerprint = nil
        }
    }

    // MARK: - One-time migration from App Group UserDefaults

    /// Migrates preferences from the legacy App Group UserDefaults to this file-based store.
    /// Safe to call multiple times — runs only once per installation.
    /// Should be called from the main app's init path (not the extension).
    public func migrateFromAppGroupIfNeeded(legacyDefaults: UserDefaults? = nil, onMigration: ((String, Any) -> Void)? = nil) {
        queue.sync {
            guard canWrite else { return }
            reloadIfNeeded()
            guard cache[Self.migrationDoneKey] == nil else { return }

            guard let legacyDefaults = legacyDefaults ?? UserDefaults(suiteName: Self.legacyAppGroupIdentifier) else {
                cache[Self.migrationDoneKey] = true
                dirtyValues[Self.migrationDoneKey] = true
                dirtyRemovals.remove(Self.migrationDoneKey)
                _synchronizeUnsafe()
                return
            }

            let keysToMigrate = [
                "preferredAppearanceMode",
                "baseFontSize",
                "codeHighlightTheme",
                "enableMermaid",
                "enableKatex",
                "enableEmoji",
                "enableTypst",
                "uiLanguage",
                "collapseBlockquotesByDefault"
            ]

            var migrated = 0
            for key in keysToMigrate {
                if cache[key] == nil, let value = legacyDefaults.object(forKey: key) {
                    cache[key] = value
                    dirtyValues[key] = value
                    dirtyRemovals.remove(key)
                    onMigration?(key, value)
                    migrated += 1
                }
            }

            cache[Self.migrationDoneKey] = true
            dirtyValues[Self.migrationDoneKey] = true
            dirtyRemovals.remove(Self.migrationDoneKey)
            if _synchronizeUnsafe() && migrated > 0 {
                os_log("Migrated %{public}d preference(s) from App Group UserDefaults", log: logger, type: .info, migrated)
            }
        }
    }

    // MARK: - Reading

    public func string(forKey key: String) -> String? {
        queue.sync {
            reloadIfNeeded()
            return cache[key] as? String
        }
    }

    public func double(forKey key: String) -> Double {
        queue.sync {
            reloadIfNeeded()
            return cache[key] as? Double ?? 0
        }
    }

    public func bool(forKey key: String) -> Bool {
        queue.sync {
            reloadIfNeeded()
            return cache[key] as? Bool ?? false
        }
    }

    public func object(forKey key: String) -> Any? {
        queue.sync {
            reloadIfNeeded()
            return cache[key]
        }
    }

    public func dictionary(forKey key: String) -> [String: Any]? {
        queue.sync {
            reloadIfNeeded()
            return cache[key] as? [String: Any]
        }
    }

    public func array(forKey key: String) -> [Any]? {
        queue.sync {
            reloadIfNeeded()
            return cache[key] as? [Any]
        }
    }

    // MARK: - Writing (updates in-memory cache and tracks dirty keys; persists to disk only if writable)

    private func setDirtyLocked(_ value: Any, forKey key: String) {
        cache[key] = value
        dirtyValues[key] = value
        dirtyRemovals.remove(key)
    }

    private func removeDirtyLocked(forKey key: String) {
        _ = cache.removeValue(forKey: key)
        dirtyValues.removeValue(forKey: key)
        dirtyRemovals.insert(key)
    }

    public func set(_ value: String, forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    public func set(_ value: Bool, forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    public func set(_ value: Double, forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    public func set(_ value: [String: Any], forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    public func set(_ value: [Any], forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    public func setNil(forKey key: String) {
        queue.sync { removeDirtyLocked(forKey: key) }
    }

    public func removeObject(forKey key: String) {
        queue.sync { removeDirtyLocked(forKey: key) }
    }

    /// Flush in-memory cache to disk. No-op for the sandboxed extension.
    @discardableResult
    public func synchronize() -> Bool {
        queue.sync { _synchronizeUnsafe() }
    }

    // MARK: - Private

    /// Resolves the real user home directory via the password database,
    /// bypassing sandbox container redirection. This ensures the main app
    /// and sandboxed QuickLook extension both resolve to the same absolute path.
    private static func realHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let home = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home))
        }
        // getpwuid failed — this is unexpected on macOS. Log a warning because
        // the fallback will return the container path for sandboxed processes,
        // silently breaking cross-process preference sharing.
        os_log("WARNING: getpwuid(getuid()) failed — falling back to homeDirectoryForCurrentUser.", log: OSLog(subsystem: "com.markdownquicklook.app", category: "SharedPreferenceStore"), type: .error)
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func applicationSupportDirectory() -> URL {
        realHomeDirectory().appendingPathComponent("Library/Application Support/FluxMarkdown", isDirectory: true)
    }

    private static func defaultFileURL() -> URL {
        return realHomeDirectory().appendingPathComponent(relativePath)
    }

    /// Must be called within `queue.sync`. Coordinates the entire read, merge, atomic replacement,
    /// and fingerprint update across instances and processes using a stable advisory lock file.
    @discardableResult
    private func _synchronizeUnsafe() -> Bool {
        guard ensureWritableLocked() else { return false }
        if dirtyValues.isEmpty && dirtyRemovals.isEmpty {
            return true
        }

        return withFileWriteLock {
            beforeDiskReadInSynchronize?()
            // Re-read the latest on-disk plist under the cross-process lock before writing so
            // simultaneous writers never lose unrelated preference changes.
            var merged: [String: Any]
            if let diskDict = NSDictionary(contentsOf: fileURL) as? [String: Any] {
                merged = diskDict
            } else if !FileManager.default.fileExists(atPath: fileURL.path) {
                merged = [:]
            } else {
                merged = cache
            }
            afterDiskReadBeforeWriteInSynchronize?()
            for key in dirtyRemovals {
                merged.removeValue(forKey: key)
            }
            for (key, value) in dirtyValues {
                merged[key] = value
            }

            // Validate that all values are plist-serializable before writing
            guard PropertyListSerialization.propertyList(
                merged, isValidFor: .xml
            ) else {
                os_log("Cache contains non-plist-serializable values — write skipped. Keys: %{public}@",
                       log: logger, type: .error, Array(merged.keys).joined(separator: ", "))
                return false
            }

            let success = (merged as NSDictionary).write(to: fileURL, atomically: true)
            if success {
                cache = merged
                dirtyValues.removeAll()
                dirtyRemovals.removeAll()
                lastFingerprint = Self.fileFingerprint(of: fileURL)
            } else {
                os_log("Failed to write preferences to %{private}@", log: logger, type: .error, fileURL.path)
            }
            return success
        } ?? false
    }

    /// Must be called within `queue.sync`.
    /// Uses nanosecond stat fingerprint (device, inode, size, mtime, ctime) with before/after
    /// validation so both host and extension catch atomic/same-second updates immediately and
    /// never associate an older dictionary with a newer replacement fingerprint.
    private func reloadIfNeeded() {
        let current = Self.fileFingerprint(of: fileURL)
        guard current != lastFingerprint || lastFingerprint == nil else { return }
        if current == nil && lastFingerprint == nil && !FileManager.default.fileExists(atPath: fileURL.path) {
            return
        }
        reloadFromDisk()
    }

    /// Must be called within `queue.sync`. Replays any pending local dirty keys on top of
    /// newly loaded disk contents so external writes never clobber unsaved local edits.
    private func reloadFromDisk() {
        let snapshot = Self.loadValidatedSnapshot(from: fileURL, afterReadHook: afterDiskReadBeforeFingerprintCapture)
        var loaded: [String: Any]
        if let dict = snapshot.dict {
            loaded = dict
            lastFingerprint = snapshot.fingerprint
        } else if snapshot.fileExists {
            os_log("WARNING: plist at %{private}@ exists but failed to parse — keeping cached values",
                   log: logger, type: .error, fileURL.path)
            loaded = cache
            lastFingerprint = nil
        } else {
            loaded = [:]
            lastFingerprint = nil
        }
        for key in dirtyRemovals {
            loaded.removeValue(forKey: key)
        }
        for (key, value) in dirtyValues {
            loaded[key] = value
        }
        cache = loaded
    }

    private static func fileFingerprint(of url: URL) -> FileFingerprint? {
        var st = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return stat(path, &st) == 0
        }
        guard ok else { return nil }
        return FileFingerprint(
            device: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec
        )
    }
}
