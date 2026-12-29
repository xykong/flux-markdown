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

/// Host diagnostic settings history. Serializes disk I/O off the UI thread on `queue`, keeps
/// in-memory mutations and `snapshot()` linearizable under `stateLock` without ever holding
/// `stateLock` across disk I/O (Q11-16 / H11-05), and merges concurrent host instances under a
/// cross-process file lock (Q11-08).
final class SettingsHistoryStore {
    private enum DiskReadOutcome {
        case loaded(SettingsHistorySnapshot)
        case absent
        case unreadable
    }

    private struct SequencedEvent {
        let seq: UInt64
        let event: SettingChange
    }

    private struct SequencedStartup {
        let seq: UInt64
        let startup: DiagnosticStartup
    }

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.xykong.Markdown.SettingsHistory", qos: .utility)
    private let stateLock = NSLock()
    private var state = SettingsHistorySnapshot()
    private var session = UUID()
    private let appVersion: String
    private var mutationSequence: UInt64 = 0
    private var pending: [String: (seq: UInt64, event: SettingChange)] = [:]
    private var uncommittedEvents: [SequencedEvent] = []
    private var uncommittedStartups: [SequencedStartup] = []
    private var uncommittedKnownSettings: [String: (seq: UInt64, value: String)] = [:]
    private var scheduled: DispatchWorkItem?
    private var hasDirtyState = false
    private var inFlightClearCount = 0
    private var clearGeneration: UInt64 = 0
    /// Mutation-sequence ceilings for queued/in-flight Clear requests so pending slider runs split
    /// cleanly across Clear barriers and earlier writes never sweep post-Clear records (Q13-03).
    private var pendingClearBoundaries: [UInt64] = []
    /// Optional test hook invoked on the serial history queue right before atomic disk persistence (Q10-05).
    private var _beforeWriteForTesting: (() -> Void)?
    var beforeWriteForTesting: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _beforeWriteForTesting
        }
        set {
            stateLock.lock()
            _beforeWriteForTesting = newValue
            stateLock.unlock()
        }
    }
    /// Tracks when an existing settings-history file failed to read/decode so routine
    /// startup/setting writes never silently overwrite a temporarily unreadable or future-schema file (H8-23).
    private var unreadableExistingFile = false
    private static let byteLimit = 256 * 1024

    var isUnreadableExistingFile: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return unreadableExistingFile
    }

    private static func readValidatedHistory(
        from fileURL: URL,
        reader: ((URL) throws -> Data)? = nil
    ) -> DiskReadOutcome {
        // Open ONCE via BoundedFileReader enforcing O_NOFOLLOW, regular-file type, and byte cap
        // on the single open descriptor so concurrent growth/swap cannot bypass limits (Q22-48).
        let data: Data
        do {
            data = try (reader?(fileURL) ?? BoundedFileReader.read(fileURL, maxBytes: Self.byteLimit, rejectSymlink: true))
        } catch {
            let ns = error as NSError
            if (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoSuchFile.rawValue)
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT)) {
                return .absent
            }
            return .unreadable
        }
        do {
            var decoded = try JSONDecoder().decode(SettingsHistorySnapshot.self, from: data)
            guard decoded.schemaVersion == 1 else { return .unreadable }
            decoded.events = Array(decoded.events.filter { DiagnosticSettings.defaults[$0.key] != nil }.suffix(200))
            decoded.startups = Array(decoded.startups.suffix(20))
            return .loaded(decoded)
        } catch {
            return .unreadable
        }
    }

    init(
        fileURL: URL,
        appVersion: String = "unknown",
        deferInitialDiskLoad: Bool = false,
        initialDiskReaderForTesting: ((URL) throws -> Data)? = nil,
        onDeferredLoadComplete: (() -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.appVersion = DiagnosticEnvironment.version(appVersion)
        if deferInitialDiskLoad {
            // R45 F-07: Load persisted settings history on the serial history worker queue so
            // cold host startup never performs synchronous file I/O on the main thread, merging
            // any intervening in-memory records/startups cleanly once loaded.
            queue.async { [weak self] in
                guard let self else { return }
                let outcome = Self.readValidatedHistory(from: fileURL, reader: initialDiskReaderForTesting)
                self.stateLock.lock()
                switch outcome {
                case .loaded(let decoded):
                    let interveningKnown = self.uncommittedKnownSettings
                    let interveningEvents = self.uncommittedEvents.map(\.event)
                    let interveningStartups = self.uncommittedStartups.map(\.startup)
                    var merged = decoded
                    for (k, entry) in interveningKnown {
                        merged.knownSettings[k] = entry.value
                    }
                    merged.events.append(contentsOf: interveningEvents)
                    merged.startups.append(contentsOf: interveningStartups)
                    self.state = merged
                    self.unreadableExistingFile = false
                    self.trimBoundsLocked()
                case .absent:
                    self.unreadableExistingFile = false
                case .unreadable:
                    self.state.warning = "history-unavailable-or-incomplete"
                    self.unreadableExistingFile = true
                }
                self.stateLock.unlock()
                if let onDeferredLoadComplete {
                    DispatchQueue.main.async { onDeferredLoadComplete() }
                }
            }
            return
        }
        switch Self.readValidatedHistory(from: fileURL, reader: initialDiskReaderForTesting) {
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
    }

    static func production() -> SettingsHistoryStore? {
        // Tests and extensions never write to the user's history.
        guard Bundle.main.bundleIdentifier == "com.xykong.Markdown" else { return nil }
        let url = SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("settings-history.json")
        return SettingsHistoryStore(
            fileURL: url,
            appVersion: DisplayVersion.text(in: .main) ?? "unknown",
            deferInitialDiskLoad: true
        )
    }

    func record(key: String, oldValue: Any?, newValue: Any?, source: SettingChangeSource,
                oldWasDefault: Bool = false, date: Date = Date()) {
        guard DiagnosticSettings.defaults[key] != nil else { return }
        let old = DiagnosticSettings.value(oldValue, key: key)
        let new = DiagnosticSettings.value(newValue, key: key)
        stateLock.lock()
        recordLocked(key: key, old: old, new: new, source: source, oldWasDefault: oldWasDefault, date: date)
        scheduleWriteLocked()
        stateLock.unlock()
    }

    private func trimBoundsLocked() {
        if state.events.count > 200 {
            state.events.removeFirst(state.events.count - 200)
        }
        if uncommittedEvents.count > 200 {
            uncommittedEvents.removeFirst(uncommittedEvents.count - 200)
        }
        if state.startups.count > 20 {
            state.startups.removeFirst(state.startups.count - 20)
        }
        if uncommittedStartups.count > 20 {
            uncommittedStartups.removeFirst(uncommittedStartups.count - 20)
        }
    }

    private func recordLocked(key: String, old: String, new: String, source: SettingChangeSource,
                              oldWasDefault: Bool, date: Date) {
        mutationSequence &+= 1
        let seq = mutationSequence
        state.knownSettings[key] = new
        uncommittedKnownSettings[key] = (seq, new)
        guard old != new else { return }
        let maxPendingClearBoundary = pendingClearBoundaries.max() ?? 0
        if DiagnosticSettings.sliders.contains(key),
           var entry = pending[key],
           entry.event.source == source,
           entry.seq > maxPendingClearBoundary {
            entry.event.newValue = new
            entry.event.date = date
            pending[key] = (seq, entry.event)
        } else {
            let event = SettingChange(session: session, date: date, appVersion: appVersion, key: key,
                                      oldValue: old, newValue: new, oldWasDefault: oldWasDefault, source: source)
            if DiagnosticSettings.sliders.contains(key) {
                if let earlier = pending.removeValue(forKey: key), earlier.event.oldValue != earlier.event.newValue {
                    state.events.append(earlier.event)
                    uncommittedEvents.append(SequencedEvent(seq: earlier.seq, event: earlier.event))
                }
                pending[key] = (seq, event)
            } else {
                state.events.append(event)
                uncommittedEvents.append(SequencedEvent(seq: seq, event: event))
            }
        }
        trimBoundsLocked()
    }

    func observe(settings: [String: Any]) {
        let safe = DiagnosticSettings.sanitize(settings)
        stateLock.lock()
        if observeLocked(safe) {
            scheduleWriteLocked()
        }
        stateLock.unlock()
    }

    @discardableResult
    private func observeLocked(
        _ settings: [String: String],
        skippingExternalChangeForKeys skippedKeys: Set<String> = []
    ) -> Bool {
        let changed = state.knownSettings != settings
        for key in settings.keys.sorted() {
            if let previous = state.knownSettings[key], previous != settings[key]! {
                if skippedKeys.contains(key) {
                    mutationSequence &+= 1
                    uncommittedKnownSettings[key] = (mutationSequence, settings[key]!)
                } else {
                    recordLocked(key: key, old: previous, new: settings[key]!, source: .externalObserved,
                                 oldWasDefault: false, date: Date())
                }
            } else if state.knownSettings[key] == nil {
                mutationSequence &+= 1
                uncommittedKnownSettings[key] = (mutationSequence, settings[key]!)
            }
        }
        state.knownSettings = settings
        return changed
    }

    func startSession(
        settings: [String: Any],
        environment: [String: String],
        locallyEditedKeys: Set<String> = []
    ) {
        let safe = DiagnosticSettings.sanitize(settings)
        let env = DiagnosticEnvironment.sanitize(environment)
        stateLock.lock()
        observeLocked(safe, skippingExternalChangeForKeys: locallyEditedKeys)
        mutationSequence &+= 1
        let startup = DiagnosticStartup(session: session, date: Date(), environment: env, settings: safe)
        state.startups.append(startup)
        uncommittedStartups.append(SequencedStartup(seq: mutationSequence, startup: startup))
        trimBoundsLocked()
        scheduleWriteLocked()
        stateLock.unlock()
    }

    /// R46 F-12: Records a startup entry when the initial preference read could not produce an
    /// authoritative snapshot, explicitly marking `preferencesState=unavailable` without feeding
    /// temporary defaults into `knownSettings` or emitting fictitious external change events.
    func recordUnavailableStartup(environment: [String: String]) {
        var rawEnv = environment
        rawEnv["preferencesState"] = "unavailable"
        let env = DiagnosticEnvironment.sanitize(rawEnv)
        stateLock.lock()
        mutationSequence &+= 1
        let startup = DiagnosticStartup(session: session, date: Date(), environment: env, settings: [:])
        state.startups.append(startup)
        uncommittedStartups.append(SequencedStartup(seq: mutationSequence, startup: startup))
        trimBoundsLocked()
        scheduleWriteLocked()
        stateLock.unlock()
    }

    /// R51 Host F-01 & R59 Q-F14: Merges asynchronously refreshed environment fields (such as persistent
    /// `AppleLanguages` or explicit `"unavailable"` timeout markers) into the current session's
    /// recorded startup entry with a fresh mutation sequence so updates arriving during or after the
    /// initial flush are durably merged onto disk instead of discarded or overwritten by stale disk reads.
    func updateCurrentSessionStartupEnvironment(_ updates: [String: String]) {
        let safeUpdates = DiagnosticEnvironment.sanitize(updates)
        guard !safeUpdates.isEmpty else { return }
        stateLock.lock()
        var updatedStartup: DiagnosticStartup?
        if let idx = state.startups.lastIndex(where: { $0.session == session }) {
            for (k, v) in safeUpdates {
                state.startups[idx].environment[k] = v
            }
            updatedStartup = state.startups[idx]
        }
        if let uIdx = uncommittedStartups.lastIndex(where: { $0.startup.session == session }) {
            var candidate = uncommittedStartups[uIdx].startup
            for (k, v) in safeUpdates {
                candidate.environment[k] = v
            }
            uncommittedStartups.remove(at: uIdx)
            updatedStartup = candidate
        }
        if let updatedStartup {
            mutationSequence &+= 1
            uncommittedStartups.append(SequencedStartup(seq: mutationSequence, startup: updatedStartup))
            scheduleWriteLocked()
        }
        stateLock.unlock()
    }

    private func scheduleWriteLocked() {
        scheduled?.cancel()
        hasDirtyState = true
        weak var weakWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            if let current = weakWork, self.scheduled === current {
                self.scheduled = nil
            }
            self.stateLock.unlock()
            _ = self.writeOnQueue()
        }
        weakWork = work
        scheduled = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// True when queued or debounced settings-history edits have not yet been written to disk (Q10-11).
    /// Lock-based so querying it never blocks the main thread behind slow disk I/O.
    var hasPendingWrites: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return hasDirtyState || inFlightClearCount > 0
    }

    /// Locked termination predicate distinguishing explicit user-initiated Clear (which MUST wait
    /// even while replacing an unreadable file) from routine automatic writes on an intentionally
    /// preserved unreadable/future-schema file (Q11-07, Q13-19).
    var hasPendingQuitBlockingWrites: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return inFlightClearCount > 0 || (hasDirtyState && !unreadableExistingFile)
    }

    func flush() {
        queue.sync {
            stateLock.lock()
            scheduled?.cancel()
            scheduled = nil
            stateLock.unlock()
            _ = writeOnQueue()
        }
    }

    /// Flushes pending settings history writes off the main thread with an optional bounded
    /// deadline so quit/restart timeouts cover BOTH plist and history writes (Q10-05, H10-19).
    func flushAsync(timeout: TimeInterval? = nil, completion: ((Bool) -> Void)? = nil) {
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchSourceTimer?

        func finish(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            settleLock.unlock()
            activeTimer?.cancel()
            if let completion {
                DispatchQueue.main.async { completion(ok) }
            }
        }

        if let timeout {
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            source.schedule(deadline: .now() + max(0.05, timeout))
            source.setEventHandler { finish(false) }
            settleLock.lock()
            timer = source
            settleLock.unlock()
            source.resume()
        }

        queue.async { [weak self] in
            guard let self else {
                finish(false)
                return
            }
            self.stateLock.lock()
            self.scheduled?.cancel()
            self.scheduled = nil
            self.stateLock.unlock()
            let ok = self.writeOnQueue()
            finish(ok)
        }
    }

    /// Returns a linearizable in-memory snapshot immediately under `stateLock` without waiting on
    /// disk persistence on `queue`, preventing `ErrorFeedback.capture` and UI opening from stalling
    /// on I/O while immediately reflecting preceding `record`/`observe`/`startSession` calls (H5-13, Q11-16, H11-05).
    func snapshot() -> SettingsHistorySnapshot {
        stateLock.lock()
        var copy = state
        if !pending.isEmpty {
            let existingIDs = Set(copy.events.map(\.id))
            for entry in pending.values where entry.event.oldValue != entry.event.newValue && !existingIDs.contains(entry.event.id) {
                copy.events.append(entry.event)
            }
            copy.events.sort { $0.date < $1.date }
        }
        // Apply retention bounds unconditionally even while storage writes are failing (Q12-19).
        if copy.events.count > 200 {
            copy.events = Array(copy.events.suffix(200))
        }
        if copy.startups.count > 20 {
            copy.startups = Array(copy.startups.suffix(20))
        }
        stateLock.unlock()
        return copy
    }

    /// Clears persisted settings history off the main thread without discarding prior in-memory
    /// history, pending events, or the unreadable-file guard until atomic replacement succeeds (H9-38, Q11-06).
    /// Captures a mutation sequence boundary so concurrent local edits made while clearing replay onto
    /// the cleared baseline with their true source instead of being misclassified as external (Q12-20).
    func clearAsync(settings: [String: Any], completion: @escaping (Bool) -> Void) {
        let sanitized = DiagnosticSettings.sanitize(settings)
        stateLock.lock()
        let clearBoundarySeq = mutationSequence
        pendingClearBoundaries.append(clearBoundarySeq)
        inFlightClearCount += 1
        stateLock.unlock()
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let ok = self.clearCandidateOnQueue(sanitizedSettings: sanitized, clearBoundarySeq: clearBoundarySeq)
            self.stateLock.lock()
            self.inFlightClearCount = max(0, self.inFlightClearCount - 1)
            self.stateLock.unlock()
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
        stateLock.lock()
        let clearBoundarySeq = mutationSequence
        pendingClearBoundaries.append(clearBoundarySeq)
        stateLock.unlock()
        return queue.sync {
            clearCandidateOnQueue(sanitizedSettings: sanitized, clearBoundarySeq: clearBoundarySeq)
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
    /// `unreadableExistingFile` intact on failure (Q11-06). Replays any local mutations newer than
    /// `clearBoundarySeq` onto the freshly cleared baseline and reschedules persistence (Q12-20).
    @discardableResult
    private func clearCandidateOnQueue(sanitizedSettings: [String: String], clearBoundarySeq: UInt64) -> Bool {
        stateLock.lock()
        let hook = _beforeWriteForTesting
        stateLock.unlock()

        var candidate = SettingsHistorySnapshot()
        candidate.knownSettings = sanitizedSettings
        do {
            let data = try Self.sanitizeAndEncode(&candidate)
            try DiagnosticHistoryFileLock.withLock(for: fileURL) {
                hook?()
                try PrivateFileWriter.writeAtomic(data, to: fileURL)
            }
            stateLock.lock()
            if let idx = pendingClearBoundaries.firstIndex(of: clearBoundarySeq) {
                pendingClearBoundaries.remove(at: idx)
            }
            scheduled?.cancel()
            scheduled = nil
            clearGeneration &+= 1
            let survivingEvents = uncommittedEvents.filter { $0.seq > clearBoundarySeq }
            let survivingStartups = uncommittedStartups.filter { $0.seq > clearBoundarySeq }
            let survivingPending = pending.filter { $0.value.seq > clearBoundarySeq }
            let survivingKnown = uncommittedKnownSettings.filter { $0.value.seq > clearBoundarySeq }

            var replayed = candidate
            replayed.events = survivingEvents.map(\.event)
            replayed.startups = survivingStartups.map(\.startup)
            for (k, entry) in survivingKnown {
                replayed.knownSettings[k] = entry.value
            }

            pending = survivingPending
            uncommittedEvents = survivingEvents
            uncommittedStartups = survivingStartups
            uncommittedKnownSettings = survivingKnown
            unreadableExistingFile = false
            state = replayed
            trimBoundsLocked()
            let hasPostClearEdits = !(uncommittedEvents.isEmpty && uncommittedStartups.isEmpty && uncommittedKnownSettings.isEmpty && pending.isEmpty)
            if hasPostClearEdits {
                scheduleWriteLocked()
            } else {
                hasDirtyState = false
            }
            stateLock.unlock()
            return true
        } catch {
            stateLock.lock()
            if let idx = pendingClearBoundaries.firstIndex(of: clearBoundarySeq) {
                pendingClearBoundaries.remove(at: idx)
            }
            if hasDirtyState && scheduled == nil {
                scheduleWriteLocked()
            }
            stateLock.unlock()
            return false
        }
    }

    @discardableResult
    private func writeOnQueue() -> Bool {
        stateLock.lock()
        // If a Clear is pending in the queue, commit ONLY mutations at or below the earliest
        // pending Clear boundary so post-Clear edits remain in `uncommitted*` / `pending` for
        // Clear to replay onto the fresh baseline (Q13-03).
        let clearCeiling = pendingClearBoundaries.min()
        // Freeze any eligible non-noop pending slider events into `uncommittedEvents` at write
        // snapshot time so further slider edits during disk I/O allocate a distinct UUID instead
        // of mutating an already-persisting event ID (Q12-08).
        var frozenPending: [String: (seq: UInt64, event: SettingChange)] = [:]
        var retainedPending: [String: (seq: UInt64, event: SettingChange)] = [:]
        for (k, entry) in pending {
            if let clearCeiling, entry.seq > clearCeiling {
                retainedPending[k] = entry
            } else {
                frozenPending[k] = entry
            }
        }
        pending = retainedPending
        for (_, entry) in frozenPending where entry.event.oldValue != entry.event.newValue {
            state.events.append(entry.event)
            uncommittedEvents.append(SequencedEvent(seq: entry.seq, event: entry.event))
        }
        trimBoundsLocked()
        let capturedClearGen = clearGeneration
        let capturedState = state
        let capturedUnreadable = unreadableExistingFile
        let capturedEvents = clearCeiling.map { ceiling in uncommittedEvents.filter { $0.seq <= ceiling } } ?? uncommittedEvents
        let capturedEventIDs = Set(capturedEvents.map(\.event.id))
        let capturedStartups = clearCeiling.map { ceiling in uncommittedStartups.filter { $0.seq <= ceiling } } ?? uncommittedStartups
        let capturedStartupSeqs = Set(capturedStartups.map(\.seq))
        let capturedKnown = clearCeiling.map { ceiling in uncommittedKnownSettings.filter { $0.value.seq <= ceiling } } ?? uncommittedKnownSettings
        let hook = _beforeWriteForTesting
        stateLock.unlock()

        do {
            let localEventsToMerge = capturedEvents.map(\.event)
            let localStartupsToMerge = capturedStartups.map(\.startup)
            let localKnownToMerge = capturedKnown.mapValues(\.value)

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
                    var startupIndexByKey: [String: Int] = [:]
                    for (idx, existing) in merged.startups.enumerated() {
                        startupIndexByKey["\(existing.session.uuidString):\(existing.date.timeIntervalSince1970)"] = idx
                    }
                    for startup in localStartupsToMerge {
                        let key = "\(startup.session.uuidString):\(startup.date.timeIntervalSince1970)"
                        if let existingIdx = startupIndexByKey[key] {
                            // R59 Q-F14: Replace matching session startup entry so late environment
                            // updates (e.g. persistent AppleLanguages) supersede earlier placeholders.
                            merged.startups[existingIdx] = startup
                        } else {
                            startupIndexByKey[key] = merged.startups.count
                            merged.startups.append(startup)
                        }
                    }
                    for (k, v) in localKnownToMerge {
                        merged.knownSettings[k] = v
                    }
                    merged.warning = nil
                case .absent:
                    if capturedUnreadable {
                        // Previously unreadable file was removed externally; start fresh with local additions.
                        merged = SettingsHistorySnapshot()
                        merged.events = localEventsToMerge
                        merged.startups = localStartupsToMerge
                        merged.knownSettings = capturedState.knownSettings
                    } else {
                        merged = capturedState
                    }
                    merged.warning = nil
                case .unreadable:
                    // Preserve unreadable or newer-schema files untouched until explicit Clear (H8-23).
                    return nil
                }

                let data = try Self.sanitizeAndEncode(&merged)
                hook?()
                try PrivateFileWriter.writeAtomic(data, to: fileURL)
                return merged
            }

            stateLock.lock()
            defer { stateLock.unlock() }
            guard clearGeneration == capturedClearGen else {
                return true
            }
            guard var committed = writtenSnapshot else {
                unreadableExistingFile = true
                state.warning = "history-unavailable-or-incomplete"
                return false
            }

            unreadableExistingFile = false
            uncommittedEvents.removeAll { capturedEventIDs.contains($0.event.id) }
            uncommittedStartups.removeAll { capturedStartupSeqs.contains($0.seq) }
            for (k, capturedEntry) in capturedKnown {
                if let liveEntry = uncommittedKnownSettings[k], liveEntry.seq == capturedEntry.seq {
                    uncommittedKnownSettings.removeValue(forKey: k)
                }
            }
            // Preserve any new mutations that arrived while disk I/O was in flight.
            if !uncommittedEvents.isEmpty {
                var seenIDs = Set(committed.events.map(\.id))
                for entry in uncommittedEvents where seenIDs.insert(entry.event.id).inserted {
                    committed.events.append(entry.event)
                }
            }
            if !uncommittedStartups.isEmpty {
                var startupIndexByKey: [String: Int] = [:]
                for (idx, existing) in committed.startups.enumerated() {
                    startupIndexByKey["\(existing.session.uuidString):\(existing.date.timeIntervalSince1970)"] = idx
                }
                for entry in uncommittedStartups {
                    let key = "\(entry.startup.session.uuidString):\(entry.startup.date.timeIntervalSince1970)"
                    if let existingIdx = startupIndexByKey[key] {
                        committed.startups[existingIdx] = entry.startup
                    } else {
                        startupIndexByKey[key] = committed.startups.count
                        committed.startups.append(entry.startup)
                    }
                }
            }
            for (k, entry) in uncommittedKnownSettings {
                committed.knownSettings[k] = entry.value
            }
            state = committed
            trimBoundsLocked()
            hasDirtyState = !(uncommittedEvents.isEmpty && uncommittedStartups.isEmpty && uncommittedKnownSettings.isEmpty && pending.isEmpty)
            return true
        } catch {
            stateLock.lock()
            state.warning = "history-unavailable-or-incomplete"
            stateLock.unlock()
            return false
        }
    }
}

