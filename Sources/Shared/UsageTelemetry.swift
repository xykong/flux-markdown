import Foundation
import Darwin
import os.log

/// Streaming URLSession delegate that blocks redirects and enforces a hard response byte cap
/// BEFORE buffering into memory (checking both advertised `expectedContentLength` and received bytes).
private final class BoundedTelemetrySessionDelegate: NSObject, URLSessionDataDelegate {
    private let maxResponseBytes: Int
    private let lock = NSLock()
    private var states: [Int: (data: Data, response: HTTPURLResponse?, exceeded: Bool, completion: (Data?, HTTPURLResponse?, Error?) -> Void)] = [:]

    init(maxResponseBytes: Int = 64 * 1024) {
        self.maxResponseBytes = maxResponseBytes
    }

    func register(task: URLSessionDataTask, completion: @escaping (Data?, HTTPURLResponse?, Error?) -> Void) {
        lock.lock()
        states[task.taskIdentifier] = (Data(), nil, false, completion)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let tooLarge = response.expectedContentLength > Int64(maxResponseBytes)
        lock.lock()
        if var entry = states[dataTask.taskIdentifier] {
            entry.response = http
            if tooLarge { entry.exceeded = true }
            states[dataTask.taskIdentifier] = entry
        }
        lock.unlock()
        completionHandler(tooLarge ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var entry = states[dataTask.taskIdentifier] else { lock.unlock(); return }
        if entry.exceeded || entry.data.count + data.count > maxResponseBytes {
            entry.exceeded = true
            entry.data.removeAll(keepingCapacity: false)
            states[dataTask.taskIdentifier] = entry
            lock.unlock()
            dataTask.cancel()
            return
        }
        entry.data.append(data)
        states[dataTask.taskIdentifier] = entry
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry else { return }
        if entry.exceeded {
            entry.completion(nil, entry.response, CocoaError(.fileReadTooLarge))
        } else {
            entry.completion(entry.data, entry.response, error)
        }
    }
}

/// Shared disk transactions coordinate host and sandboxed extension processes.
final class UsageTelemetry {
    struct Snapshot: Equatable {
        let enabled: Bool
        let installationID: String
        var disclosed: Bool
    }

    static let shared = UsageTelemetry()
    static let settingsChanged = Notification.Name("FluxMarkdown.UsageStatisticsChanged")
    static let distributedSettingsChanged = Notification.Name("com.xykong.Markdown.UsageStatisticsChanged")
    private let queue = DispatchQueue(label: "com.xykong.Markdown.telemetry", qos: .utility)
    private let directory: URL
    private let session: URLSession
    private let streamDelegate = BoundedTelemetrySessionDelegate(maxResponseBytes: 64 * 1024)
    private let taskLock = NSLock()
    private var task: URLSessionDataTask?
    private var nextBrokerWake = Date.distantPast
    private var brokerPending = false
    /// Test hook invoked after creating the suspended upload task and before acquiring the final opt-out gate.
    var beforeResumeHook: (() -> Void)?

    private let cacheLock = NSLock()
    private var cachedSnapshot: Snapshot?
    private var cachedFileMtimeSec: Int = 0
    private var cachedFileMtimeNsec: Int = 0
    private var cachedFileSize: Int64 = -1
    private var cachedFileInode: UInt64 = 0
    /// Diagnostic counter incremented whenever a disk JSON decode happens in `readSnapshot()`.
    private(set) var diskReadCount = 0

