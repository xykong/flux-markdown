import Darwin
import Foundation

/// Bounded local error-incident history store (<= 100 entries, <= 64 KiB on disk).
final class ErrorIncidentStore {
    private static let maxEntries = 100
    private static let maxBytes = 65_536

    private let fileURL: URL?
    private let lock = NSLock()
    private let clearQueue = DispatchQueue(label: "com.xykong.Markdown.ErrorIncidentClear", qos: .utility)
    private var entries: [ErrorIncident] = []
    private var pendingUnpersisted: [ErrorIncident] = []
    private var _unavailable = false
    private var pendingClears = 0

    var unavailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _unavailable
    }

    var incidents: [ErrorIncident] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var hasPendingClear: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingClears > 0
    }

    private enum DiskRead {
        case loaded([ErrorIncident])
        case absent
        case unreadable
    }

    private static func readFromDisk(_ url: URL) -> DiskRead {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? BoundedFileReader.read(url, maxBytes: Self.maxBytes, rejectSymlink: true),
              let decoded = try? JSONDecoder().decode([ErrorIncident].self, from: data) else {
            return .unreadable
        }
        return .loaded(Array(decoded.filter(\.isValid).suffix(Self.maxEntries)))
    }

    private static func withFileLock<T>(near url: URL, _ body: () -> T) -> T {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = dir.appendingPathComponent(url.lastPathComponent + ".lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { Darwin.close(fd) }
        _ = flock(fd, LOCK_EX)
        defer { _ = flock(fd, LOCK_UN) }
        return body()
    }

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL {
            switch Self.readFromDisk(fileURL) {
            case .loaded(let list):
                entries = list
                _unavailable = false
            case .absent:
                _unavailable = false
            case .unreadable:
                _unavailable = true
            }
        }
    }

    func record(_ incident: ErrorIncident) {
        guard incident.isValid else { return }
        lock.lock()
        entries.append(incident)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        let target = fileURL
        guard let target else {
            lock.unlock()
            return
        }
        pendingUnpersisted.append(incident)
        let pendingBatch = pendingUnpersisted
        lock.unlock()

        let mergedResult: (list: [ErrorIncident], ok: Bool) = Self.withFileLock(near: target) {
            let disk = Self.readFromDisk(target)
            switch disk {
            case .unreadable:
                // Never overwrite a temporarily unreadable existing history file.
                return ([], false)
            case .absent:
                let ok = self.persist(pendingBatch, to: target)
                return (pendingBatch, ok)
            case .loaded(let onDisk):
                var merged = onDisk
                var seen = Set(onDisk.map(\.id))
                for item in pendingBatch where !seen.contains(item.id) {
                    merged.append(item)
                    seen.insert(item.id)
                }
                if merged.count > Self.maxEntries {
                    merged.removeFirst(merged.count - Self.maxEntries)
                }
                let ok = self.persist(merged, to: target)
                return (merged, ok)
            }
        }

        lock.lock()
        if mergedResult.ok {
            entries = mergedResult.list
            pendingUnpersisted.removeAll()
            _unavailable = false
        } else {
            _unavailable = true
        }
        lock.unlock()
    }

    func relatedSteps(scope: UUID, limit: Int = 12) -> [IncidentStep] {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { $0.scope == scope }.suffix(limit).map {
            IncidentStep(kind: $0.kind, phase: $0.phase, date: $0.date)
        }
    }

    @discardableResult
    func clear() -> Bool {
        lock.lock()
        let previous = entries
        let previousPending = pendingUnpersisted
        entries = []
        pendingUnpersisted = []
        let target = fileURL
        lock.unlock()
        guard let target else { return true }
        let ok = Self.withFileLock(near: target) {
            self.persist([], to: target)
        }
        if ok {
            lock.lock()
            _unavailable = false
            lock.unlock()
            return true
        }
        lock.lock()
        entries = previous
        pendingUnpersisted = previousPending
        _unavailable = true
        lock.unlock()
        return false
    }

    func clearAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        lock.lock()
        pendingClears += 1
        lock.unlock()
        clearQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let ok = self.clear()
            self.lock.lock()
            self.pendingClears = max(0, self.pendingClears - 1)
            self.lock.unlock()
            DispatchQueue.main.async { completion(ok) }
        }
    }

    func waitForPendingClearsAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        clearQueue.async {
            DispatchQueue.main.async { completion(true) }
        }
    }

    private func persist(_ list: [ErrorIncident], to url: URL) -> Bool {
        var trimmed = Array(list.suffix(Self.maxEntries))
        let encoder = JSONEncoder()
        while true {
            guard let data = try? encoder.encode(trimmed) else { return false }
            if data.count <= Self.maxBytes || trimmed.isEmpty {
                do {
                    try PrivateFileWriter.writeAtomic(data, to: url)
                    return true
                } catch {
                    return false
                }
            }
            trimmed.removeFirst()
        }
    }
}
