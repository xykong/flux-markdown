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

    private enum SnapshotState: Equatable {
        case uninitialized
        case valid(FileFingerprint)
        case absent
        case invalidOnDisk(FileFingerprint?)
        case oversizedOnDisk(FileFingerprint?)
    }

    /// Cap preference plist input so a huge or malformed plist cannot exhaust memory or CPU (Q22-15).
    static let maxPreferenceFileBytes = 2 * 1024 * 1024

    /// True when the on-disk preference file exceeded `maxPreferenceFileBytes` and writes/migration
    /// are deferred to avoid overwriting a potentially valid oversized user plist (R41 F-01).
    public var isOversizedOnDisk: Bool {
        queue.sync {
            if case .oversizedOnDisk = snapshotState { return true }
            return false
        }
    }

    /// R46 F-11, F-12 & R50 F-01: True only once the store holds an authoritative readable
    /// preference state (a valid parsed plist or a confirmed-absent file); false while initial
    /// deferred disk load is pending, ended in a transient/unstable read error, or encountered a
    /// damaged or oversized plist whose real user preferences cannot be inferred.
    public var hasAuthoritativeDiskSnapshot: Bool {
        queue.sync {
            switch snapshotState {
            case .valid, .absent:
                return true
            case .uninitialized, .invalidOnDisk, .oversizedOnDisk:
                return false
            }
        }
    }

    /// Distinguishes an explicitly stored Boolean, a confirmed missing key (loaded plist or
    /// confirmed-absent file), and an unreadable/uninitialized store state so cold Quick Look
    /// startup never mistakes a transient read error for an explicit opt-in (Q26-09).
    public enum VerifiedBoolPreference: Equatable {
        case explicit(Bool)
        case verifiedMissing
        case unavailable
    }

    private enum DiskReadOutcome {
        case loaded([String: Any])
        case absent
        case corruptPlist
        case oversized
    }

    private enum SnapshotLoadOutcome {
        case valid([String: Any], FileFingerprint?)
        case absent
        case invalidFormat(FileFingerprint?)
        case oversized(FileFingerprint?)
        case unstable
        case transientIOError(FileFingerprint?)
    }

    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "SharedPreferenceStore")
    private var cache: [String: Any]
    /// Monotonic revision incremented on every cache update so consumers can distinguish a late
    /// disk read that settled after a refresh timeout from an older snapshot (Q26-01).
    private var cacheRevision: UInt64 = 1
    /// Monotonic epoch incremented on EVERY local write, removal, synchronize commit, or migration
    /// commit so a slow async refresh that read older bytes before a save can NEVER roll back the
    /// completed save in memory (Q29-17).
    private var mutationEpoch: UInt64 = 0
    /// F-05: Monotonic epoch advanced on every authoritative disk load (synchronous or async,
    /// including trust-state transitions with equal values) so a delayed background refresh can
    /// never overwrite a newer synchronous `snapshot()` read.
    private var authoritativeDiskLoadEpoch: UInt64 = 0
    private var dirtyValues: [String: Any] = [:]
    private var dirtyRemovals: Set<String> = []
    private var dirtyKeyRevisions: [String: UInt64] = [:]
    private var nextDirtyRevision: UInt64 = 0
    private let fileURL: URL
    private var canWrite: Bool
    private var snapshotState: SnapshotState = .uninitialized
    /// Bounded retry backoff for repeated transient I/O read failures on the same fingerprint (Q23-14).
    private var consecutiveTransientReadFailures = 0
    private var transientRetryBackoffUntil: TimeInterval = 0
    private var lastTransientFailureFingerprint: FileFingerprint?
    var transientReadRetryBackoffForTesting: TimeInterval?
    private let queue = DispatchQueue(label: "com.xykong.Markdown.SharedPreferenceStore")
    /// Dedicated serial I/O queue so cross-process `flock` waits never block in-memory reads
    /// or the main thread during debounced saves / relaunch persistence (H7-12).
    private let ioQueue = DispatchQueue(label: "com.xykong.Markdown.SharedPreferenceStore.IO", qos: .utility)
    /// Dedicated concurrent queue for bounded off-main preference refreshes (Q22-15).
    private let refreshIOQueue = DispatchQueue(label: "com.xykong.Markdown.SharedPreferenceStore.Refresh", qos: .utility, attributes: .concurrent)
    private struct AsyncRefreshWaiter {
        let id: UUID
        let deliver: (Bool, [String: Any], UInt64, Bool) -> Void
    }
    private var asyncRefreshInFlight = false
    private var asyncRefreshPending = false
    /// Waiters attached to the currently executing I/O pass vs requests that arrived after the
    /// active pass started so overlapping refreshes never settle a newer caller with stale data (Q27-05).
    private var activeRefreshWaiters: [AsyncRefreshWaiter] = []
    private var nextRefreshWaiters: [AsyncRefreshWaiter] = []

    /// Retained for source compatibility; both host and extension now use fast
    /// stat-fingerprint (inode + nanosecond mtime/ctime + size) invalidation.
    private let alwaysReload: Bool

    /// Test hooks to deterministically exercise simultaneous two-writer merge ordering, I/O errors, and reader races.
    var beforeLockAcquireInSynchronize: (() -> Void)?
    var beforeDiskReadInSynchronize: (() -> Void)?
    var afterDiskReadBeforeWriteInSynchronize: (() -> Void)?
    var afterDiskReadBeforeFingerprintCapture: (() -> Void)?
    var afterFinalFingerprintBeforeCommitForTesting: (() -> Void)?
    var beforeDeliverAsyncRefreshWaitersForTesting: ((UInt64) -> Void)?
    var diskDataReaderForTesting: ((URL) throws -> Data)?
    var beforeMigrationLockForTesting: (() -> Void)?
    var migrationRetryDelayForTesting: TimeInterval = 1.0
    private var _diskReloadCountForTesting: Int = 0
    /// Counts disk reload attempts performed by this store instance for testing malformed-plist batching (Q13-18).
    var diskReloadCountForTesting: Int {
        queue.sync { _diskReloadCountForTesting }
    }
    func resetDiskReloadCountForTesting() {
        queue.sync { _diskReloadCountForTesting = 0 }
    }
    private static let maxAutomaticMigrationRetries = 5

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

    private func withFileWriteLock<T>(timeout: TimeInterval? = nil, _ body: () -> T) -> T? {
        let dir = fileURL.deletingLastPathComponent()
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let lockKey = lockURL.standardizedFileURL.path
        let localLock = Self.processLock(for: lockKey)
        if let timeout {
            let deadline = Date(timeIntervalSinceNow: max(0.01, timeout))
            guard localLock.lock(before: deadline) else {
                os_log("Timed out waiting for in-process preference lock", log: logger, type: .error)
                return nil
            }
        } else {
            localLock.lock()
        }
        defer { localLock.unlock() }

        var fd = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        // If a previously writable parent directory disappeared at runtime, invalidate the positive cache,
        // recreate the parent directory, and perform one bounded retry (S2-22, R41 F-06: publish `canWrite`
        // strictly on its owning `queue`).
        if fd < 0 && errno == ENOENT {
            queue.sync { canWrite = false }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.isWritableFile(atPath: dir.path) {
                queue.sync { canWrite = true }
                fd = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
            }
        }
        guard fd >= 0 else {
            let openErr = errno
            if openErr == ENOENT || openErr == EACCES || openErr == EPERM || openErr == EROFS {
                queue.sync { canWrite = false }
            }
            os_log("Failed to open preference lock file (errno=%d)", log: logger, type: .error, openErr)
            return nil
        }
        var locked = false
        defer {
            if locked { _ = flock(fd, LOCK_UN) }
            Darwin.close(fd)
        }
        if let timeout {
            let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, timeout)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let err = errno
                if err == EINTR { continue }
                if err != EWOULDBLOCK {
                    os_log("Failed to acquire preference lock file (errno=%d)", log: logger, type: .error, err)
                    return nil
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    os_log("Timed out acquiring preference lock file", log: logger, type: .error)
                    return nil
                }
                usleep(10_000)
            }
        } else {
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                os_log("Failed to acquire preference lock file (errno=%d)", log: logger, type: .error, errno)
                return nil
            }
        }
        locked = true
        return body()
    }

    /// Test seam intercepting directory writability checks off the cache queue (QS-08).
    var directoryWritabilityProbeForTesting: ((URL) -> Bool)?

    private func ensureWritableOnIOQueue(previouslyKnownWritable: Bool) -> Bool {
        let dir = fileURL.deletingLastPathComponent()
        if let probe = directoryWritabilityProbeForTesting {
            return probe(dir)
        }
        if previouslyKnownWritable {
            var st = stat()
            let dirPresent = dir.withUnsafeFileSystemRepresentation { p -> Bool in
                guard let p else { return false }
                return stat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            }
            if dirPresent { return true }
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return FileManager.default.isWritableFile(atPath: dir.path)
    }

    /// Serializes a validated preference dictionary once and enforces the same `maxPreferenceFileBytes`
    /// ceiling that cold readers enforce, preventing oversized writes from producing unreadable plists (R40 F-11).
    private static func serializeValidatedPreferencePlist(_ dict: [String: Any]) -> Data? {
        guard PropertyListSerialization.propertyList(dict, isValidFor: .xml) else {
            return nil
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0),
              data.count <= maxPreferenceFileBytes else {
            return nil
        }
        return data
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return true }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    /// Throwing disk reader distinguishing confirmed ENOENT absence, malformed plist bytes,
    /// and transient I/O errors so a read failure never overwrites valid preferences with stale cache (S2-05).
    private func readDiskDictionaryThrowing() throws -> DiskReadOutcome {
        let data: Data
        do {
            if let reader = diskDataReaderForTesting {
                data = try reader(fileURL)
            } else {
                data = try BoundedFileReader.read(fileURL, maxBytes: Self.maxPreferenceFileBytes, rejectSymlink: false)
            }
        } catch {
            if Self.isNoSuchFileError(error) {
                return .absent
            }
            if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.fileReadTooLarge.rawValue {
                // R41 F-01: Keep an oversized file distinct from confirmed corruption so migration
                // and synchronize never erase a valid >2 MiB plist.
                return .oversized
            }
            throw error
        }
        if data.count > Self.maxPreferenceFileBytes {
            return .oversized
        }
        do {
            let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            if let dict = plist as? [String: Any] {
                return .loaded(dict)
            }
            return .corruptPlist
        } catch {
            return .corruptPlist
        }
    }

    private static func loadValidatedSnapshot(
        from fileURL: URL,
        diskReader: ((URL) throws -> Data)? = nil,
        afterReadHook: (() -> Void)? = nil
    ) -> SnapshotLoadOutcome {
        for attempt in 0..<2 {
            let before = fileFingerprint(of: fileURL)
            let readResult: Result<Data, Error>
            do {
                let rawData: Data
                if let diskReader {
                    rawData = try diskReader(fileURL)
                } else {
                    rawData = try BoundedFileReader.read(fileURL, maxBytes: Self.maxPreferenceFileBytes, rejectSymlink: false)
                }
                readResult = .success(rawData)
            } catch {
                readResult = .failure(error)
            }
            afterReadHook?()
            let after = fileFingerprint(of: fileURL)
            if before != after {
                if attempt == 0 {
                    continue
                }
                // Two consecutive replacements during read: never pair pre-replacement bytes
                // with a post-replacement fingerprint (Q23-13).
                return .unstable
            }
            switch readResult {
            case .success(let rawData):
                if rawData.count > Self.maxPreferenceFileBytes {
                    return .oversized(after)
                }
                if let parsed = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String: Any] {
                    return .valid(parsed, after)
                }
                return .invalidFormat(after)
            case .failure(let error):
                if isNoSuchFileError(error) && after == nil && !FileManager.default.fileExists(atPath: fileURL.path) {
                    return .absent
                }
                let ns = error as NSError
                if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadTooLarge.rawValue {
                    return .oversized(after)
                }
                // Transient open/read failure where no plist bytes were parsed: keep cache and allow retry (Q23-14).
                return .transientIOError(after)
            }
        }
        return .unstable
    }

    /// Creates a store backed by the default shared plist location.
    /// - Parameter alwaysReload: When true, re-reads from disk on every read.
    ///   Use `true` for the QuickLook extension (short-lived, needs latest settings).
    ///   Use `false` for the main app (long-lived, writes settings itself).
    /// - Parameter deferInitialDiskLoad: When true, performs ZERO synchronous filesystem calls
    ///   during initialization so cold Quick Look startup can never block before arming its
    ///   document read deadline (Q25-06); the first off-main `refreshSnapshotAsync` populates cache.
    public convenience init(alwaysReload: Bool = false, deferInitialDiskLoad: Bool = false) {
        let url = Self.defaultFileURL()
        self.init(fileURL: url, alwaysReload: alwaysReload, deferInitialDiskLoad: deferInitialDiskLoad)
    }

    private final class ReadOnlySnapshotFlight {
        let lock = NSLock()
        var completed = false
        var result: [String: Any] = [:]
        var waiters: [DispatchSemaphore] = []
    }

    private static let readOnlySnapshotQueue = DispatchQueue(
        label: "com.xykong.Markdown.SharedPreferenceStore.ReadOnly",
        qos: .utility,
        attributes: .concurrent
    )
    private static let readOnlySnapshotStateLock = NSLock()
    private static var inFlightReadOnlySnapshots: [String: ReadOnlySnapshotFlight] = [:]
    /// Maximum number of distinct stalled read-only snapshot URLs allowed to occupy background
    /// utility workers simultaneously (R57 F-03).
    static let maxInFlightReadOnlySnapshots = 2
    /// Optional test seams for bounded read-only CLI preference snapshot lookups (R53 Host F-02, R57 F-03).
    static var readOnlySnapshotTimeoutForTesting: TimeInterval?
    static var readOnlySnapshotReaderForTesting: ((URL) -> [String: Any])?
    static func resetReadOnlySnapshotPoolForTesting() {
        readOnlySnapshotStateLock.lock()
        inFlightReadOnlySnapshots.removeAll()
        readOnlySnapshotStateLock.unlock()
    }
    static var inFlightReadOnlySnapshotCountForTesting: Int {
        readOnlySnapshotStateLock.lock()
        defer { readOnlySnapshotStateLock.unlock() }
        return inFlightReadOnlySnapshots.count
    }

    /// Reads an existing shared-preferences plist snapshot WITHOUT creating directories,
    /// acquiring write locks, or running App Group migration, using single-flight admission per URL
    /// and a bounded worker cap so bursts of timed-out calls never accumulate blocked workers (B7-33, R53 H-02, R57 F-03).
    public static func readOnlySnapshot(from fileURL: URL? = nil, timeout: TimeInterval? = nil) -> [String: Any] {
        let targetURL = fileURL ?? defaultFileURL()
        let key = targetURL.standardizedFileURL.path
        let effectiveTimeout = max(0.03, timeout ?? readOnlySnapshotTimeoutForTesting ?? 0.75)
        let customReader = readOnlySnapshotReaderForTesting
        let done = DispatchSemaphore(value: 0)

        let flight: ReadOnlySnapshotFlight
        var shouldStartReader = false

        readOnlySnapshotStateLock.lock()
        if let existing = inFlightReadOnlySnapshots[key] {
            existing.lock.lock()
            if existing.completed {
                let loaded = existing.result
                existing.lock.unlock()
                readOnlySnapshotStateLock.unlock()
                return loaded
            }
            existing.waiters.append(done)
            existing.lock.unlock()
            flight = existing
            readOnlySnapshotStateLock.unlock()
        } else if inFlightReadOnlySnapshots.count >= maxInFlightReadOnlySnapshots {
            readOnlySnapshotStateLock.unlock()
            return [:]
        } else {
            let created = ReadOnlySnapshotFlight()
            created.waiters.append(done)
            inFlightReadOnlySnapshots[key] = created
            flight = created
            shouldStartReader = true
            readOnlySnapshotStateLock.unlock()
        }

        if shouldStartReader {
            readOnlySnapshotQueue.async {
                let loaded: [String: Any]
                if let customReader {
                    loaded = customReader(targetURL)
                } else if FileManager.default.fileExists(atPath: targetURL.path),
                          case .valid(let dict, _) = loadValidatedSnapshot(from: targetURL) {
                    loaded = dict
                } else {
                    loaded = [:]
                }

                readOnlySnapshotStateLock.lock()
                if inFlightReadOnlySnapshots[key] === flight {
                    inFlightReadOnlySnapshots.removeValue(forKey: key)
                }
                readOnlySnapshotStateLock.unlock()

                flight.lock.lock()
                flight.result = loaded
                flight.completed = true
                let waiters = flight.waiters
                flight.waiters.removeAll()
                flight.lock.unlock()

                for waiter in waiters {
                    waiter.signal()
                }
            }
        }

        guard done.wait(timeout: .now() + effectiveTimeout) == .success else {
            flight.lock.lock()
            flight.waiters.removeAll { $0 === done }
            flight.lock.unlock()
            return [:]
        }
        flight.lock.lock()
        defer { flight.lock.unlock() }
        return flight.result
    }

    /// Creates a store backed by a specific file URL (for testing).
    public init(fileURL: URL, alwaysReload: Bool = false, deferInitialDiskLoad: Bool = false) {
        self.fileURL = fileURL
        self.alwaysReload = alwaysReload

        if deferInitialDiskLoad {
            self.canWrite = false
            self.cache = [:]
            self.snapshotState = .uninitialized
            return
        }

        // Ensure the parent directory exists (succeeds for unsandboxed main app;
        // may fail for sandboxed extension — that's expected).
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Use an explicit writability check rather than inferring from directory creation,
        // since createDirectory can succeed for an existing directory even without write access.
        self.canWrite = FileManager.default.isWritableFile(atPath: dir.path)

        // Load existing preferences from file with before/after fingerprint validation so
        // an intervening atomic replacement never pairs old values with a new fingerprint.
        switch Self.loadValidatedSnapshot(from: fileURL) {
        case .valid(let dict, let fp):
            self.cache = dict
            self.snapshotState = fp.map { .valid($0) } ?? .uninitialized
        case .invalidFormat(let fp):
            self.cache = [:]
            self.snapshotState = .invalidOnDisk(fp)
        case .oversized(let fp):
            self.cache = [:]
            self.snapshotState = .oversizedOnDisk(fp)
        case .absent:
            self.cache = [:]
            self.snapshotState = .absent
        case .unstable, .transientIOError:
            self.cache = [:]
            self.snapshotState = .uninitialized
        }
    }

    /// R44 Host F-08: Performs initial directory preparation, writability probing, disk snapshot
    /// loading, and optional App Group migration completely off the main thread without overwriting
    /// intervening in-memory edits, then delivers the versioned snapshot on the main queue.
    public func bootstrapFromDiskAsync(
        migrateFromAppGroup: Bool,
        legacyDefaults: UserDefaults? = nil,
        lockTimeout: TimeInterval? = 0.25,
        onMigration: ((String, Any) -> Void)? = nil,
        completion: @escaping (_ snapshot: [String: Any], _ revision: UInt64) -> Void
    ) {
        let url = self.fileURL
        let reader = self.diskDataReaderForTesting
        let writabilityProbe = self.directoryWritabilityProbeForTesting
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.ioQueue.sync {
                let dir = url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let writable = writabilityProbe?(dir) ?? FileManager.default.isWritableFile(atPath: dir.path)
                let outcome = Self.loadValidatedSnapshot(from: url, diskReader: reader)
                self.queue.sync {
                    self.canWrite = writable
                    let prevCache = self.cache
                    switch outcome {
                    case .valid(let dict, let fp):
                        var merged = dict
                        for key in self.dirtyRemovals { merged.removeValue(forKey: key) }
                        for (key, value) in self.dirtyValues { merged[key] = value }
                        self.cache = merged
                        if !NSDictionary(dictionary: prevCache).isEqual(to: merged) {
                            self.cacheRevision &+= 1
                        }
                        self.authoritativeDiskLoadEpoch &+= 1
                        self.snapshotState = fp.map { .valid($0) } ?? .uninitialized
                    case .invalidFormat(let fp):
                        var merged: [String: Any] = [:]
                        for (key, value) in self.dirtyValues { merged[key] = value }
                        self.cache = merged
                        self.authoritativeDiskLoadEpoch &+= 1
                        self.snapshotState = .invalidOnDisk(fp)
                    case .oversized(let fp):
                        var merged: [String: Any] = [:]
                        for (key, value) in self.dirtyValues { merged[key] = value }
                        self.cache = merged
                        self.authoritativeDiskLoadEpoch &+= 1
                        self.snapshotState = .oversizedOnDisk(fp)
                    case .absent:
                        var merged: [String: Any] = [:]
                        for (key, value) in self.dirtyValues { merged[key] = value }
                        self.cache = merged
                        self.authoritativeDiskLoadEpoch &+= 1
                        self.snapshotState = .absent
                    case .unstable, .transientIOError:
                        self.snapshotState = .uninitialized
                    }
                }
            }
            if migrateFromAppGroup {
                self.migrateFromAppGroupIfNeeded(
                    legacyDefaults: legacyDefaults,
                    lockTimeout: lockTimeout,
                    onMigration: onMigration
                )
            }
            let (snap, rev) = self.cachedSnapshotWithRevision()
            DispatchQueue.main.async {
                completion(snap, rev)
            }
        }
    }

    // MARK: - One-time migration from App Group UserDefaults

    /// Migrates preferences from the legacy App Group UserDefaults to this file-based store.
    /// Safe to call multiple times — runs only once per installation.
    /// Runs through `ioQueue` with the exact same lock ordering as `_synchronizeOnIOQueue`
    /// (`ioQueue -> path lock -> short queue.sync`) so migration and concurrent flushes can never deadlock (Q9-06).
    /// When `lockTimeout` is set (default `0.25s` for startup), contention never stalls GUI launch:
    /// bootstrap continues with the validated snapshot and retries migration asynchronously without
    /// prematurely marking migration complete (H10-17).
    public func migrateFromAppGroupIfNeeded(
        legacyDefaults: UserDefaults? = nil,
        lockTimeout: TimeInterval? = 0.25,
        onMigration: ((String, Any) -> Void)? = nil
    ) {
        migrateFromAppGroupInternal(
            legacyDefaults: legacyDefaults,
            lockTimeout: lockTimeout,
            attempt: 0,
            onMigration: onMigration
        )
    }

    private func migrateFromAppGroupInternal(
        legacyDefaults: UserDefaults?,
        lockTimeout: TimeInterval?,
        attempt: Int,
        onMigration: ((String, Any) -> Void)?
    ) {
        // R41 F-01 & F-06: Never perform directory writability probes or disk reloads on `queue`;
        // check in-memory migration/oversized state quickly here, and let `runMigrationOnIOQueue`
        // probe writability and read disk on `ioQueue` so cached readers are never blocked and
        // `canWrite` is mutated exclusively on `queue`.
        let shouldRun: Bool = queue.sync {
            if case .oversizedOnDisk = snapshotState { return false }
            return cache[Self.migrationDoneKey] == nil
        }
        guard shouldRun else { return }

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
        let resolvedLegacy = legacyDefaults ?? UserDefaults(suiteName: Self.legacyAppGroupIdentifier)
        var candidateLegacyValues: [(String, Any)] = []
        if let resolvedLegacy {
            for key in keysToMigrate {
                if let value = resolvedLegacy.object(forKey: key) {
                    candidateLegacyValues.append((key, value))
                }
            }
        }

        beforeMigrationLockForTesting?()

        // Run locked disk merge through `ioQueue` with strict lock order: ioQueue -> withFileWriteLock -> queue.sync.
        let outcome = ioQueue.sync {
            runMigrationOnIOQueue(candidateLegacyValues: candidateLegacyValues, lockTimeout: lockTimeout)
        }

        if outcome.deferred {
            guard attempt < Self.maxAutomaticMigrationRetries else {
                os_log("Deferred preference migration reached retry limit without completing", log: logger, type: .error)
                return
            }
            // Dispatch the delayed retry from a separate utility queue (never from inside `ioQueue`)
            // so calling `ioQueue.sync` on retry cannot deadlock on the same serial queue (Q11-01).
            let delay = max(0.01, migrationRetryDelayForTesting)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.migrateFromAppGroupInternal(
                    legacyDefaults: resolvedLegacy,
                    lockTimeout: 2.0,
                    attempt: attempt + 1,
                    onMigration: onMigration
                )
            }
            return
        }

        // Invoke caller callback completely outside all store locks and off `ioQueue`.
        if !outcome.committed.isEmpty {
            for (key, value) in outcome.committed {
                onMigration?(key, value)
            }
            os_log("Migrated %{public}d preference(s) from App Group UserDefaults", log: logger, type: .info, outcome.committed.count)
        }
    }

    /// Executes strictly on `ioQueue` (never re-entering `ioQueue.sync`).
    private func runMigrationOnIOQueue(
        candidateLegacyValues: [(String, Any)],
        lockTimeout: TimeInterval?
    ) -> (committed: [(String, Any)], deferred: Bool) {
        let initialState: (canProceed: Bool, knownWritable: Bool) = queue.sync {
            (cache[Self.migrationDoneKey] == nil, canWrite)
        }
        guard initialState.canProceed else { return ([], false) }
        let writable = ensureWritableOnIOQueue(previouslyKnownWritable: initialState.knownWritable)
        queue.sync { canWrite = writable }
        guard writable else { return ([], false) }

        guard let result: [(String, Any)] = withFileWriteLock(timeout: lockTimeout, {
            let outcome: DiskReadOutcome
            do {
                outcome = try readDiskDictionaryThrowing()
            } catch {
                os_log("Skipping preference migration due to transient disk read failure", log: logger, type: .error)
                return []
            }

            // Snapshot dirty state in a short critical section under the path lock (same order as synchronize).
            let snapshot: (values: [String: Any], removals: Set<String>, revisions: [String: UInt64], cacheFallback: [String: Any]) = queue.sync {
                (dirtyValues, dirtyRemovals, dirtyKeyRevisions, cache)
            }

            var merged: [String: Any]
            switch outcome {
            case .loaded(let dict):
                merged = dict
            case .absent:
                merged = [:]
            case .corruptPlist:
                merged = snapshot.cacheFallback
            case .oversized:
                // R41 F-01: Defer migration without erasing an oversized on-disk plist.
                let fp = Self.fileFingerprint(of: fileURL)
                queue.sync {
                    snapshotState = .oversizedOnDisk(fp)
                }
                os_log("Skipping preference migration because existing plist exceeds %d-byte limit",
                       log: logger, type: .error, Self.maxPreferenceFileBytes)
                return []
            }

            if merged[Self.migrationDoneKey] != nil {
                let fp = Self.fileFingerprint(of: fileURL)
                queue.sync {
                    var refreshed = merged
                    for key in dirtyRemovals { refreshed.removeValue(forKey: key) }
                    for (key, value) in dirtyValues { refreshed[key] = value }
                    cache = refreshed
                    cacheRevision &+= 1
                    mutationEpoch &+= 1
                    if let fp { snapshotState = .valid(fp) }
                }
                return []
            }

            var applied: [(String, Any)] = []
            for (key, value) in candidateLegacyValues {
                if merged[key] == nil && snapshot.values[key] == nil && !snapshot.removals.contains(key) {
                    merged[key] = value
                    applied.append((key, value))
                }
            }
            for key in snapshot.removals {
                merged.removeValue(forKey: key)
            }
            for (key, value) in snapshot.values {
                merged[key] = value
            }
            merged[Self.migrationDoneKey] = true

            guard let serialized = Self.serializeValidatedPreferencePlist(merged) else {
                os_log("Migrated preferences are invalid or exceed %d-byte limit — migration write skipped",
                       log: logger, type: .error, Self.maxPreferenceFileBytes)
                return []
            }
            let success: Bool
            do {
                try serialized.write(to: fileURL, options: .atomic)
                success = true
            } catch {
                success = false
            }
            let newFingerprint = success ? Self.fileFingerprint(of: fileURL) : nil
            if success {
                queue.sync {
                    // Clear ONLY keys whose dirty revision did not advance during migration,
                    // preserving any newer edits written concurrently (Q9-06).
                    for (key, snappedRev) in snapshot.revisions where dirtyKeyRevisions[key] == snappedRev {
                        dirtyValues.removeValue(forKey: key)
                        dirtyRemovals.remove(key)
                        dirtyKeyRevisions.removeValue(forKey: key)
                    }
                    var updatedCache = merged
                    for key in dirtyRemovals { updatedCache.removeValue(forKey: key) }
                    for (key, value) in dirtyValues { updatedCache[key] = value }
                    cache = updatedCache
                    cacheRevision &+= 1
                    mutationEpoch &+= 1
                    snapshotState = newFingerprint.map { .valid($0) } ?? .uninitialized
                }
                return applied
            }
            return []
        }) else {
            return ([], true)
        }
        return (result, false)
    }

    // MARK: - Reading

    /// Returns the validated in-memory snapshot immediately with ZERO filesystem I/O so UI and
    /// Quick Look preparation paths never block behind a stalled preferences directory or bad plist (Q22-15).
    /// True when the last disk read hit a transient I/O or concurrent-write instability error
    /// rather than confirming a valid, absent, permanently invalid, or oversized file (R53 Q-03).
    public var isTransientlyUnavailable: Bool {
        queue.sync {
            if case .uninitialized = snapshotState { return true }
            return false
        }
    }

    public func cachedSnapshot() -> [String: Any] {
        queue.sync { cache }
    }

    /// Returns the validated in-memory snapshot alongside its monotonic revision with ZERO filesystem I/O (Q26-01).
    public func cachedSnapshotWithRevision() -> (snapshot: [String: Any], revision: UInt64) {
        queue.sync { (cache, cacheRevision) }
    }

    private func verifiedBoolLocked(forKey key: String) -> VerifiedBoolPreference {
        if dirtyRemovals.contains(key) {
            return .verifiedMissing
        }
        if let dirtyVal = dirtyValues[key] {
            // R41 F-11: Treat `NSNumber` as terminal so numeric values (`0`, `1`, floats) never
            // fall through to `as? Bool` bridging and masquerade as an explicit Boolean choice.
            if let num = dirtyVal as? NSNumber {
                return CFGetTypeID(num) == CFBooleanGetTypeID() ? .explicit(num.boolValue) : .unavailable
            }
            if let b = dirtyVal as? Bool {
                return .explicit(b)
            }
            // Q29-18: Present non-Boolean value is malformed, NOT absent.
            return .unavailable
        }
        switch snapshotState {
        case .valid:
            if let raw = cache[key] {
                if let num = raw as? NSNumber {
                    return CFGetTypeID(num) == CFBooleanGetTypeID() ? .explicit(num.boolValue) : .unavailable
                }
                if let b = raw as? Bool {
                    return .explicit(b)
                }
                // Q29-18: Present non-Boolean value (e.g. String "false") must return `.unavailable`
                // rather than `.verifiedMissing` so opt-out preferences never silently default to true.
                return .unavailable
            }
            return .verifiedMissing
        case .absent:
            return .verifiedMissing
        case .uninitialized, .invalidOnDisk, .oversizedOnDisk:
            return .unavailable
        }
    }

    /// Purely in-memory verified Boolean lookup with ZERO disk I/O (Q26-06, Q26-09).
    public func cachedVerifiedBool(forKey key: String) -> VerifiedBoolPreference {
        queue.sync { verifiedBoolLocked(forKey: key) }
    }

    /// Synchronously reloads if needed and distinguishes an explicit Boolean, a confirmed missing
    /// key, and an unreadable/uninitialized store state (Q26-09).
    public func verifiedBool(forKey key: String) -> VerifiedBoolPreference {
        queue.sync {
            reloadIfNeeded()
            return verifiedBoolLocked(forKey: key)
        }
    }

    /// Resolves a Boolean preference off the main thread under a bounded deadline without blocking
    /// the main queue, returning `.unavailable` when the refresh times out or the plist cannot be
    /// verified so an explicit opt-out is preserved across slow or failed reads (Q26-06, Q26-09).
    public func resolveVerifiedBoolAsync(
        forKey key: String,
        timeout: TimeInterval = 1.0,
        completion: @escaping (VerifiedBoolPreference) -> Void
    ) {
        // If this process has an explicit dirty override for `key`, honor it immediately without
        // blocking on disk I/O.
        let immediateDirty: VerifiedBoolPreference? = queue.sync {
            if dirtyRemovals.contains(key) || dirtyValues[key] != nil {
                return verifiedBoolLocked(forKey: key)
            }
            return nil
        }
        if let immediateDirty {
            if Thread.isMainThread {
                completion(immediateDirty)
            } else {
                DispatchQueue.main.async { completion(immediateDirty) }
            }
            return
        }
        refreshAsyncWithRevision(timeout: timeout) { [weak self] _, _, _, timedOut in
            guard let self else {
                completion(.unavailable)
                return
            }
            if timedOut {
                completion(.unavailable)
            } else {
                completion(self.cachedVerifiedBool(forKey: key))
            }
        }
    }

    /// Performs a bounded off-main disk refresh without blocking `cachedSnapshot()`, coalescing
    /// concurrent refresh requests and settling callers within `timeout` seconds (Q22-15).
    public func refreshAsync(
        timeout: TimeInterval = 2.0,
        completion: ((_ changed: Bool, _ snapshot: [String: Any]) -> Void)? = nil
    ) {
        refreshAsyncWithRevision(timeout: timeout) { changed, snapshot, _, _ in
            completion?(changed, snapshot)
        }
    }

    /// Bounded off-main disk refresh that also reports the monotonic cache revision and whether
    /// settlement occurred via timeout so late disk updates never trigger render loops (Q26-01, Q26-06, Q27-05).
    public func refreshAsyncWithRevision(
        timeout: TimeInterval = 2.0,
        completion: ((_ changed: Bool, _ snapshot: [String: Any], _ revision: UInt64, _ timedOut: Bool) -> Void)? = nil
    ) {
        let shouldStart: Bool = queue.sync {
            let startingFreshPass = !asyncRefreshInFlight
            if let completion {
                let waiterID = UUID()
                let lock = NSLock()
                var pendingCompletion: ((Bool, [String: Any], UInt64, Bool) -> Void)? = completion
                let deliverOnce: (Bool, [String: Any], UInt64, Bool) -> Void = { changed, snap, rev, timedOut in
                    lock.lock()
                    let cb = pendingCompletion
                    pendingCompletion = nil
                    lock.unlock()
                    guard let cb else { return }
                    DispatchQueue.main.async { cb(changed, snap, rev, timedOut) }
                }
                let entry = AsyncRefreshWaiter(id: waiterID, deliver: deliverOnce)
                if startingFreshPass {
                    activeRefreshWaiters.append(entry)
                } else {
                    nextRefreshWaiters.append(entry)
                }
                let snapFallback = cache
                let revFallback = cacheRevision
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout)) { [weak self] in
                    let latestFallback: ([String: Any], UInt64)
                    if let self {
                        latestFallback = self.queue.sync {
                            self.activeRefreshWaiters.removeAll { $0.id == waiterID }
                            self.nextRefreshWaiters.removeAll { $0.id == waiterID }
                            return (self.cache, self.cacheRevision)
                        }
                    } else {
                        latestFallback = (snapFallback, revFallback)
                    }
                    deliverOnce(false, latestFallback.0, latestFallback.1, true)
                }
            }
            if !startingFreshPass {
                asyncRefreshPending = true
                return false
            }
            asyncRefreshInFlight = true
            return true
        }
        guard shouldStart else { return }
        runNextAsyncRefresh()
    }

    private func applyLoadedOutcomeLocked(_ outcome: SnapshotLoadOutcome, preCapturedFingerprint: FileFingerprint?) {
        var loaded: [String: Any]
        switch outcome {
        case .valid(let dict, let fp):
            loaded = dict
            snapshotState = fp.map { .valid($0) } ?? .uninitialized
            consecutiveTransientReadFailures = 0
            transientRetryBackoffUntil = 0
            lastTransientFailureFingerprint = nil
        case .invalidFormat(let fp):
            os_log("WARNING: plist at %{private}@ exists but failed to parse — keeping cached values",
                   log: logger, type: .error, fileURL.path)
            loaded = cache
            snapshotState = .invalidOnDisk(fp ?? preCapturedFingerprint)
            consecutiveTransientReadFailures = 0
            transientRetryBackoffUntil = 0
            lastTransientFailureFingerprint = nil
        case .oversized(let fp):
            os_log("WARNING: plist at %{private}@ exceeds %d-byte limit — preserving on-disk file and keeping cached values",
                   log: logger, type: .error, fileURL.path, Self.maxPreferenceFileBytes)
            loaded = cache
            snapshotState = .oversizedOnDisk(fp ?? preCapturedFingerprint)
            consecutiveTransientReadFailures = 0
            transientRetryBackoffUntil = 0
            lastTransientFailureFingerprint = nil
        case .absent:
            loaded = [:]
            snapshotState = .absent
            consecutiveTransientReadFailures = 0
            transientRetryBackoffUntil = 0
            lastTransientFailureFingerprint = nil
        case .unstable:
            // Keep last coherent snapshot and force a fresh read on the next refresh (Q23-13).
            loaded = cache
            snapshotState = .uninitialized
            consecutiveTransientReadFailures = 0
            transientRetryBackoffUntil = 0
            lastTransientFailureFingerprint = nil
        case .transientIOError(let fp):
            // Keep last coherent snapshot without pinning as invalidOnDisk; apply bounded backoff
            // only on repeated failures for the same fingerprint (Q23-14).
            os_log("Transient preference read failure at %{private}@ — keeping cached values for retry",
                   log: logger, type: .error, fileURL.path)
            loaded = cache
            snapshotState = .uninitialized
            let observedFP = fp ?? preCapturedFingerprint
            if lastTransientFailureFingerprint == observedFP {
                consecutiveTransientReadFailures += 1
            } else {
                consecutiveTransientReadFailures = 1
                lastTransientFailureFingerprint = observedFP
            }
            if let overrideBackoff = transientReadRetryBackoffForTesting {
                transientRetryBackoffUntil = overrideBackoff > 0 ? (ProcessInfo.processInfo.systemUptime + overrideBackoff) : 0
            } else if consecutiveTransientReadFailures >= 2 {
                let backoff = min(2.0, 0.05 * pow(2.0, Double(consecutiveTransientReadFailures - 2)))
                transientRetryBackoffUntil = ProcessInfo.processInfo.systemUptime + backoff
            } else {
                transientRetryBackoffUntil = 0
            }
        }
        for key in dirtyRemovals {
            loaded.removeValue(forKey: key)
        }
        for (key, value) in dirtyValues {
            loaded[key] = value
        }
        let changed = !Self.plistDictionariesEqual(cache, loaded)
        cache = loaded
        authoritativeDiskLoadEpoch &+= 1
        if changed {
            cacheRevision &+= 1
        }
    }

    /// Compares typed plist dictionaries strictly by runtime value type (distinguishing e.g.
    /// string `"18"` vs integer `18`, and `CFBoolean` `true` vs integer `1`) so correcting a
    /// mistyped preference value always advances `cacheRevision` for live previews (QS-12).
    static func plistValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let lNum = lhs as? NSNumber, let rNum = rhs as? NSNumber {
            let lIsBool = CFGetTypeID(lNum) == CFBooleanGetTypeID()
            let rIsBool = CFGetTypeID(rNum) == CFBooleanGetTypeID()
            if lIsBool != rIsBool { return false }
            if lIsBool { return lNum.boolValue == rNum.boolValue }
            return lNum.isEqual(to: rNum)
        }
        if let lStr = lhs as? String, let rStr = rhs as? String { return lStr == rStr }
        if let lData = lhs as? Data, let rData = rhs as? Data { return lData == rData }
        if let lDate = lhs as? Date, let rDate = rhs as? Date { return lDate == rDate }
        if let lArr = lhs as? [Any], let rArr = rhs as? [Any] {
            guard lArr.count == rArr.count else { return false }
            for idx in 0..<lArr.count where !plistValuesEqual(lArr[idx], rArr[idx]) {
                return false
            }
            return true
        }
        if let lDict = lhs as? [String: Any], let rDict = rhs as? [String: Any] {
            return plistDictionariesEqual(lDict, rDict)
        }
        return false
    }

    static func plistDictionariesEqual(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (key, lVal) in lhs {
            guard let rVal = rhs[key], plistValuesEqual(lVal, rVal) else { return false }
        }
        return true
    }

    private func shouldSkipForTransientBackoffLocked(currentFingerprint: FileFingerprint?) -> Bool {
        guard snapshotState == .uninitialized,
              transientRetryBackoffUntil > ProcessInfo.processInfo.systemUptime else {
            return false
        }
        // If the file changed on disk since the transient failure, retry immediately.
        return currentFingerprint == lastTransientFailureFingerprint
    }

    private func runNextAsyncRefresh() {
        let url = fileURL
        let reader = diskDataReaderForTesting
        let hook = afterDiskReadBeforeFingerprintCapture
        let afterFinalHook = afterFinalFingerprintBeforeCommitForTesting
        let beforeDeliverHook = beforeDeliverAsyncRefreshWaitersForTesting
        let (currentState, backoffUntil, lastTransientFP, startMutationEpoch, startDiskLoadEpoch): (SnapshotState, TimeInterval, FileFingerprint?, UInt64, UInt64) = queue.sync {
            (snapshotState, transientRetryBackoffUntil, lastTransientFailureFingerprint, mutationEpoch, authoritativeDiskLoadEpoch)
        }

        refreshIOQueue.async { [weak self] in
            guard let self else { return }
            let statProbe = Self.probeStat(of: url)
            let currentFP: FileFingerprint?
            let needsRead: Bool
            switch statProbe {
            case .present(let fp):
                currentFP = fp
                switch currentState {
                case .valid(let prev) where prev == fp:
                    needsRead = false
                case .invalidOnDisk(let bad) where bad == fp:
                    needsRead = false
                case .oversizedOnDisk(let big) where big == fp:
                    needsRead = false
                case .uninitialized where backoffUntil > ProcessInfo.processInfo.systemUptime && lastTransientFP == fp:
                    needsRead = false
                default:
                    needsRead = true
                }
            case .absentConfirmed:
                currentFP = nil
                if currentState == .uninitialized && backoffUntil > ProcessInfo.processInfo.systemUptime && lastTransientFP == nil {
                    needsRead = false
                } else {
                    needsRead = !(currentState == .absent && reader == nil)
                }
            case .error:
                // QS-13: A permission or I/O stat failure is NOT confirmed absence; fall through
                // to the validated reader so `.absent` transitions out of `.verifiedMissing` to `.uninitialized`.
                currentFP = nil
                if currentState == .uninitialized && backoffUntil > ProcessInfo.processInfo.systemUptime && lastTransientFP == nil {
                    needsRead = false
                } else {
                    needsRead = true
                }
            }

            let loadedOutcome: SnapshotLoadOutcome? = needsRead
                ? Self.loadValidatedSnapshot(from: url, diskReader: reader, afterReadHook: hook)
                : nil

            afterFinalHook?()

            let (changed, updatedSnap, updatedRev, waiters, runAgain): (Bool, [String: Any], UInt64, [AsyncRefreshWaiter], Bool) = self.queue.sync {
                // Q29-17 & F-05: If a local write, synchronize, migration, OR newer synchronous
                // disk observation committed while this background refresh was in flight, DISCARD
                // the stale disk snapshot instead of rolling back memory, and schedule a fresh
                // pass so no waiter observes regressed preferences.
                if self.mutationEpoch != startMutationEpoch || self.authoritativeDiskLoadEpoch != startDiskLoadEpoch {
                    let deferredWaiters = self.activeRefreshWaiters
                    self.activeRefreshWaiters = deferredWaiters + self.nextRefreshWaiters
                    self.nextRefreshWaiters.removeAll()
                    self.asyncRefreshPending = false
                    return (false, self.cache, self.cacheRevision, [], true)
                }
                var didChange = false
                if let outcome = loadedOutcome {
                    self._diskReloadCountForTesting += 1
                    let prevRev = self.cacheRevision
                    self.applyLoadedOutcomeLocked(outcome, preCapturedFingerprint: currentFP)
                    didChange = (self.cacheRevision != prevRev)
                }
                let callbacks = self.activeRefreshWaiters
                self.activeRefreshWaiters.removeAll()
                let pending = self.asyncRefreshPending || !self.nextRefreshWaiters.isEmpty
                self.asyncRefreshPending = false
                if pending {
                    self.activeRefreshWaiters = self.nextRefreshWaiters
                    self.nextRefreshWaiters.removeAll()
                } else {
                    self.asyncRefreshInFlight = false
                }
                return (didChange, self.cache, self.cacheRevision, callbacks, pending)
            }
            if !waiters.isEmpty {
                beforeDeliverHook?(updatedRev)
            }
            for waiter in waiters {
                waiter.deliver(changed, updatedSnap, updatedRev, false)
            }
            if runAgain {
                self.runNextAsyncRefresh()
            }
        }
    }

    /// Returns one validated snapshot (with local dirty overlays applied) from at most ONE disk
    /// reload attempt so batch observations and render setups never re-parse a malformed plist
    /// once per key (Q13-18).
    public func snapshot() -> [String: Any] {
        queue.sync {
            reloadIfNeeded()
            return cache
        }
    }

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
        cacheRevision &+= 1
        mutationEpoch &+= 1
        dirtyValues[key] = value
        dirtyRemovals.remove(key)
        nextDirtyRevision &+= 1
        dirtyKeyRevisions[key] = nextDirtyRevision
    }

    private func removeDirtyLocked(forKey key: String) {
        _ = cache.removeValue(forKey: key)
        cacheRevision &+= 1
        mutationEpoch &+= 1
        dirtyValues.removeValue(forKey: key)
        dirtyRemovals.insert(key)
        nextDirtyRevision &+= 1
        dirtyKeyRevisions[key] = nextDirtyRevision
    }

    public func set(_ value: String, forKey key: String) {
        queue.sync { setDirtyLocked(value, forKey: key) }
    }

    /// Atomically captures the cached pre-mutation snapshot, applies a local dirty write, and
    /// returns the updated snapshot with ZERO synchronous filesystem I/O (QS-16).
    public func setReturningSnapshots(_ value: Any, forKey key: String) -> (before: [String: Any], after: [String: Any]) {
        queue.sync {
            let before = cache
            setDirtyLocked(value, forKey: key)
            return (before, cache)
        }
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

    /// Flush in-memory cache to disk synchronously on the serial I/O worker. No-op for the sandboxed extension.
    @discardableResult
    public func synchronize() -> Bool {
        ioQueue.sync { _synchronizeOnIOQueue() }
    }

    /// Returns true when in-memory edits are still waiting to be flushed to disk (H9-16).
    public var hasPendingDirtyWrites: Bool {
        queue.sync { !dirtyKeyRevisions.isEmpty }
    }

    /// Flushes dirty preferences asynchronously on the dedicated serial I/O worker without
    /// blocking the main thread on cross-process `flock` contention (H7-12, H9-16).
    /// When `timeout` is provided, invokes `completion(false)` once the deadline expires even
    /// if another process holds `flock(LOCK_EX)` indefinitely.
    public func synchronizeAsync(timeout: TimeInterval? = nil, completion: ((Bool) -> Void)? = nil) {
        let stateLock = NSLock()
        var settled = false
        var deadlineTimer: DispatchSourceTimer?

        func finish(_ saved: Bool) {
            stateLock.lock()
            guard !settled else { stateLock.unlock(); return }
            settled = true
            let timer = deadlineTimer
            deadlineTimer = nil
            stateLock.unlock()
            timer?.cancel()
            if let completion {
                DispatchQueue.main.async { completion(saved) }
            }
        }

        if let timeout {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + max(0.05, timeout))
            timer.setEventHandler {
                finish(false)
            }
            stateLock.lock()
            deadlineTimer = timer
            stateLock.unlock()
            timer.resume()
        }

        ioQueue.async { [weak self] in
            guard let self else {
                finish(false)
                return
            }
            let saved = self._synchronizeOnIOQueue()
            finish(saved)
        }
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

    /// Runs strictly on `ioQueue` (never holding `queue` across directory probes, `flock`, or disk I/O)
    /// so main-thread cached reads, edits, and refresh timeouts stay responsive even when the
    /// preferences directory stalls (H7-12, QS-08).
    @discardableResult
    private func _synchronizeOnIOQueue() -> Bool {
        let snapshot: (values: [String: Any], removals: Set<String>, revisions: [String: UInt64], cacheFallback: [String: Any], knownWritable: Bool) = queue.sync {
            return (dirtyValues, dirtyRemovals, dirtyKeyRevisions, cache, canWrite)
        }
        let writable = ensureWritableOnIOQueue(previouslyKnownWritable: snapshot.knownWritable)
        if writable != snapshot.knownWritable {
            queue.sync { canWrite = writable }
        }
        guard writable else { return false }
        if snapshot.values.isEmpty && snapshot.removals.isEmpty {
            return true
        }

        beforeLockAcquireInSynchronize?()
        return withFileWriteLock {
            beforeDiskReadInSynchronize?()
            // Re-read the latest on-disk plist under the cross-process lock using a throwing read so
            // I/O errors abort safely (preserving pending edits and on-disk settings) instead of
            // falling back to stale cache (S2-05).
            let outcome: DiskReadOutcome
            do {
                outcome = try readDiskDictionaryThrowing()
            } catch {
                os_log("Failed to read existing preferences before merge — keeping dirty edits intact",
                       log: logger, type: .error)
                return false
            }
            var merged: [String: Any]
            switch outcome {
            case .loaded(let diskDict):
                merged = diskDict
            case .absent:
                merged = [:]
            case .corruptPlist:
                merged = snapshot.cacheFallback
            case .oversized:
                // R41 F-01: Refuse to overwrite an oversized on-disk plist; preserve dirty edits
                // in memory and surface save failure so recovery can guide the user.
                let fp = Self.fileFingerprint(of: fileURL)
                queue.sync {
                    snapshotState = .oversizedOnDisk(fp)
                }
                os_log("Existing preferences file exceeds %d-byte limit — write aborted to preserve existing settings",
                       log: logger, type: .error, Self.maxPreferenceFileBytes)
                return false
            }
            afterDiskReadBeforeWriteInSynchronize?()
            for key in snapshot.removals {
                merged.removeValue(forKey: key)
            }
            for (key, value) in snapshot.values {
                merged[key] = value
            }

            // Serialize once and enforce `maxPreferenceFileBytes` before atomic replacement so a
            // successful save can never produce a plist rejected by cold readers (R40 F-11).
            guard let serialized = Self.serializeValidatedPreferencePlist(merged) else {
                os_log("Preferences are non-plist-serializable or exceed %d-byte limit — write skipped. Keys: %{public}@",
                       log: logger, type: .error, Self.maxPreferenceFileBytes, Array(merged.keys).joined(separator: ", "))
                return false
            }

            let success: Bool
            do {
                try serialized.write(to: fileURL, options: .atomic)
                success = true
            } catch {
                success = false
            }
            let newFingerprint = success ? Self.fileFingerprint(of: fileURL) : nil
            if success {
                queue.sync {
                    // Clear ONLY keys whose dirty revision has not advanced since we snapshotted,
                    // preserving newer edits made while disk I/O or lock acquisition was in flight (H7-12).
                    for (key, snappedRev) in snapshot.revisions where dirtyKeyRevisions[key] == snappedRev {
                        dirtyValues.removeValue(forKey: key)
                        dirtyRemovals.remove(key)
                        dirtyKeyRevisions.removeValue(forKey: key)
                    }
                    var updatedCache = merged
                    for key in dirtyRemovals { updatedCache.removeValue(forKey: key) }
                    for (key, value) in dirtyValues { updatedCache[key] = value }
                    cache = updatedCache
                    cacheRevision &+= 1
                    mutationEpoch &+= 1
                    snapshotState = newFingerprint.map { .valid($0) } ?? .uninitialized
                }
            } else {
                os_log("Failed to write preferences to %{private}@", log: logger, type: .error, fileURL.path)
            }
            return success
        } ?? false
    }

    /// Must be called within `queue.sync`.
    /// Uses nanosecond stat fingerprint (device, inode, size, mtime, ctime) with before/after
    /// validation, distinguishes verified absence from on-disk parse corruption (S2-23), and
    /// suppresses repeated parse attempts for the exact same invalid on-disk revision (Q22-15).
    private enum StatProbeResult {
        case present(FileFingerprint)
        case absentConfirmed
        case error(Int32)
    }

    private func reloadIfNeeded() {
        switch Self.probeStat(of: fileURL) {
        case .present(let current):
            if case .valid(let prev) = snapshotState, prev == current {
                return
            }
            if case .invalidOnDisk(let badFP) = snapshotState, let badFP, badFP == current {
                return
            }
            if case .oversizedOnDisk(let bigFP) = snapshotState, let bigFP, bigFP == current {
                return
            }
            if shouldSkipForTransientBackoffLocked(currentFingerprint: current) {
                return
            }
            reloadFromDisk(preCapturedFingerprint: current)
        case .absentConfirmed:
            // File is confirmed absent (ENOENT/ENOTDIR): only skip reload when we ALREADY verified absence
            // and no custom reader hook is active.
            if snapshotState == .absent && diskDataReaderForTesting == nil {
                return
            }
            if shouldSkipForTransientBackoffLocked(currentFingerprint: nil) {
                return
            }
            reloadFromDisk(preCapturedFingerprint: nil)
        case .error:
            // QS-13: Permission/I/O errors (EACCES, EPERM, EIO, etc.) must NOT be treated as
            // confirmed absence; run the validated reader so `.absent` transitions to `.uninitialized`.
            if shouldSkipForTransientBackoffLocked(currentFingerprint: nil) {
                return
            }
            reloadFromDisk(preCapturedFingerprint: nil)
        }
    }

    /// Must be called within `queue.sync`. Replays any pending local dirty keys on top of
    /// newly loaded disk contents so external writes never clobber unsaved local edits.
    private func reloadFromDisk(preCapturedFingerprint: FileFingerprint? = nil) {
        _diskReloadCountForTesting += 1
        let outcome = Self.loadValidatedSnapshot(
            from: fileURL,
            diskReader: diskDataReaderForTesting,
            afterReadHook: afterDiskReadBeforeFingerprintCapture
        )
        applyLoadedOutcomeLocked(outcome, preCapturedFingerprint: preCapturedFingerprint)
    }

    internal var currentCacheRevisionForTesting: UInt64 {
        queue.sync { cacheRevision }
    }

    private static func probeStat(of url: URL) -> StatProbeResult {
        var st = stat()
        var err: Int32 = 0
        let ok = url.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else {
                err = EINVAL
                return false
            }
            if stat(path, &st) == 0 { return true }
            err = errno
            return false
        }
        guard ok else {
            if err == ENOENT || err == ENOTDIR {
                return .absentConfirmed
            }
            return .error(err)
        }
        return .present(FileFingerprint(
            device: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec
        ))
    }

    private static func fileFingerprint(of url: URL) -> FileFingerprint? {
        if case .present(let fp) = probeStat(of: url) {
            return fp
        }
        return nil
    }
}
