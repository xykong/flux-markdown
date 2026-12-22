import Foundation
import CoreFoundation
import Darwin

/// The only settings allowed into diagnostic history. Values are validated both
/// when recording and when exporting (including records loaded from disk).
enum DiagnosticSettings {
    static let defaults: [String: Any] = [
        "preferredAppearanceMode": "system", "uiLanguage": "system",
        "baseFontSize": 14.0, "finderPaneFontSize": 13.0,
        "codeHighlightTheme": "default", "enableMermaid": true,
        "enableKatex": true, "enableEmoji": true, "enableTypst": true,
        "contentsSide": "right", "collapseBlockquotesByDefault": false, "showLineNumbers": false, "showCopyButtons": true,
        "defaultCopyFormat": "rich-text"
    ]
    static let sliders: Set<String> = ["baseFontSize", "finderPaneFontSize"]

    static func usesDefault(_ raw: Any?, key: String) -> Bool {
        guard let raw else { return true }
        guard sliders.contains(key), let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue == 0
    }

    static func effectiveValue(_ raw: Any?, key: String) -> Any? {
        usesDefault(raw, key: key) ? defaults[key] : raw
    }

    static func value(_ raw: Any?, key: String) -> String {
        guard let raw else { return "missing" }
        switch key {
        case "preferredAppearanceMode":
            return enumValue(raw, allowed: ["system", "light", "dark"])
        case "uiLanguage":
            return enumValue(raw, allowed: ["system", "en", "de", "fr", "es", "zh", "zh-Hans", "ar"])
        case "contentsSide":
            return enumValue(raw, allowed: ["left", "right"])
        case "defaultCopyFormat":
            return enumValue(raw, allowed: ["rich-text", "markdown", "plain-text"])
        case "codeHighlightTheme":
            return enumValue(raw, allowed: ["default", "github", "monokai", "atom-one-dark"])
        case "baseFontSize":
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, ErrorIncident.baseFontSizeRange.contains(number.doubleValue) else { return "invalid" }
            return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), number.doubleValue)
        case "finderPaneFontSize":
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, ErrorIncident.finderPaneFontSizeRange.contains(number.doubleValue) else { return "invalid" }
            return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), number.doubleValue)
        default:
            guard defaults[key] != nil, let number = raw as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return "invalid" }
            return number.boolValue ? "true" : "false"
        }
    }

    static func storedValue(_ string: String, key: String) -> String {
        if string == "missing" || string == "invalid" { return string }
        if sliders.contains(key) { return value(Double(string), key: key) }
        if defaults[key] is Bool {
            guard string == "true" || string == "false" else { return "invalid" }
            return string
        }
        return value(string, key: key)
    }

    static func sanitize(_ values: [String: Any]) -> [String: String] {
        values.reduce(into: [:]) { result, entry in
            if defaults[entry.key] != nil { result[entry.key] = value(entry.value, key: entry.key) }
        }
    }

    private static func enumValue(_ value: Any, allowed: Set<String>) -> String {
        guard let string = value as? String, allowed.contains(string) else { return "invalid" }
        return string
    }
}

enum SettingChangeSource: String, Codable {
    case settings, toolbar, migration
    case externalObserved = "external-observed"
}

struct SettingChange: Codable {
    var id = UUID()
    var session: UUID
    var date: Date
    var appVersion: String
    var key: String
    var oldValue: String
    var newValue: String
    var oldWasDefault: Bool
    var source: SettingChangeSource
}

struct DiagnosticStartup: Codable {
    var session: UUID
    var date: Date
    var environment: [String: String]
    var settings: [String: String]
}

struct SettingsHistorySnapshot: Codable {
    var schemaVersion = 1
    var events: [SettingChange] = []
    var startups: [DiagnosticStartup] = []
    var knownSettings: [String: String] = [:]
    var warning: String?
}

/// Cross-process + in-process advisory file lock for diagnostic JSON stores (`SettingsHistoryStore`, `ErrorIncidentStore`) (Q11-08).
private enum DiagnosticHistoryFileLock {
    private static let tableLock = NSLock()
    private static var locksByPath: [String: NSLock] = [:]