enum DiagnosticEnvironment {
    static let keys: Set<String> = ["appVersion", "appBuild", "macOS", "macOSBuild", "architecture",
                                    "globalLanguages", "applicationLanguages", "preferredLanguages",
                                    "bundleLocalizations", "bundlePreferred", "activeLanguage", "languagePreference",
                                    "applicationLanguagesBeforeBootstrap", "preferencesState"]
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
                if ["none", "unknown", "invalid", "unavailable"].contains(text) { return text }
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

    /// Injectable persistent-domain reader for deterministic testing without touching live cfprefsd.
    static var persistentDomainReaderForTesting: ((String) -> [String: Any]?)?
    /// Injectable bounded timeout for async persistent-domain refreshes.
    static var asyncRefreshTimeoutForTesting: TimeInterval?
    private static let defaultAsyncRefreshTimeout: TimeInterval = 1.5
    private static let domainCacheLock = NSLock()
    private static var cachedDomains: (applicationLanguages: String, globalLanguages: String)?
    private static let domainRefreshAdmission = BoundedProbeAdmission(maxActive: 2, maxStalledTotal: 8)
    private static let domainRefreshQueue = DispatchQueue(
        label: "com.xykong.Markdown.DiagnosticEnvironmentRefresh",
        qos: .utility,
        attributes: .concurrent
    )

