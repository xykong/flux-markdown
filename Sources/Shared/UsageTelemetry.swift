import Foundation
import Darwin
import os.log

private final class TelemetryRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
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
    private let queue = DispatchQueue(label: "com.xykong.Markdown.telemetry", qos: .utility)
    private let directory: URL
    private let session: URLSession
    private let redirectBlocker = TelemetryRedirectBlocker()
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
        session = URLSession(configuration: config, delegate: redirectBlocker, delegateQueue: nil)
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

    /// Marks disclosure immediately in memory and persists asynchronously off the main thread.
    func markDisclosed() {
        cacheLock.lock()
        cachedSnapshot?.disclosed = true
        cacheLock.unlock()
        queue.async {
            self.transaction { $0.disclosed = true }
        }
    }

    @discardableResult
    func transaction<T>(wait: Bool = true, _ action: (inout UsageTelemetryState) -> T) -> T? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let descriptor = Darwin.open(directory.appendingPathComponent("state.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return nil }
            defer { Darwin.close(descriptor) }
            guard flock(descriptor, wait ? LOCK_EX : (LOCK_EX | LOCK_NB)) == 0 else { return nil }
            defer { flock(descriptor, LOCK_UN) }
            let file = directory.appendingPathComponent("counters.json")
            var state: UsageTelemetryState
            let existed = FileManager.default.fileExists(atPath: file.path)
            if existed {
                let data = try BoundedFileReader.read(file, maxBytes: 1024 * 1024)
                state = try JSONDecoder().decode(UsageTelemetryState.self, from: data)
            } else { state = UsageTelemetryState() }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let before = try encoder.encode(state)
            let result = action(&state)
            let after = try encoder.encode(state)
            if before != after || !existed {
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
    var enabled: Bool { readSnapshot()?.enabled ?? false }
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        // Synchronous persisted opt-out prevents the other process from creating further snapshots.
        let saved = transaction { $0.setEnabled(enabled); return true } == true
        if !enabled {
            taskLock.lock()
            let active = task
            task = nil
            taskLock.unlock()
            active?.cancel()
        }
        if saved { NotificationCenter.default.post(name: Self.settingsChanged, object: nil) }
        return saved
    }
    func record(source: String, seconds: Int, views: Int, installationID: String, now: Date = Date()) {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        queue.async {
            self.transaction { state in
                guard state.enabled, state.installationID == installationID else { return }
                let previous = state.activityEnd[source] ?? now.addingTimeInterval(-Double(seconds))
                let duration = max(0, min(seconds, Int(now.timeIntervalSince(previous).rounded())))
                if seconds > 0 { state.activityEnd[source] = max(previous, now) }
                state.record(source: source, version: version, os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", at: now, seconds: duration, views: views)
            }
            if Bundle.main.bundleURL.pathExtension == "appex" {
                self.wakeUploadBroker()
            } else { self.uploadIfDue(now: Date()) }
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
        var createdTask: URLSessionDataTask?
        createdTask = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { finishOnce(false); return }
            self.queue.async {
                self.taskLock.lock()
                if self.task === createdTask { self.task = nil }
                self.taskLock.unlock()
                if error == nil, upload.schema_version == 4,
                   [404, 405, 501].contains((response as? HTTPURLResponse)?.statusCode ?? 0) {
                    self.transaction { $0.markV4Unsupported(upload, at: Date()) }
                    finishOnce(false); return
                }
                guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200,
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
            createdTask?.resume()
            return true
        } == true
        if !authorized {
            createdTask?.cancel()
            finishOnce(false)
        }
    }
}