    private static func processLock(for path: String) -> NSLock {
        tableLock.lock()
        defer { tableLock.unlock() }
        if let existing = locksByPath[path] { return existing }
        let lock = NSLock()
        locksByPath[path] = lock
        return lock
    }

    static func withLock<T>(for fileURL: URL, _ body: () throws -> T) throws -> T {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let localLock = processLock(for: lockURL.standardizedFileURL.path)
        localLock.lock()
        defer { localLock.unlock() }

        let fd: Int32 = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}

/// Host diagnostic settings history. Serializes disk I/O off the UI thread, publishes an
/// independently locked immutable snapshot so `ErrorFeedback.capture` never blocks on disk writes
/// (Q11-16 / H11-05), and merges concurrent host instances under a cross-process file lock (Q11-08).
final class SettingsHistoryStore {
    private enum DiskReadOutcome {
        case loaded(SettingsHistorySnapshot)
        case absent
        case unreadable
    }

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.xykong.Markdown.SettingsHistory", qos: .utility)
    private var state = SettingsHistorySnapshot()
    private var session = UUID()
    private let appVersion: String
    private var pending: [String: SettingChange] = [:]
    private var uncommittedEvents: [SettingChange] = []
    private var uncommittedStartups: [DiagnosticStartup] = []
    private var uncommittedKnownSettings: [String: String] = [:]
    private var scheduled: DispatchWorkItem?
    private let pendingLock = NSLock()
    private var queuedMutationCount = 0
    private var hasDirtyState = false
    private var unreadableFlag = false
    /// Independently locked snapshot so `snapshot()` never calls `queue.sync` behind slow disk writes (Q11-16, H11-05).
    private let snapshotLock = NSLock()
    private var publishedSnapshot = SettingsHistorySnapshot()
    /// Optional test hook invoked on the serial history queue right before atomic disk persistence (Q10-05).
    var beforeWriteForTesting: (() -> Void)?
    /// Tracks when an existing settings-history file failed to read/decode so routine
    /// startup/setting writes never silently overwrite a temporarily unreadable or future-schema file (H8-23).
    private var unreadableExistingFile = false {
        didSet {
            pendingLock.lock()
            unreadableFlag = unreadableExistingFile
            pendingLock.unlock()
        }
    }
    private static let byteLimit = 256 * 1024

    var isUnreadableExistingFile: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return unreadableFlag
    }