    static func resetCachedDomainsForTesting() {
        domainCacheLock.lock()
        cachedDomains = nil
        domainCacheLock.unlock()
    }

    private static func readPersistentDomain(named name: String, defaults: UserDefaults) -> [String: Any]? {
        if let reader = persistentDomainReaderForTesting {
            return reader(name)
        }
        return defaults.persistentDomain(forName: name)
    }

    private static func formatLanguageList(_ strings: [String]?) -> String {
        strings?.prefix(20).joined(separator: ",") ?? "none"
    }

    private static func kernelOSBuild() -> String {
        var buildSize = 0
        sysctlbyname("kern.osversion", nil, &buildSize, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, buildSize))
        let readBuild = sysctlbyname("kern.osversion", &bytes, &buildSize, nil, 0) == 0
        return readBuild ? String(cString: bytes) : "unknown"
    }

    static func applicationLanguages(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String {
        let domain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) }
        return formatLanguageList(domain?["AppleLanguages"] as? [String])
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

    /// Non-blocking main-actor-safe snapshot using only process-local/kernel fields plus any
    /// previously cached persistent-domain values, performing ZERO synchronous `UserDefaults`
    /// persistent-domain reads (R51 Host F-01).
    static func cachedOrFastSnapshot(
        languagePreference: String? = nil,
        bundle: Bundle = .main,
        unavailableFallback: Bool = false
    ) -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        domainCacheLock.lock()
        let cached = cachedDomains
        domainCacheLock.unlock()
        let fallbackValue = unavailableFallback ? "unavailable" : "unknown"
        let resolvedLang = languagePreference ?? "unknown"
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": kernelOSBuild(),
            "architecture": architecture,
            "globalLanguages": cached?.globalLanguages ?? fallbackValue,
            "applicationLanguages": cached?.applicationLanguages ?? fallbackValue,
            "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
            "bundleLocalizations": formatLanguageList(bundle.localizations),
            "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
            "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
            "languagePreference": resolvedLang
        ])
    }

    /// Refreshes persistent-domain environment fields off the main thread under a bounded deadline,
    /// caching the result and delivering explicit `"unavailable"` domain markers if `cfprefsd` or
    /// preference storage stalls past `timeout` (R51 Host F-01).
    static func refreshAsync(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        languagePreference: String? = nil,
        timeout: TimeInterval? = nil,
        completion: @escaping ([String: String]) -> Void
    ) {
        let resolvedLang = languagePreference ?? "unknown"
        let effectiveTimeout = max(0.02, timeout ?? asyncRefreshTimeoutForTesting ?? defaultAsyncRefreshTimeout)
        guard let ticket = domainRefreshAdmission.tryAcquire() else {
            let fallback = cachedOrFastSnapshot(
                languagePreference: resolvedLang,
                bundle: bundle,
                unavailableFallback: true
            )
            DispatchQueue.main.async { completion(fallback) }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timeoutItem: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = timeoutItem
            timeoutItem = nil
            item?.cancel()
            return true
        }
        let work = DispatchWorkItem {
            guard claim() else { return }
            ticket.markTimedOut()
            let fallback = cachedOrFastSnapshot(
                languagePreference: resolvedLang,
                bundle: bundle,
                unavailableFallback: true
            )
            DispatchQueue.main.async { completion(fallback) }
        }
        settleLock.lock()
        timeoutItem = work
        settleLock.unlock()
        domainRefreshQueue.asyncAfter(deadline: .now() + effectiveTimeout, execute: work)

        domainRefreshQueue.async {
            defer { ticket.finishPhysicalWork() }
            let appDomain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) } ?? [:]
            let globalDomain = readPersistentDomain(named: UserDefaults.globalDomain, defaults: defaults) ?? [:]
            let appLanguages = formatLanguageList(appDomain["AppleLanguages"] as? [String])
            let globalLanguages = formatLanguageList(globalDomain["AppleLanguages"] as? [String])
            domainCacheLock.lock()
            cachedDomains = (applicationLanguages: appLanguages, globalLanguages: globalLanguages)
            domainCacheLock.unlock()
            guard claim() else { return }
            let os = ProcessInfo.processInfo.operatingSystemVersion
            #if arch(arm64)
            let architecture = "arm64"
            #else
            let architecture = "x86_64"
            #endif
            let env = sanitize([
                "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
                "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                "macOSBuild": kernelOSBuild(),
                "architecture": architecture,
                "globalLanguages": globalLanguages,
                "applicationLanguages": appLanguages,
                "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
                "bundleLocalizations": formatLanguageList(bundle.localizations),
                "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
                "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
                "languagePreference": resolvedLang
            ])
            DispatchQueue.main.async { completion(env) }
        }
    }

    static func current(defaults: UserDefaults = .standard, bundle: Bundle = .main, languagePreference: String? = nil) -> [String: String] {
        let appDomain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) } ?? [:]
        let globalDomain = readPersistentDomain(named: UserDefaults.globalDomain, defaults: defaults) ?? [:]
        let appLanguages = formatLanguageList(appDomain["AppleLanguages"] as? [String])
        let globalLanguages = formatLanguageList(globalDomain["AppleLanguages"] as? [String])
        domainCacheLock.lock()
        cachedDomains = (applicationLanguages: appLanguages, globalLanguages: globalLanguages)
        domainCacheLock.unlock()
        let os = ProcessInfo.processInfo.operatingSystemVersion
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
            "macOSBuild": kernelOSBuild(),
            "architecture": architecture,
            "globalLanguages": globalLanguages,
            "applicationLanguages": appLanguages,
            "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
            "bundleLocalizations": formatLanguageList(bundle.localizations), "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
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