    init(directory: URL = SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("Telemetry"), configuration: URLSessionConfiguration? = nil) {
        self.directory = directory
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil; config.urlCache = nil
        session = URLSession(configuration: config, delegate: streamDelegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func fileStat(_ file: URL) -> (exists: Bool, sec: Int, nsec: Int, size: Int64, inode: UInt64) {
        var st = stat()
        let ok = file.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return stat(path, &st) == 0
        }
        guard ok else { return (false, 0, 0, -1, 0) }
        return (true, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, Int64(st.st_size), UInt64(st.st_ino))
    }

    private func updateCache(from state: UsageTelemetryState, file: URL) {
        let meta = fileStat(file)
        cacheLock.lock()
        cachedSnapshot = Snapshot(enabled: state.enabled, installationID: state.installationID, disclosed: state.disclosed)
        cachedFileMtimeSec = meta.sec
        cachedFileMtimeNsec = meta.nsec
        cachedFileSize = meta.size
        cachedFileInode = meta.inode
        cacheLock.unlock()
    }

    /// Lightweight read-only snapshot used by the 1 Hz session timer:
    /// checks file stat metadata without flock or JSONEncoder double-encoding.
    func readSnapshot() -> Snapshot? {
        let file = directory.appendingPathComponent("counters.json")
        let meta = fileStat(file)
        cacheLock.lock()
        if meta.exists,
           let cached = cachedSnapshot,
           meta.size == cachedFileSize,
           meta.inode == cachedFileInode,
           meta.sec == cachedFileMtimeSec,
           meta.nsec == cachedFileMtimeNsec {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        if !meta.exists {
            // Initialize persisted state once so both processes share the same installationID.
            return transaction(wait: false) { Snapshot(enabled: $0.enabled, installationID: $0.installationID, disclosed: $0.disclosed) }
        }
        do {
            let data = try BoundedFileReader.read(file, maxBytes: 1024 * 1024)
            let state = try JSONDecoder().decode(UsageTelemetryState.self, from: data)
            cacheLock.lock()
            diskReadCount += 1
            let snap = Snapshot(enabled: state.enabled, installationID: state.installationID, disclosed: state.disclosed)
            cachedSnapshot = snap
            cachedFileMtimeSec = meta.sec
            cachedFileMtimeNsec = meta.nsec
            cachedFileSize = meta.size
            cachedFileInode = meta.inode
            cacheLock.unlock()
            return snap
        } catch {
            cacheLock.lock()
            cachedSnapshot = nil
            cacheLock.unlock()
            os_log("Usage statistics snapshot unreadable; collection skipped", type: .debug)
            return nil
        }
    }

    /// Marks disclosure immediately in memory and persists asynchronously off the main thread,
    /// bound to `installationID` so a stale task never suppresses disclosure for a reset identity.
    func markDisclosed(for installationID: String? = nil) {
        cacheLock.lock()
        if let expected = installationID {
            if cachedSnapshot?.enabled == true && cachedSnapshot?.installationID == expected {
                cachedSnapshot?.disclosed = true
            }
        } else if cachedSnapshot?.enabled == true {
            cachedSnapshot?.disclosed = true
        }
        cacheLock.unlock()
        queue.async {
            self.transaction { state in
                guard state.enabled else { return }
                if let expected = installationID, state.installationID != expected { return }
                state.disclosed = true
            }
        }
    }

    enum AuthorizeResumeOutcome: Equatable {
        case authorized
        case disabled
        case identityChanged
        case unavailable
    }

    /// Atomically verifies `enabled` and `installationID` under the shared cross-process `flock`,
    /// distinguishing transient lock/store unavailability from disabled or rotated identity (H10-52).
    func authorizeAndResumeDetailed(
        installationID: String,
        timeout: TimeInterval? = nil,
        resume: () -> Void
    ) -> AuthorizeResumeOutcome {
        guard let result: AuthorizeResumeOutcome = transaction(wait: true, lockTimeout: timeout, recoverMalformedAsDisabled: false, { state -> AuthorizeResumeOutcome in
            guard state.enabled else { return .disabled }
            guard state.installationID == installationID else { return .identityChanged }
            resume()
            return .authorized
        }) else {
            return .unavailable
        }
        return result
    }

    /// Atomically verifies `enabled` and `installationID` under the shared cross-process `flock`
    /// and invokes `resume` while holding the lock so a concurrent opt-out from another process
    /// cannot race an outbound claim or telemetry request. Supports an optional bounded lock
    /// timeout so stalled cross-process lock holders cannot hang callers indefinitely (H8-21).
    func authorizeAndResume(installationID: String, timeout: TimeInterval? = nil, resume: () -> Void) -> Bool {
        authorizeAndResumeDetailed(installationID: installationID, timeout: timeout, resume: resume) == .authorized
    }

    private func acquireFileLock(descriptor: Int32, wait: Bool, timeout: TimeInterval?) -> Bool {
        if !wait {
            return flock(descriptor, LOCK_EX | LOCK_NB) == 0
        }
        guard let timeout else {
            return flock(descriptor, LOCK_EX) == 0
        }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
            let err = errno
            if err != EWOULDBLOCK && err != EINTR { return false }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            usleep(15_000)
        }
    }

    @discardableResult
    func transaction<T>(
        wait: Bool = true,
        lockTimeout: TimeInterval? = nil,
        recoverMalformedAsDisabled: Bool = false,
        _ action: (inout UsageTelemetryState) -> T
    ) -> T? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let descriptor = Darwin.open(directory.appendingPathComponent("state.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return nil }
            defer { Darwin.close(descriptor) }
            guard acquireFileLock(descriptor: descriptor, wait: wait, timeout: lockTimeout) else { return nil }
            defer { flock(descriptor, LOCK_UN) }
            let file = directory.appendingPathComponent("counters.json")
            var state: UsageTelemetryState
            var recoveredCorrupt = false
            let existed = FileManager.default.fileExists(atPath: file.path)
            if existed {
                let data = try BoundedFileReader.read(file, maxBytes: 1024 * 1024)
                do {
                    state = try JSONDecoder().decode(UsageTelemetryState.self, from: data)
                } catch where recoverMalformedAsDisabled {
                    // Explicit Turn Off recovers from malformed counters.json under the lock by
                    // atomically initializing a fresh disabled state (H8-22). Lock contention and
                    // unwritable directories still fail cleanly above/below.
                    state = UsageTelemetryState()
                    state.setEnabled(false)
                    state.disclosed = true
                    recoveredCorrupt = true
                }
            } else { state = UsageTelemetryState() }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let before = try encoder.encode(state)
            let result = action(&state)
            let after = try encoder.encode(state)
            if before != after || !existed || recoveredCorrupt {
                try PrivateFileWriter.writeAtomic(after, to: file)
            }
            updateCache(from: state, file: file)
            return result
        } catch {
            cacheLock.lock()
            cachedSnapshot = nil
            cacheLock.unlock()
            os_log("Usage statistics unavailable; collection skipped", type: .debug)
            return nil
        }
    }
    enum AvailabilityState: Equatable {
        case enabled(installationID: String, disclosed: Bool)
        case disabled
        case unavailable
    }

    /// Distinguishes confirmed enabled, confirmed disabled, and unreadable/locked store state (H7-19).
    var availabilityState: AvailabilityState {
        guard let snap = readSnapshot() else { return .unavailable }
        if snap.enabled {
            return .enabled(installationID: snap.installationID, disclosed: snap.disclosed)
        }
        return .disabled
    }

    var enabled: Bool { readSnapshot()?.enabled ?? false }

    /// Dedicated background queue for UI-initiated telemetry preference reads/writes so cross-process
    /// lock contention never blocks the main thread (H8-21).
    private static let interactivePreferenceQueue = DispatchQueue(label: "com.xykong.Markdown.UsageTelemetry.PreferenceIO", qos: .userInitiated)
    private let preferenceWriteStateLock = NSLock()
    private var pendingPreferenceWriteCount = 0
    private var pendingPreferenceWriteAllSucceeded = true
    private var pendingPreferenceWriteWaiters: [(id: UUID, timer: DispatchSourceTimer?, completion: (Bool) -> Void)] = []
    /// Test hook executed on `interactivePreferenceQueue` before `setEnabled` runs (for deterministic quit-flush testing, H10-03).
    var beforeInteractivePreferenceWriteHook: (() -> Void)?

    /// True while any asynchronous enable/disable preference write is still queued or running (H10-03).
    var hasPendingPreferenceWrites: Bool {
        preferenceWriteStateLock.lock()
        defer { preferenceWriteStateLock.unlock() }
        return pendingPreferenceWriteCount > 0
    }

    /// Waits up to `timeout` seconds for all queued telemetry preference writes (including opt-out)
    /// to finish persisting so immediate quit never silently drops an explicit disable (H10-03).
    func flushPendingPreferenceWritesAsync(timeout: TimeInterval = 2.5, completion: @escaping (Bool) -> Void) {
        let waiterID = UUID()
        preferenceWriteStateLock.lock()
        if pendingPreferenceWriteCount == 0 {
            let ok = pendingPreferenceWriteAllSucceeded
            pendingPreferenceWriteAllSucceeded = true
            preferenceWriteStateLock.unlock()
            DispatchQueue.main.async { completion(ok) }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.preferenceWriteStateLock.lock()
            guard let idx = self.pendingPreferenceWriteWaiters.firstIndex(where: { $0.id == waiterID }) else {
                self.preferenceWriteStateLock.unlock()
                return
            }
            let entry = self.pendingPreferenceWriteWaiters.remove(at: idx)
            self.preferenceWriteStateLock.unlock()
            entry.timer?.cancel()
            DispatchQueue.main.async { entry.completion(false) }
        }
        pendingPreferenceWriteWaiters.append((id: waiterID, timer: timer, completion: completion))
        preferenceWriteStateLock.unlock()
        timer.resume()
    }

    func readAvailabilityStateAsync(completion: @escaping (AvailabilityState) -> Void) {
        Self.interactivePreferenceQueue.async {
            let state = self.availabilityState
            DispatchQueue.main.async { completion(state) }
        }
    }

    func setEnabledAsync(_ enabled: Bool, timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        preferenceWriteStateLock.lock()
        if pendingPreferenceWriteCount == 0 {
            pendingPreferenceWriteAllSucceeded = true
        }
        pendingPreferenceWriteCount += 1
        preferenceWriteStateLock.unlock()

        Self.interactivePreferenceQueue.async {
            self.beforeInteractivePreferenceWriteHook?()
            let saved = self.setEnabled(enabled, wait: true, lockTimeout: timeout)
            var waitersToNotify: [(id: UUID, timer: DispatchSourceTimer?, completion: (Bool) -> Void)] = []
            var batchSucceeded = true
            self.preferenceWriteStateLock.lock()
            self.pendingPreferenceWriteCount = max(0, self.pendingPreferenceWriteCount - 1)
            if !saved { self.pendingPreferenceWriteAllSucceeded = false }
            if self.pendingPreferenceWriteCount == 0 {
                batchSucceeded = self.pendingPreferenceWriteAllSucceeded
                self.pendingPreferenceWriteAllSucceeded = true
                waitersToNotify = self.pendingPreferenceWriteWaiters
                self.pendingPreferenceWriteWaiters.removeAll()
            }
            self.preferenceWriteStateLock.unlock()
            for waiter in waitersToNotify {
                waiter.timer?.cancel()
                DispatchQueue.main.async { waiter.completion(batchSucceeded) }
            }
            DispatchQueue.main.async { completion(saved) }
        }
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, wait: Bool = true, lockTimeout: TimeInterval? = nil) -> Bool {
        // Synchronous persisted opt-out prevents the other process from creating further snapshots.
        // Turning off also recovers from malformed/corrupt counters.json so the user can persist opt-out (H8-22).
        let saved = transaction(wait: wait, lockTimeout: lockTimeout, recoverMalformedAsDisabled: !enabled) {
            $0.setEnabled(enabled)
            return true
        } == true
        if !enabled {
            taskLock.lock()
            let active = task
            task = nil
            taskLock.unlock()
            active?.cancel()
        }
        if saved {
            let postNotifications = {
                NotificationCenter.default.post(name: Self.settingsChanged, object: nil)
                DistributedNotificationCenter.default().postNotificationName(
                    Self.distributedSettingsChanged,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
            }
            if Thread.isMainThread {
                postNotifications()
            } else {
                DispatchQueue.main.async(execute: postNotifications)
            }
        }
        return saved
    }
    func record(
        source: String,
        seconds: Int,
        views: Int,
        installationID: String,
        now: Date = Date(),
        spans: [UsageTelemetryState.ActivitySpan]? = nil
    ) {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        queue.async {
            self.transaction { state in
                guard state.enabled, state.installationID == installationID else { return }
                let duration: Int
                if let spans, !spans.isEmpty {
                    duration = state.consumeNewlyCoveredSeconds(source: source, spans: spans, at: now)
                } else if seconds > 0 {
                    let endSec = Int64(now.timeIntervalSince1970.rounded(.down))
                    let startSec = endSec - Int64(seconds)
                    duration = state.consumeNewlyCoveredSeconds(
                        source: source,
                        spans: [UsageTelemetryState.ActivitySpan(start: startSec, end: endSec)],
                        at: now
                    )
                } else {
                    duration = 0
                }
                state.record(source: source, version: version, os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", at: now, seconds: duration, views: views)
            }
            if Bundle.main.bundleURL.pathExtension == "appex" {
                self.wakeUploadBroker()
            } else { self.uploadIfDue(now: now) }
        }
    }
    private func wakeUploadBroker() {
        let now = Date()
        guard !brokerPending, now >= nextBrokerWake,
              transaction({ state in
                  state.pruneExpired(at: now)
                  return state.enabled && now >= state.nextAttempt && state.hasPendingUpload(at: now)
              }) == true else { return }
        brokerPending = true; nextBrokerWake = now.addingTimeInterval(60)
        SearchLaunchClient.flushUsage { _ in
            self.queue.async { self.brokerPending = false }
        }
    }
    func flush(now: Date = Date(), completion: @escaping (Bool) -> Void) {
        queue.async { self.uploadIfDue(now: now, completion: completion) }
    }
    func drainQueueForTesting() {
        queue.sync {}
    }
    private func uploadIfDue(now: Date, completion: @escaping (Bool) -> Void = { _ in }) {
        taskLock.lock()
        let hasActiveTask = task != nil
        taskLock.unlock()
        guard !hasActiveTask,
              let result = transaction({ $0.prepare(at: now) }), let upload = result,
              let body = try? JSONEncoder().encode(upload), body.count <= 65536 else {
            completion(false); return
        }
        let finishLock = NSLock()
        var didComplete = false
        let finishOnce: (Bool) -> Void = { ok in
            finishLock.lock()
            let shouldCall = !didComplete
            didComplete = true
            finishLock.unlock()
            if shouldCall { completion(ok) }
        }
        var request = URLRequest(url: URL(string: "https://t.xykong.cc/v\(upload.schema_version)/snapshots")!)
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let createdTask = session.dataTask(with: request)
        streamDelegate.register(task: createdTask) { [weak self] data, response, error in
            guard let self else { finishOnce(false); return }
            self.queue.async {
                self.taskLock.lock()
                if self.task === createdTask { self.task = nil }
                self.taskLock.unlock()
                if error == nil, upload.schema_version == 4,
                   [404, 405, 501].contains(response?.statusCode ?? 0) {
                    self.transaction { $0.markV4Unsupported(upload, at: Date()) }
                    finishOnce(false); return
                }
                guard error == nil, response?.statusCode == 200,
                      let data, let ack = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let accepted = ack["accepted"] as? [String: Int],
                      upload.snapshots.allSatisfy({ accepted[$0.bucket_id] == $0.sequence }) else {
                    finishOnce(false); return
                }
                let persisted = self.transaction { state -> Bool in
                    guard state.enabled, state.installationID == upload.installation_id else { return false }
                    state.acknowledge(upload)
                    state.acknowledgeLifecycle(upload, acknowledgement: ack["lifecycle_ack"] as? [String: Any])
                    if upload.lifecycle != nil && !state.lifecycleAcknowledged { return false }
                    return true
                }
                finishOnce(persisted == true)
            }
        }
        beforeResumeHook?()
        // Perform the final opt-out/identity check and authorize resume under the same cross-process flock
        // used by setEnabled(false). URLSessionDataTask.resume() is non-blocking.
        let authorized = transaction { state -> Bool in
            guard state.enabled, state.installationID == upload.installation_id else { return false }
            self.taskLock.lock()
            guard self.task == nil else {
                self.taskLock.unlock()
                return false
            }
            self.task = createdTask
            self.taskLock.unlock()
            createdTask.resume()
            return true
        } == true
        if !authorized {
            createdTask.cancel()
            finishOnce(false)
        }
    }
}