    private static func readValidatedHistory(from fileURL: URL) -> DiskReadOutcome {
        var st = stat()
        let exists = fileURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !exists {
            return errno == ENOENT ? .absent : .unreadable
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= Self.byteLimit else {
            return .unreadable
        }
        do {
            let data = try Data(contentsOf: fileURL)
            guard data.count <= Self.byteLimit else { return .unreadable }
            var decoded = try JSONDecoder().decode(SettingsHistorySnapshot.self, from: data)
            guard decoded.schemaVersion == 1 else { return .unreadable }
            decoded.events = Array(decoded.events.filter { DiagnosticSettings.defaults[$0.key] != nil }.suffix(200))
            decoded.startups = Array(decoded.startups.suffix(20))
            return .loaded(decoded)
        } catch {
            return .unreadable
        }
    }

    private func publishSnapshotLocked() {
        var copy = state
        if !pending.isEmpty {
            let existingIDs = Set(copy.events.map(\.id))
            for event in pending.values where event.oldValue != event.newValue && !existingIDs.contains(event.id) {
                copy.events.append(event)
            }
            copy.events.sort { $0.date < $1.date }
            copy.events = Array(copy.events.suffix(200))
        }
        snapshotLock.lock()
        publishedSnapshot = copy
        snapshotLock.unlock()
    }

    init(fileURL: URL, appVersion: String = "unknown") {
        self.fileURL = fileURL
        self.appVersion = DiagnosticEnvironment.version(appVersion)
        switch Self.readValidatedHistory(from: fileURL) {
        case .loaded(let decoded):
            state = decoded
            unreadableExistingFile = false
        case .absent:
            state = SettingsHistorySnapshot()
            unreadableExistingFile = false
        case .unreadable:
            state = SettingsHistorySnapshot()
            state.warning = "history-unavailable-or-incomplete"
            unreadableExistingFile = true
        }
        // Swift `didSet` does not fire during `init`; synchronize the lock-guarded mirror explicitly (Q11-06, Q11-07).
        unreadableFlag = unreadableExistingFile
        publishSnapshotLocked()
    }

    static func production() -> SettingsHistoryStore? {
        // Tests and extensions never write to the user's history.
        guard Bundle.main.bundleIdentifier == "com.xykong.Markdown" else { return nil }
        let url = SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("settings-history.json")
        return SettingsHistoryStore(fileURL: url, appVersion: DisplayVersion.text(in: .main) ?? "unknown")
    }

    func record(key: String, oldValue: Any?, newValue: Any?, source: SettingChangeSource,
                oldWasDefault: Bool = false, date: Date = Date()) {
        guard DiagnosticSettings.defaults[key] != nil else { return }
        let old = DiagnosticSettings.value(oldValue, key: key)
        let new = DiagnosticSettings.value(newValue, key: key)
        pendingLock.lock()
        queuedMutationCount += 1
        pendingLock.unlock()
        queue.async {
            self.recordUnsafe(key: key, old: old, new: new, source: source,
                              oldWasDefault: oldWasDefault, date: date)
            self.publishSnapshotLocked()
            self.scheduleWrite()
            self.pendingLock.lock()
            self.queuedMutationCount = max(0, self.queuedMutationCount - 1)
            self.pendingLock.unlock()
        }
    }

    private func recordUnsafe(key: String, old: String, new: String, source: SettingChangeSource,
                              oldWasDefault: Bool, date: Date) {
        state.knownSettings[key] = new
        uncommittedKnownSettings[key] = new
        guard old != new else { return }
        if DiagnosticSettings.sliders.contains(key), var event = pending[key], event.source == source {
            event.newValue = new
            event.date = date
            pending[key] = event
        } else {
            let event = SettingChange(session: session, date: date, appVersion: appVersion, key: key,
                                      oldValue: old, newValue: new, oldWasDefault: oldWasDefault, source: source)
            if DiagnosticSettings.sliders.contains(key) {
                if let earlier = pending.removeValue(forKey: key), earlier.oldValue != earlier.newValue {
                    state.events.append(earlier)
                    uncommittedEvents.append(earlier)
                }
                pending[key] = event
            } else {
                state.events.append(event)
                uncommittedEvents.append(event)
            }
        }
    }

    func observe(settings: [String: Any]) {
        let safe = DiagnosticSettings.sanitize(settings)
        pendingLock.lock()
        queuedMutationCount += 1
        pendingLock.unlock()
        queue.async {
            if self.observeUnsafe(safe) {
                self.publishSnapshotLocked()
                self.scheduleWrite()
            }
            self.pendingLock.lock()
            self.queuedMutationCount = max(0, self.queuedMutationCount - 1)
            self.pendingLock.unlock()
        }
    }

    @discardableResult
    private func observeUnsafe(_ settings: [String: String]) -> Bool {
        let changed = state.knownSettings != settings
        for key in settings.keys.sorted() {
            if let previous = state.knownSettings[key], previous != settings[key]! {
                recordUnsafe(key: key, old: previous, new: settings[key]!, source: .externalObserved,
                             oldWasDefault: false, date: Date())
            } else if state.knownSettings[key] == nil {
                uncommittedKnownSettings[key] = settings[key]!
            }
        }
        state.knownSettings = settings
        return changed
    }

    func startSession(settings: [String: Any], environment: [String: String]) {
        let safe = DiagnosticSettings.sanitize(settings)
        let env = DiagnosticEnvironment.sanitize(environment)
        pendingLock.lock()
        queuedMutationCount += 1
        pendingLock.unlock()
        queue.async {
            self.observeUnsafe(safe)
            let startup = DiagnosticStartup(session: self.session, date: Date(),
                                            environment: env, settings: safe)
            self.state.startups.append(startup)
            self.uncommittedStartups.append(startup)
            self.publishSnapshotLocked()
            self.scheduleWrite()
            self.pendingLock.lock()
            self.queuedMutationCount = max(0, self.queuedMutationCount - 1)
            self.pendingLock.unlock()
        }
    }

    private func scheduleWrite() {
        scheduled?.cancel()
        pendingLock.lock()
        hasDirtyState = true
        pendingLock.unlock()
        weak var weakWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let current = weakWork, self.scheduled === current {
                self.scheduled = nil
            }
            _ = self.writeUnsafe()
        }
        weakWork = work
        scheduled = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// True when queued or debounced settings-history edits have not yet been written to disk (Q10-11).
    /// Lock-based so querying it never blocks the main thread behind slow disk I/O.
    var hasPendingWrites: Bool {
        pendingLock.lock()
        let pendingNow = queuedMutationCount > 0 || hasDirtyState
        pendingLock.unlock()
        return pendingNow
    }

    func flush() {
        queue.sync {
            scheduled?.cancel()
            scheduled = nil
            writeUnsafe()
        }
    }

    /// Flushes pending settings history writes off the main thread with an optional bounded
    /// deadline so quit/restart timeouts cover BOTH plist and history writes (Q10-05, H10-19).
    func flushAsync(timeout: TimeInterval? = nil, completion: ((Bool) -> Void)? = nil) {
        let stateLock = NSLock()
        var settled = false
        var timer: DispatchSourceTimer?

        func finish(_ ok: Bool) {
            stateLock.lock()
            guard !settled else { stateLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            stateLock.unlock()
            activeTimer?.cancel()
            if let completion {
                DispatchQueue.main.async { completion(ok) }
            }
        }

        if let timeout {
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            source.schedule(deadline: .now() + max(0.05, timeout))
            source.setEventHandler { finish(false) }
            stateLock.lock()
            timer = source
            stateLock.unlock()
            source.resume()
        }

        queue.async { [weak self] in
            guard let self else {
                finish(false)
                return
            }
            self.scheduled?.cancel()
            self.scheduled = nil
            let ok = self.writeUnsafe()
            finish(ok)
        }
    }

    /// Returns a consistent in-memory snapshot immediately without waiting on disk persistence
    /// on `queue`, preventing `ErrorFeedback.capture` and UI opening from stalling on I/O (H5-13, Q11-16, H11-05).
    func snapshot() -> SettingsHistorySnapshot {
        snapshotLock.lock()
        let copy = publishedSnapshot
        snapshotLock.unlock()
        return copy
    }

    /// Clears persisted settings history off the main thread without discarding prior in-memory
    /// history, pending events, or the unreadable-file guard until atomic replacement succeeds (H9-38, Q11-06).
    func clearAsync(settings: [String: Any], completion: @escaping (Bool) -> Void) {
        let sanitized = DiagnosticSettings.sanitize(settings)
        pendingLock.lock()
        queuedMutationCount += 1
        pendingLock.unlock()
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let ok = self.clearCandidateUnsafe(sanitizedSettings: sanitized)
            self.pendingLock.lock()
            self.queuedMutationCount = max(0, self.queuedMutationCount - 1)
            self.pendingLock.unlock()
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Waits synchronously for all already-enqueued writes on the private history queue to finish (B11-35).
    func waitForQueueDrainForTesting() {
        queue.sync {}
    }

    @discardableResult
    func clear(settings: [String: Any]) -> Bool {
        let sanitized = DiagnosticSettings.sanitize(settings)
        return queue.sync {
            clearCandidateUnsafe(sanitizedSettings: sanitized)
        }
    }

    private static func sanitizeAndEncode(_ snapshot: inout SettingsHistorySnapshot) throws -> Data {
        snapshot.events.sort { $0.date < $1.date }
        snapshot.events = Array(snapshot.events.suffix(200))
        snapshot.startups.sort { $0.date < $1.date }
        snapshot.startups = Array(snapshot.startups.suffix(20))
        snapshot.knownSettings = snapshot.knownSettings.filter { DiagnosticSettings.defaults[$0.key] != nil }
        for key in snapshot.knownSettings.keys {
            snapshot.knownSettings[key] = DiagnosticSettings.storedValue(snapshot.knownSettings[key]!, key: key)
        }
        for index in snapshot.events.indices {
            let key = snapshot.events[index].key
            snapshot.events[index].oldValue = DiagnosticSettings.storedValue(snapshot.events[index].oldValue, key: key)
            snapshot.events[index].newValue = DiagnosticSettings.storedValue(snapshot.events[index].newValue, key: key)
            snapshot.events[index].appVersion = DiagnosticEnvironment.version(snapshot.events[index].appVersion)
        }
        for index in snapshot.startups.indices {
            snapshot.startups[index].environment = DiagnosticEnvironment.sanitize(snapshot.startups[index].environment)
            snapshot.startups[index].settings = snapshot.startups[index].settings.filter { DiagnosticSettings.defaults[$0.key] != nil }
            for key in snapshot.startups[index].settings.keys {
                snapshot.startups[index].settings[key] = DiagnosticSettings.storedValue(snapshot.startups[index].settings[key]!, key: key)
            }
        }
        if snapshot.warning != nil { snapshot.warning = "history-unavailable-or-incomplete" }
        let encoder = JSONEncoder()
        var data = try encoder.encode(snapshot)
        while data.count > Self.byteLimit, !snapshot.events.isEmpty || !snapshot.startups.isEmpty {
            if let event = snapshot.events.first, let startup = snapshot.startups.first {
                if event.date <= startup.date { snapshot.events.removeFirst() } else { snapshot.startups.removeFirst() }
            } else if !snapshot.events.isEmpty { snapshot.events.removeFirst() } else { snapshot.startups.removeFirst() }
            data = try encoder.encode(snapshot)
        }
        return data
    }

    /// Writes a separate reset candidate under the cross-process file lock and publishes cleared state
    /// ONLY if replacement succeeds, keeping prior state, `pending` events, scheduled write, and
    /// `unreadableExistingFile` intact on failure (Q11-06).
    @discardableResult
    private func clearCandidateUnsafe(sanitizedSettings: [String: String]) -> Bool {
        var candidate = SettingsHistorySnapshot()
        candidate.knownSettings = sanitizedSettings
        do {
            let data = try Self.sanitizeAndEncode(&candidate)
            try DiagnosticHistoryFileLock.withLock(for: fileURL) {
                beforeWriteForTesting?()
                try PrivateFileWriter.writeAtomic(data, to: fileURL)
            }
            scheduled?.cancel()
            scheduled = nil
            pending = [:]
            uncommittedEvents.removeAll()
            uncommittedStartups.removeAll()
            uncommittedKnownSettings.removeAll()
            unreadableExistingFile = false
            state = candidate
            pendingLock.lock()
            hasDirtyState = false
            pendingLock.unlock()
            publishSnapshotLocked()
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func writeUnsafe() -> Bool {
        do {
            let flushedPendingEvents = pending.values.filter { $0.oldValue != $0.newValue }
            let localEventsToMerge = uncommittedEvents + flushedPendingEvents
            let localStartupsToMerge = uncommittedStartups
            let localKnownToMerge = uncommittedKnownSettings

            let writtenSnapshot: SettingsHistorySnapshot? = try DiagnosticHistoryFileLock.withLock(for: fileURL) {
                var merged: SettingsHistorySnapshot
                switch Self.readValidatedHistory(from: fileURL) {
                case .loaded(let diskSnapshot):
                    // Merge ONLY this instance's uncommitted additions onto the latest disk snapshot
                    // so concurrent host instances never clobber one another or resurrect cleared history (Q11-08).
                    merged = diskSnapshot
                    var seenEventIDs = Set(merged.events.map(\.id))
                    for event in localEventsToMerge where seenEventIDs.insert(event.id).inserted {
                        merged.events.append(event)
                    }
                    var seenStartups = Set(merged.startups.map { "\($0.session.uuidString):\($0.date.timeIntervalSince1970)" })
                    for startup in localStartupsToMerge {
                        let key = "\(startup.session.uuidString):\(startup.date.timeIntervalSince1970)"
                        if seenStartups.insert(key).inserted {
                            merged.startups.append(startup)
                        }
                    }
                    for (k, v) in localKnownToMerge {
                        merged.knownSettings[k] = v
                    }
                    merged.warning = nil
                case .absent:
                    if unreadableExistingFile {
                        // Previously unreadable file was removed externally; start fresh with local additions.
                        merged = SettingsHistorySnapshot()
                        merged.events = localEventsToMerge
                        merged.startups = localStartupsToMerge
                        merged.knownSettings = state.knownSettings
                    } else {
                        merged = state
                        var seenEventIDs = Set(merged.events.map(\.id))
                        for event in flushedPendingEvents where seenEventIDs.insert(event.id).inserted {
                            merged.events.append(event)
                        }
                    }
                    merged.warning = nil
                case .unreadable:
                    // Preserve unreadable or newer-schema files untouched until explicit Clear (H8-23).
                    return nil
                }

                let data = try Self.sanitizeAndEncode(&merged)
                beforeWriteForTesting?()
                try PrivateFileWriter.writeAtomic(data, to: fileURL)
                return merged
            }

            guard let committed = writtenSnapshot else {
                unreadableExistingFile = true
                state.warning = "history-unavailable-or-incomplete"
                publishSnapshotLocked()
                return false
            }

            unreadableExistingFile = false
            state = committed
            pending = [:]
            uncommittedEvents.removeAll()
            uncommittedStartups.removeAll()
            uncommittedKnownSettings.removeAll()
            if scheduled == nil && pending.isEmpty {
                pendingLock.lock()
                hasDirtyState = false
                pendingLock.unlock()
            }
            publishSnapshotLocked()
            return true
        } catch {
            state.warning = "history-unavailable-or-incomplete"
            publishSnapshotLocked()
            return false
        }
    }
}

enum DiagnosticEnvironment {
    static let keys: Set<String> = ["appVersion", "appBuild", "macOS", "macOSBuild", "architecture",
                                    "globalLanguages", "applicationLanguages", "preferredLanguages",
                                    "bundleLocalizations", "bundlePreferred", "activeLanguage", "languagePreference",
                                    "applicationLanguagesBeforeBootstrap"]
    static func token(_ string: String) -> String {
        guard !string.isEmpty, string.utf8.count <= 128,
              string.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.").contains($0) }) else { return "invalid" }
        return string
    }
    static func version(_ value: String) -> String {
        sanitize(["appVersion": value])["appVersion"] ?? "invalid"
    }

    static func sanitize(_ values: [String: String]) -> [String: String] {
        values.reduce(into: [:]) { result, pair in
            guard keys.contains(pair.key) else { return }
            let tokens = pair.value.split(separator: ",", omittingEmptySubsequences: false)
            guard tokens.count <= 20 else { result[pair.key] = "invalid"; return }
            result[pair.key] = tokens.map { item in
                let text = String(item)
                let safe = token(text)
                guard safe != "invalid" else { return "invalid" }
                if ["none", "unknown", "invalid"].contains(text) { return text }
                let pattern: String
                switch pair.key {
                case "appVersion": pattern = #"^\d+(\.\d+){1,3}(-dev-[0-9-]+)?$"#
                case "appBuild": pattern = #"^\d+$"#
                case "macOS": pattern = #"^\d+\.\d+\.\d+$"#
                case "macOSBuild": pattern = #"^\d+[A-Z]\d+[a-z]?$"#
                case "architecture": return ["arm64", "x86_64"].contains(text) ? text : "invalid"
                case "languagePreference": return DiagnosticSettings.value(text, key: "uiLanguage")
                default:
                    if text == "Base" || text == "bundle-default" { return text }
                    pattern = #"^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$"#
                }
                return text.range(of: pattern, options: .regularExpression) != nil ? text : "invalid"
            }.joined(separator: ",")
        }
    }

    static func applicationLanguages(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String {
        let domain = bundle.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) }
        return (domain?["AppleLanguages"] as? [String])?.prefix(20).joined(separator: ",") ?? "none"
    }

    /// Injectable fallback language provider used only when a caller does not explicitly pass
    /// `languagePreference`. Uses a non-migrating read-only snapshot by default so CLI/diagnostic
    /// paths never create Application Support directories or mutate preferences (B5-35, B7-33).
    static var defaultLanguageProvider: () -> String = { AppearancePreference.readOnlyUILanguage() }

    /// Pure in-memory environment snapshot with ZERO disk preference reads so CLI timeout
    /// reporting can never stall on a blocked shared-preferences file (H8-09).
    static func fastInMemorySnapshot(languagePreference: String = "unknown", bundle: Bundle = .main) -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": "unknown",
            "architecture": architecture,
            "languagePreference": languagePreference,
            "activeLanguage": LocalizationManager.activeLanguage ?? "unknown",
        ])
    }

    static func current(defaults: UserDefaults = .standard, bundle: Bundle = .main, languagePreference: String? = nil) -> [String: String] {
        func list(_ strings: [String]?) -> String { strings?.prefix(20).joined(separator: ",") ?? "none" }
        let appDomain = bundle.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var buildSize = 0
        sysctlbyname("kern.osversion", nil, &buildSize, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, buildSize))
        let readBuild = sysctlbyname("kern.osversion", &bytes, &buildSize, nil, 0) == 0
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let resolvedLang = languagePreference ?? defaultLanguageProvider()
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": readBuild ? String(cString: bytes) : "unknown", "architecture": architecture,
            "globalLanguages": list(defaults.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]),
            "applicationLanguages": list(appDomain["AppleLanguages"] as? [String]),
            "preferredLanguages": list(Locale.preferredLanguages),
            "bundleLocalizations": list(bundle.localizations), "bundlePreferred": list(bundle.preferredLocalizations),
            "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
            "languagePreference": resolvedLang
        ])
    }
}

enum FeedbackReport {
    static func markdown(settings: [String: Any], environment: [String: String], history: SettingsHistorySnapshot,
                         date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        func section(_ title: String, _ values: [String: String]) -> [String] {
            ["", "## \(title)"] + values.keys.sorted().map { "- \($0): \(values[$0]!)" }
        }
        var lines = ["# FluxMarkdown diagnostics", "Schema: 1", "Generated: \(formatter.string(from: date))"]
        lines += section("Environment", DiagnosticEnvironment.sanitize(environment))
        lines += section("Current settings", DiagnosticSettings.sanitize(settings))
        if history.warning != nil { lines += ["", "History unavailable or incomplete."] }
        lines += ["", "## Settings changes (newest first)", "Source external-observed means the writer and actual write time are unknown."]
        for event in history.events.suffix(200).reversed() where DiagnosticSettings.defaults[event.key] != nil {
            let old = DiagnosticSettings.storedValue(event.oldValue, key: event.key)
            let new = DiagnosticSettings.storedValue(event.newValue, key: event.key)
            lines.append("- \(formatter.string(from: event.date)) | \(event.key): \(old) → \(new) | \(event.source.rawValue) | old-default=\(event.oldWasDefault) | app=\(DiagnosticEnvironment.version(event.appVersion)) | session=\(event.session.uuidString)")
        }
        if history.events.isEmpty { lines.append("No recorded setting changes. History starts with this version; earlier actions cannot be recovered.") }
        lines += ["", "## Recent startups (newest first)"]
        for startup in history.startups.suffix(20).reversed() {
            let env = DiagnosticEnvironment.sanitize(startup.environment)
            let safeSettings = startup.settings.filter { DiagnosticSettings.defaults[$0.key] != nil }
            let detail = env.keys.sorted().map { "\($0)=\(env[$0]!)" }.joined(separator: "; ")
            let preferences = safeSettings.keys.sorted().map { "\($0)=\(DiagnosticSettings.storedValue(safeSettings[$0]!, key: $0))" }.joined(separator: "; ")
            lines.append("- \(formatter.string(from: startup.date)) | \(detail) | \(preferences)")
        }
        return lines.joined(separator: "\n")
    }
}

struct FeedbackIssueLink {
    let url: URL
    let omitted: Bool
    static let feature = URL(string: "https://github.com/xykong/flux-markdown/issues/new?template=feature_request.yml")!

    private static func splitIncidentHeader(_ description: String) -> (header: String?, rest: String) {
        let lines = description.components(separatedBy: "\n")
        guard let first = lines.first,
              first.hasPrefix("Incident: "),
              UUID(uuidString: String(first.dropFirst("Incident: ".count)).trimmingCharacters(in: .whitespaces)) != nil else {
            return (nil, description)
        }
        return (first, lines.dropFirst().joined(separator: "\n"))
    }

    static func bug(version: String, report: String?, description: String = "") -> FeedbackIssueLink {
        let budget = 6000
        func url(description desc: String, diagnostics: String?) -> URL {
            var components = URLComponents(string: "https://github.com/xykong/flux-markdown/issues/new")!
            var queryItems = [URLQueryItem(name: "template", value: "bug_report.yml"),
                              URLQueryItem(name: "app-version", value: DiagnosticEnvironment.version(version))]
            if !desc.isEmpty { queryItems.append(URLQueryItem(name: "description", value: desc)) }
            if let diagnostics { queryItems.append(URLQueryItem(name: "diagnostics", value: diagnostics)) }
            ErrorIncident.applyFormQueryItems(queryItems, to: &components)
            return components.url!
        }

        if url(description: description, diagnostics: nil).absoluteString.utf8.count > budget {
            // Preserve the immutable Incident header line and shorten only the user description within budget.
            let (header, rest) = splitIncidentHeader(description)
            let prefix = (header.map { $0 + "\n" } ?? "")
                + "[Description truncated; full report available via Copy or Save.]\n"
            let chars = Array(rest)
            var lower = 0
            var upper = chars.count
            var best: URL?
            while lower <= upper {
                let count = (lower + upper) / 2
                let candidateDesc = prefix + String(chars.prefix(count))
                let candidate = url(description: candidateDesc, diagnostics: nil)
                if candidate.absoluteString.utf8.count <= budget {
                    best = candidate
                    lower = count + 1
                } else {
                    upper = count - 1
                }
            }
            if let best { return FeedbackIssueLink(url: best, omitted: true) }
            if let header {
                let headerOnly = url(description: header, diagnostics: nil)
                if headerOnly.absoluteString.utf8.count <= budget {
                    return FeedbackIssueLink(url: headerOnly, omitted: true)
                }
            }
            return FeedbackIssueLink(url: url(description: "", diagnostics: nil), omitted: true)
        }

        guard let report else { return FeedbackIssueLink(url: url(description: description, diagnostics: nil), omitted: false) }
        if url(description: description, diagnostics: report).absoluteString.utf8.count <= budget {
            return FeedbackIssueLink(url: url(description: description, diagnostics: report), omitted: false)
        }
        let lines = report.components(separatedBy: "\n")
        var lower = 0
        var upper = lines.count
        var best: URL?
        while lower <= upper {
            let count = (lower + upper) / 2
            let short = lines.prefix(count).joined(separator: "\n") + "\n[Diagnostic lines omitted: \(lines.count - count). Full report available via Copy or Save.]"
            let candidate = url(description: description, diagnostics: short)
            if candidate.absoluteString.utf8.count <= budget {
                best = candidate
                lower = count + 1
            } else {
                upper = count - 1
            }
        }
        if let best { return FeedbackIssueLink(url: best, omitted: true) }
        return FeedbackIssueLink(url: url(description: description, diagnostics: nil), omitted: true)
    }
}
