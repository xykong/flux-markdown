import Foundation
import Cocoa
import os.log

enum LaunchDocumentRestoration {
    static let preferenceKey = "reopenDocumentsOnLaunch"
    static let defaultEnabled = true
    private static let cacheLock = NSLock()
    private static var cachedEnabledValue: Bool?
    private static let ioQueue = DispatchQueue(label: "com.xykong.Markdown.LaunchRestorationPref", qos: .utility)
    static var enabledReaderForTesting: ((UserDefaults) -> Bool)?

    static func isEnabled(in store: UserDefaults) -> Bool {
        let value = enabledReaderForTesting?(store) ?? (store.object(forKey: preferenceKey) as? Bool ?? defaultEnabled)
        cacheLock.lock()
        cachedEnabledValue = value
        cacheLock.unlock()
        return value
    }

    static var cachedEnabled: Bool? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedEnabledValue
    }

    static var cachedEnabledOrDefault: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedEnabledValue ?? defaultEnabled
    }

    static func resetCacheForTesting() {
        cacheLock.lock()
        cachedEnabledValue = nil
        cacheLock.unlock()
    }

    static func setCachedEnabledForTesting(_ value: Bool?) {
        cacheLock.lock()
        cachedEnabledValue = value
        cacheLock.unlock()
    }

    static func hydrateAsync(
        in store: UserDefaults,
        timeout: TimeInterval = 0.25,
        completion: ((Bool) -> Void)? = nil
    ) {
        readEnabledAsync(in: store, timeout: timeout) { value in
            completion?(value)
        }
    }

    /// Reads `reopenDocumentsOnLaunch` off the main thread under a bounded deadline so host
    /// launch and restoration callbacks never block UI startup on stalled `UserDefaults` (R54 Q-04).
    static func readEnabledAsync(
        in store: UserDefaults,
        timeout: TimeInterval = 0.25,
        fallback: Bool? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = watchdog
            watchdog = nil
            item?.cancel()
            return true
        }
        let fallbackValue = fallback ?? cachedEnabledOrDefault
        let timer = DispatchWorkItem {
            guard claim() else { return }
            DispatchQueue.main.async { completion(fallbackValue) }
        }
        settleLock.lock()
        watchdog = timer
        settleLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)

        ioQueue.async {
            let value = isEnabled(in: store)
            guard claim() else { return }
            DispatchQueue.main.async { completion(value) }
        }
    }
}

/// Manages persistence of the last opened file for restoration after updates.
public class UpdateRestorationManager {
    public static let shared = UpdateRestorationManager()

    private enum CachedSlot<T> {
        case uncached
        case absent
        case value(T)
    }

    private let lastOpenedFileKey = "lastOpenedFilePath"
    private let pendingUpdateKey = "pendingUpdate"
    private let store: UserDefaults
    private let lock = NSLock()
    private var restorationGeneration: UInt64 = 0
    private var cachedLastOpenedPath: CachedSlot<String> = .uncached
    private var cachedPendingUpdate: CachedSlot<Bool> = .uncached
    private var cachedRestorationEnabled: Bool = LaunchDocumentRestoration.defaultEnabled
    private var persistenceSequence: UInt64 = 0
    private let pendingIOQueue = DispatchQueue(label: "com.xykong.Markdown.UpdateRestoration", qos: .utility)
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "UpdateRestoration")

    /// Optional test seams for off-main persistence synchronization and bounded Sparkle handoff (R53 Q-01).
    var persistenceSynchronizeForTesting: (() -> Bool)?
    var handoffCommitTimeoutForTesting: TimeInterval?
    var restorationPrefCheckTimeoutForTesting: TimeInterval?

    private func verifyRestorationEnabledAsync(
        expectedGeneration: UInt64,
        fallback: Bool? = nil,
        action: @escaping () -> Void
    ) {
        let fb: Bool = {
            if let fallback { return fallback }
            lock.lock()
            defer { lock.unlock() }
            return cachedRestorationEnabled
        }()
        let timeout = restorationPrefCheckTimeoutForTesting ?? 0.25
        LaunchDocumentRestoration.readEnabledAsync(in: self.store, timeout: timeout, fallback: fb) { [weak self] enabled in
            guard let self else { return }
            self.lock.lock()
            self.cachedRestorationEnabled = enabled
            let stillCurrent = (self.restorationGeneration == expectedGeneration)
            self.lock.unlock()
            guard stillCurrent, enabled else { return }
            action()
        }
    }

    init(store: UserDefaults = .standard) {
        // Main-app-only storage — no need for cross-process sharing.
        self.store = store
    }

    private func enqueuePersistenceLocked(
        pathUpdate: CachedSlot<String>?,
        pendingUpdate: CachedSlot<Bool>?,
        synchronizeAfterWrite: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) {
        persistenceSequence &+= 1
        let capturedSeq = persistenceSequence
        let customSync = persistenceSynchronizeForTesting
        pendingIOQueue.async { [weak self] in
            guard let self else {
                completion?(false)
                return
            }
            // Write ONLY the fields requested by this operation (preserving logical ordering across
            // the serial `pendingIOQueue`) without holding `lock` across UserDefaults / cfprefsd I/O.
            if let pathUpdate {
                switch pathUpdate {
                case .value(let path):
                    self.store.set(path, forKey: self.lastOpenedFileKey)
                case .absent:
                    self.store.removeObject(forKey: self.lastOpenedFileKey)
                case .uncached:
                    break
                }
            }
            if let pendingUpdate {
                switch pendingUpdate {
                case .value(let pending):
                    if pending {
                        self.store.set(true, forKey: self.pendingUpdateKey)
                    } else {
                        self.store.removeObject(forKey: self.pendingUpdateKey)
                    }
                case .absent:
                    self.store.removeObject(forKey: self.pendingUpdateKey)
                case .uncached:
                    break
                }
            }
            let synced: Bool
            if synchronizeAfterWrite {
                // Skip redundant intermediate synchronize() if a newer write is already queued
                // unless the caller requested an explicit completion outcome.
                let isLatest: Bool = {
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    return self.persistenceSequence == capturedSeq
                }()
                if isLatest || completion != nil {
                    synced = customSync?() ?? self.store.synchronize()
                } else {
                    synced = true
                }
            } else {
                synced = true
            }
            completion?(synced)
        }
    }

    public func saveLastOpenedFile(url: URL) {
        lock.lock()
        restorationGeneration &+= 1
        cachedLastOpenedPath = .value(url.path)
        enqueuePersistenceLocked(pathUpdate: .value(url.path), pendingUpdate: nil)
        lock.unlock()
    }

    /// Updates the persisted restoration target when a mounted document scene's URL changes
    /// (rename A -> B or untitled first save nil -> B) atomically under `lock` without letting an
    /// unrelated or stale background rename overwrite a newer active restoration choice (H8-33, Q22-50, R53 Q-01).
    func handleMountedDocumentURLChange(
        from oldURL: URL?,
        to newURL: URL?,
        isActiveWindow: Bool
    ) {
        guard let newURL, newURL.isFileURL else { return }
        lock.lock()
        if isActiveWindow {
            restorationGeneration &+= 1
            cachedLastOpenedPath = .value(newURL.path)
            enqueuePersistenceLocked(pathUpdate: .value(newURL.path), pendingUpdate: nil)
            lock.unlock()
            return
        }
        guard let oldURL else {
            lock.unlock()
            return
        }
        switch cachedLastOpenedPath {
        case .value(let currentPath):
            if currentPath == oldURL.path {
                restorationGeneration &+= 1
                cachedLastOpenedPath = .value(newURL.path)
                enqueuePersistenceLocked(pathUpdate: .value(newURL.path), pendingUpdate: nil)
            }
            lock.unlock()
        case .absent:
            lock.unlock()
        case .uncached:
            let expectedGen = restorationGeneration
            let customSync = persistenceSynchronizeForTesting
            lock.unlock()
            pendingIOQueue.async { [weak self] in
                guard let self else { return }
                let stored = self.store.string(forKey: self.lastOpenedFileKey)
                self.lock.lock()
                guard self.restorationGeneration == expectedGen,
                      case .uncached = self.cachedLastOpenedPath else {
                    self.lock.unlock()
                    return
                }
                guard stored == oldURL.path else {
                    self.cachedLastOpenedPath = stored.map { .value($0) } ?? .absent
                    self.lock.unlock()
                    return
                }
                self.restorationGeneration &+= 1
                self.cachedLastOpenedPath = .value(newURL.path)
                self.lock.unlock()
                self.store.set(newURL.path, forKey: self.lastOpenedFileKey)
                _ = customSync?() ?? self.store.synchronize()
            }
        }
    }

    private func currentLastOpenedPath() -> String? {
        lock.lock()
        let cached = cachedLastOpenedPath
        lock.unlock()
        switch cached {
        case .value(let path):
            return path
        case .absent:
            return nil
        case .uncached:
            return store.string(forKey: lastOpenedFileKey)
        }
    }

    public func getLastOpenedFile() -> URL? {
        guard let path = currentLastOpenedPath() else { return nil }
        guard FileManager.default.fileExists(atPath: path) else {
            clearLastOpenedFile(ifMatchingPath: path)
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    public func clearLastOpenedFile() {
        // Explicit target clear invalidates any pending delayed restoration attempt (Q9-25).
        lock.lock()
        restorationGeneration &+= 1
        cachedLastOpenedPath = .absent
        enqueuePersistenceLocked(pathUpdate: .absent, pendingUpdate: nil)
        lock.unlock()
        detachAvailabilityProbeWaiters(matchingPath: nil)
    }

    /// Clears the persisted last-opened file ONLY if it still matches `expectedPath`,
    /// advancing the generation on explicit user cancellation/override while keeping
    /// internal failure recovery cleanup separate (`clearStoredPathWithoutInvalidatingGeneration`).
    /// R59 Q-F15: Never read `UserDefaults` synchronously while holding `lock` on the calling thread;
    /// check uncached stores asynchronously on `pendingIOQueue` under generation guards.
    func clearLastOpenedFile(ifMatchingPath expectedPath: String) {
        lock.lock()
        switch cachedLastOpenedPath {
        case .value(let current):
            guard current == expectedPath else {
                lock.unlock()
                return
            }
            restorationGeneration &+= 1
            cachedLastOpenedPath = .absent
            enqueuePersistenceLocked(pathUpdate: .absent, pendingUpdate: nil)
            lock.unlock()
            detachAvailabilityProbeWaiters(matchingPath: expectedPath)
        case .absent:
            lock.unlock()
        case .uncached:
            let expectedGen = restorationGeneration
            lock.unlock()
            pendingIOQueue.async { [weak self] in
                guard let self else { return }
                let stored = self.store.string(forKey: self.lastOpenedFileKey)
                self.lock.lock()
                guard self.restorationGeneration == expectedGen,
                      case .uncached = self.cachedLastOpenedPath else {
                    self.lock.unlock()
                    return
                }
                guard stored == expectedPath else {
                    self.cachedLastOpenedPath = stored.map { .value($0) } ?? .absent
                    self.lock.unlock()
                    return
                }
                self.restorationGeneration &+= 1
                self.cachedLastOpenedPath = .absent
                self.enqueuePersistenceLocked(pathUpdate: .absent, pendingUpdate: nil)
                self.lock.unlock()
                self.detachAvailabilityProbeWaiters(matchingPath: expectedPath)
            }
        }
    }

    private func clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath expectedPath: String) {
        lock.lock()
        switch cachedLastOpenedPath {
        case .value(let current):
            if current == expectedPath {
                cachedLastOpenedPath = .absent
                enqueuePersistenceLocked(pathUpdate: .absent, pendingUpdate: nil)
            }
            lock.unlock()
        case .absent:
            lock.unlock()
        case .uncached:
            let expectedGen = restorationGeneration
            lock.unlock()
            pendingIOQueue.async { [weak self] in
                guard let self else { return }
                let stored = self.store.string(forKey: self.lastOpenedFileKey)
                self.lock.lock()
                guard self.restorationGeneration == expectedGen,
                      case .uncached = self.cachedLastOpenedPath else {
                    self.lock.unlock()
                    return
                }
                if stored == expectedPath {
                    self.cachedLastOpenedPath = .absent
                    self.enqueuePersistenceLocked(pathUpdate: .absent, pendingUpdate: nil)
                } else {
                    self.cachedLastOpenedPath = stored.map { .value($0) } ?? .absent
                }
                self.lock.unlock()
            }
        }
    }

    public func markUpdatePending() {
        lock.lock()
        cachedPendingUpdate = .value(true)
        enqueuePersistenceLocked(pathUpdate: nil, pendingUpdate: .value(true))
        lock.unlock()
    }

    public func isUpdatePending() -> Bool {
        lock.lock()
        let cached = cachedPendingUpdate
        lock.unlock()
        switch cached {
        case .value(let pending):
            return pending
        case .absent:
            return false
        case .uncached:
            return store.bool(forKey: pendingUpdateKey)
        }
    }

    public func clearUpdatePending() {
        lock.lock()
        cachedPendingUpdate = .value(false)
        enqueuePersistenceLocked(pathUpdate: nil, pendingUpdate: .absent)
        lock.unlock()
    }

    /// Commits the `(lastOpenedFilePath, pendingUpdate)` pair as ONE logically ordered off-main
    /// operation on `pendingIOQueue` under a bounded deadline for Sparkle install handoff,
    /// returning `true` only when persistence completes within `timeout` (R53 Q-01).
    @discardableResult
    func commitUpdateHandoff(activeURL: URL?, timeout: TimeInterval? = nil) -> Bool {
        let boundedTimeout = max(0.05, timeout ?? handoffCommitTimeoutForTesting ?? 0.5)
        let done = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var succeeded = false

        lock.lock()
        restorationGeneration &+= 1
        let pathSlot: CachedSlot<String>
        let pendingSlot: CachedSlot<Bool>
        if let activeURL, activeURL.isFileURL {
            pathSlot = .value(activeURL.path)
            pendingSlot = .value(true)
            cachedLastOpenedPath = pathSlot
            cachedPendingUpdate = pendingSlot
        } else {
            pathSlot = .absent
            pendingSlot = .absent
            cachedLastOpenedPath = .absent
            cachedPendingUpdate = .value(false)
        }
        enqueuePersistenceLocked(pathUpdate: pathSlot, pendingUpdate: pendingSlot) { ok in
            resultLock.lock()
            succeeded = ok
            resultLock.unlock()
            done.signal()
        }
        lock.unlock()

        if activeURL == nil {
            detachAvailabilityProbeWaiters(matchingPath: nil)
        }

        let waitResult = done.wait(timeout: .now() + boundedTimeout)
        if waitResult != .success {
            os_log("Timed out committing update restoration handoff within %{public}.2fs", log: Self.logger, type: .error, boundedTimeout)
            return false
        }
        resultLock.lock()
        defer { resultLock.unlock() }
        return succeeded
    }

    /// Bounded off-main clear of `pendingUpdate` for Sparkle cancellation/pre-handoff aborts (R53 Q-01).
    @discardableResult
    func clearUpdatePendingBounded(timeout: TimeInterval? = nil) -> Bool {
        let boundedTimeout = max(0.05, timeout ?? handoffCommitTimeoutForTesting ?? 0.25)
        let done = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var succeeded = false

        lock.lock()
        cachedPendingUpdate = .value(false)
        enqueuePersistenceLocked(pathUpdate: nil, pendingUpdate: .absent) { ok in
            resultLock.lock()
            succeeded = ok
            resultLock.unlock()
            done.signal()
        }
        lock.unlock()

        guard done.wait(timeout: .now() + boundedTimeout) == .success else { return false }
        resultLock.lock()
        defer { resultLock.unlock() }
        return succeeded
    }

    internal func waitForPendingPersistenceForTesting(timeout: TimeInterval = 2.0) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        pendingIOQueue.async { sem.signal() }
        return sem.wait(timeout: .now() + timeout) == .success
    }

    /// Consume the update marker even if the user opted out or the file is gone.
    func takePendingRestoration() -> URL? {
        guard isUpdatePending() else { return nil }
        clearUpdatePending()
        guard LaunchDocumentRestoration.isEnabled(in: store) else { return nil }
        return getLastOpenedFile()
    }

    private func isGenerationCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return restorationGeneration == expected
    }

    /// Restore the last opened file on app startup after an update without blocking the main thread
    /// and without clearing a newer document opened before restoration completes.
    public func restoreLastOpenedFile() {
        restoreLastOpenedFile(controller: NSDocumentController.shared, delay: 0.5)
    }

    /// Optional test hook intercepting unavailable-file restoration recovery without blocking on a modal alert (H7-18).
    var unavailablePresenterForTesting: ((ErrorIncident, URL, _ retry: @escaping () -> Void, _ chooseAnother: @escaping () -> Void, _ dismiss: @escaping () -> Void) -> Void)?
    /// Optional test hooks for bounded error-preserving metadata probes during post-update restoration (Q22-49).
    enum AvailabilityProbeResult: Equatable {
        case available
        case missing
        case failed(NSError)
    }
    var availabilityProbeForTesting: ((URL) -> AvailabilityProbeResult)?
    var availabilityProbeTimeoutForTesting: TimeInterval?
    var restorationFailurePresenterForTesting: ((ErrorIncident, URL) -> Void)?
    /// Bounded physical probe concurrency cap for post-update availability checks (Q27-09).
    var maxPhysicalAvailabilityProbesForTesting: Int?
    private let defaultMaxPhysicalAvailabilityProbes = 4

    private final class ActivePhysicalAvailabilityProbe {
        let path: String
        var waiterToken: UInt64?
        var waiterDeadline: DispatchWorkItem?
        var waiterHandler: ((AvailabilityProbeResult) -> Void)?

        init(path: String) {
            self.path = path
        }
    }

    private let probeStateLock = NSLock()
    private var activePhysicalAvailabilityProbes: [ActivePhysicalAvailabilityProbe] = []
    private var availabilityWaiterCounter: UInt64 = 0

    var activePhysicalAvailabilityProbeCountForTesting: Int {
        probeStateLock.lock()
        defer { probeStateLock.unlock() }
        return activePhysicalAvailabilityProbes.count
    }

    private func detachAvailabilityProbeWaiters(matchingPath path: String?) {
        probeStateLock.lock()
        for probe in activePhysicalAvailabilityProbes where path == nil || probe.path == path {
            probe.waiterDeadline?.cancel()
            probe.waiterDeadline = nil
            probe.waiterToken = nil
            probe.waiterHandler = nil
        }
        probeStateLock.unlock()
    }

    private static let probeIOQueue = DispatchQueue(
        label: "com.xykong.Markdown.UpdateRestoration.Probe",
        qos: .utility,
        attributes: .concurrent
    )

    private static func defaultAvailabilityProbe(at fileURL: URL) -> AvailabilityProbeResult {
        var st = stat()
        let rc = fileURL.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return stat(p, &st)
        }
        if rc == 0 {
            return .available
        }
        let err = errno
        if err == ENOENT || err == ENOTDIR {
            return .missing
        }
        if err == EACCES || err == EPERM {
            return .failed(CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: fileURL]) as NSError)
        }
        return .failed(NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSURLErrorKey: fileURL]))
    }

    private func attemptRestoreUnavailableTarget(
        path: String,
        generation: UInt64,
        controller: DocumentOpening
    ) {
        let fileURL = URL(fileURLWithPath: path)
        let probe = availabilityProbeForTesting ?? Self.defaultAvailabilityProbe
        let timeout = max(0.05, availabilityProbeTimeoutForTesting ?? 5.0)
        let settleLock = NSLock()
        var settled = false

        func settleOnce(_ result: AvailabilityProbeResult) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            settleLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isGenerationCurrent(generation) else { return }
                self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                    guard let self, self.isGenerationCurrent(generation) else { return }
                    switch result {
                    case .missing:
                        // Keep the saved path intact when a removable/network volume is temporarily absent
                        // and present nonblocking retry / choose-another recovery (H7-18, Q22-49).
                        let missingError = CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: fileURL])
                        DocumentOpenSupport.captureOpenFailureAsync(missingError, for: fileURL) { [weak self] incident in
                            guard let self else { return }
                            self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                                guard let self else { return }
                                let retry: () -> Void = { [weak self] in
                                    guard let self, self.isGenerationCurrent(generation) else { return }
                                    self.attemptRestoreUnavailableTarget(path: path, generation: generation, controller: controller)
                                }
                                let chooseAnother: () -> Void = { [weak self] in
                                    self?.clearLastOpenedFile(ifMatchingPath: path)
                                    controller.openDocument(nil)
                                }
                                let dismiss: () -> Void = { [weak self] in
                                    self?.clearLastOpenedFile(ifMatchingPath: path)
                                }
                                if let hook = self.unavailablePresenterForTesting {
                                    hook(incident, fileURL, retry, chooseAnother, dismiss)
                                } else {
                                    self.presentUnavailableRecoveryAlert(
                                        incident: incident,
                                        retry: retry,
                                        chooseAnother: chooseAnother,
                                        dismiss: dismiss
                                    )
                                }
                            }
                        }

                    case .failed(let probeError):
                        // Preserve permission denials, timeouts, and I/O errors instead of misreporting them
                        // as a missing file, while keeping retry available on transient timeouts (Q22-49).
                        let isTimeout = (probeError.domain == NSPOSIXErrorDomain && probeError.code == Int(ETIMEDOUT))
                        if !isTimeout {
                            self.clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath: path)
                        }
                        DocumentOpenSupport.captureOpenFailureAsync(probeError, for: fileURL) { [weak self] incident in
                            guard let self else { return }
                            self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                                guard let self else { return }
                                if isTimeout {
                                    let retry: () -> Void = { [weak self] in
                                        guard let self, self.isGenerationCurrent(generation) else { return }
                                        self.attemptRestoreUnavailableTarget(path: path, generation: generation, controller: controller)
                                    }
                                    let chooseAnother: () -> Void = { [weak self] in
                                        self?.clearLastOpenedFile(ifMatchingPath: path)
                                        controller.openDocument(nil)
                                    }
                                    let dismiss: () -> Void = { [weak self] in
                                        self?.clearLastOpenedFile(ifMatchingPath: path)
                                    }
                                    if let hook = self.unavailablePresenterForTesting {
                                        hook(incident, fileURL, retry, chooseAnother, dismiss)
                                    } else {
                                        self.presentUnavailableRecoveryAlert(
                                            incident: incident,
                                            retry: retry,
                                            chooseAnother: chooseAnother,
                                            dismiss: dismiss
                                        )
                                    }
                                } else {
                                    self.presentRestorationFailureIfCurrent(
                                        incident: incident,
                                        targetURL: fileURL,
                                        generation: generation,
                                        controller: controller
                                    )
                                }
                            }
                        }

                    case .available:
                        DocumentOpenSupport.resolveForOpeningAsync(fileURL) { [weak self] result in
                            guard let self else { return }
                            self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                                guard let self else { return }
                                switch result {
                                case .failure(let error):
                                    let nsError = error as NSError
                                    let isTimeout = (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ETIMEDOUT))
                                    if isTimeout {
                                        // Q29-16: Route second-step resolution timeouts through the same
                                        // generation-checked unavailable-target recovery as probe timeouts,
                                        // retaining the saved path until explicit abandonment.
                                        os_log("Timed out resolving the previous document after the update", log: Self.logger, type: .error)
                                        DocumentOpenSupport.captureOpenFailureAsync(error, for: fileURL) { [weak self] incident in
                                            guard let self else { return }
                                            self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                                                guard let self else { return }
                                                let retry: () -> Void = { [weak self] in
                                                    guard let self, self.isGenerationCurrent(generation) else { return }
                                                    self.attemptRestoreUnavailableTarget(path: path, generation: generation, controller: controller)
                                                }
                                                let chooseAnother: () -> Void = { [weak self] in
                                                    self?.clearLastOpenedFile(ifMatchingPath: path)
                                                    controller.openDocument(nil)
                                                }
                                                let dismiss: () -> Void = { [weak self] in
                                                    self?.clearLastOpenedFile(ifMatchingPath: path)
                                                }
                                                if let hook = self.unavailablePresenterForTesting {
                                                    hook(incident, fileURL, retry, chooseAnother, dismiss)
                                                } else {
                                                    self.presentUnavailableRecoveryAlert(
                                                        incident: incident,
                                                        retry: retry,
                                                        chooseAnother: chooseAnother,
                                                        dismiss: dismiss
                                                    )
                                                }
                                            }
                                        }
                                    } else {
                                        os_log("Could not resolve the previous document after the update", log: Self.logger, type: .error)
                                        self.clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath: path)
                                        DocumentOpenSupport.captureOpenFailureAsync(error, for: fileURL) { [weak self] incident in
                                            self?.presentRestorationFailureIfCurrent(
                                                incident: incident,
                                                targetURL: fileURL,
                                                generation: generation,
                                                controller: controller
                                            )
                                        }
                                    }
                                case .success(let resolvedURL):
                                    controller.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                                        DispatchQueue.main.async { [weak self] in
                                            guard let self else { return }
                                            self.verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
                                                guard let self else { return }
                                                if let error {
                                                    os_log("Could not reopen the previous document after the update", log: Self.logger, type: .error)
                                                    self.clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath: path)
                                                    DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { [weak self] incident in
                                                        self?.presentRestorationFailureIfCurrent(
                                                            incident: incident,
                                                            targetURL: resolvedURL,
                                                            generation: generation,
                                                            controller: controller
                                                        )
                                                    }
                                                } else {
                                                    os_log("Reopened the previous document after the update", log: Self.logger, type: .info)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Coalesce physical availability probes per path and enforce a bounded global cap so
        // repeated retries against a stalled volume attach to the still-running physical call
        // instead of spawning extra blocked threads; release capacity ONLY when the call returns (Q27-09).
        let maxCap = max(1, maxPhysicalAvailabilityProbesForTesting ?? defaultMaxPhysicalAvailabilityProbes)
        var shouldStartPhysicalProbe = false
        var activeProbe: ActivePhysicalAvailabilityProbe?
        var waiterToken: UInt64 = 0
        var rejectedByCap = false

        probeStateLock.lock()
        if let existing = activePhysicalAvailabilityProbes.first(where: { $0.path == path }) {
            // Re-attach the new retry waiter to the existing physical probe (cancelling any stale waiter).
            existing.waiterDeadline?.cancel()
            availabilityWaiterCounter &+= 1
            waiterToken = availabilityWaiterCounter
            existing.waiterToken = waiterToken
            existing.waiterHandler = settleOnce
            activeProbe = existing
        } else if activePhysicalAvailabilityProbes.count >= maxCap {
            rejectedByCap = true
        } else {
            let created = ActivePhysicalAvailabilityProbe(path: path)
            availabilityWaiterCounter &+= 1
            waiterToken = availabilityWaiterCounter
            created.waiterToken = waiterToken
            created.waiterHandler = settleOnce
            activePhysicalAvailabilityProbes.append(created)
            activeProbe = created
            shouldStartPhysicalProbe = true
        }
        probeStateLock.unlock()

        if rejectedByCap {
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT), userInfo: [NSURLErrorKey: fileURL])
            settleOnce(.failed(timeoutErr))
            return
        }

        guard let boundProbe = activeProbe else { return }
        let capturedWaiterToken = waiterToken
        let timeoutWork = DispatchWorkItem { [weak self, weak boundProbe] in
            guard let self, let boundProbe else { return }
            self.probeStateLock.lock()
            let handler: ((AvailabilityProbeResult) -> Void)?
            if boundProbe.waiterToken == capturedWaiterToken {
                handler = boundProbe.waiterHandler
                boundProbe.waiterToken = nil
                boundProbe.waiterDeadline = nil
                boundProbe.waiterHandler = nil
            } else {
                handler = nil
            }
            self.probeStateLock.unlock()
            if let handler {
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT), userInfo: [NSURLErrorKey: fileURL])
                handler(.failed(timeoutErr))
            }
        }
        probeStateLock.lock()
        if boundProbe.waiterToken == capturedWaiterToken {
            boundProbe.waiterDeadline = timeoutWork
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
        }
        probeStateLock.unlock()

        if shouldStartPhysicalProbe {
            Self.probeIOQueue.async { [weak self, weak boundProbe] in
                let result = probe(fileURL)
                guard let self, let boundProbe else { return }
                self.probeStateLock.lock()
                boundProbe.waiterDeadline?.cancel()
                boundProbe.waiterDeadline = nil
                let handler = boundProbe.waiterHandler
                boundProbe.waiterToken = nil
                boundProbe.waiterHandler = nil
                self.activePhysicalAvailabilityProbes.removeAll { $0 === boundProbe }
                self.probeStateLock.unlock()
                handler?(result)
            }
        }
    }

    /// Re-verifies generation ownership and restoration preference AFTER async error classification
    /// so an obsolete post-update open error can never appear over a newly opened document (Q8-15, H8-31).
    private func presentRestorationFailureIfCurrent(
        incident: ErrorIncident,
        targetURL: URL,
        generation: UInt64,
        controller: DocumentOpening
    ) {
        verifyRestorationEnabledAsync(expectedGeneration: generation) { [weak self] in
            guard let self, self.isGenerationCurrent(generation) else { return }
            if let hook = self.restorationFailurePresenterForTesting {
                hook(incident, targetURL)
                return
            }
            let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: targetURL) {
                controller.openDocument(nil)
            }
            ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
        }
    }

    private func presentUnavailableRecoveryAlert(
        incident: ErrorIncident,
        retry: @escaping () -> Void,
        chooseAnother: @escaping () -> Void,
        dismiss: @escaping () -> Void
    ) {
        let draft = ErrorFeedback.cachedDraft(for: incident.id) ?? IncidentDraft(incident)
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text(incident.displayTitle)
        alert.informativeText = ErrorFeedback.text("The previous document is currently unavailable. Reconnect its drive and try again, or choose another file.")
        alert.addButton(withTitle: ErrorFeedback.text("Try Again"))
        alert.addButton(withTitle: ErrorFeedback.text("Choose Another File…"))
        alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
        alert.addButton(withTitle: ErrorFeedback.text("Close"))
        alert.accessoryView = IncidentFeedbackControls(draft: draft)
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            retry()
        case .alertSecondButtonReturn:
            chooseAnother()
        case .alertThirdButtonReturn:
            ErrorFeedback.report(draft, failure: { failedDraft in
                ErrorFeedback.showDraft(failedDraft, failed: true)
            })
        default:
            dismiss()
        }
    }

    /// Optional test hooks for bounded off-main pending-marker consumption during GUI launch (R52 Host F-03).
    enum PendingConsumptionOutcome: Equatable {
        case notPending
        case timedOut
        case syncFailed
        case skipped
        case scheduled(String)
    }
    var pendingConsumptionTimeoutForTesting: TimeInterval?
    var pendingSynchronizeForTesting: (() -> Bool)?
    /// Optional test seam for the post-removal durability sync (R53 Q-02).
    var pendingPostRemovalSynchronizeForTesting: (() -> Bool)?
    /// Optional test seam for the durable marker-restoration sync on failure or timeout (R56 P2-02).
    var pendingRestoreSynchronizeForTesting: (() -> Bool)?
    var pendingConsumptionOutcomeForTesting: ((PendingConsumptionOutcome) -> Void)?

    private func consumePendingRestorationSnapshotAsync(
        expectedGeneration: UInt64,
        completion: @escaping (PendingConsumptionOutcome) -> Void
    ) {
        let timeout = max(0.05, pendingConsumptionTimeoutForTesting ?? 1.5)
        let settleLock = NSLock()
        var settled = false
        var timeoutItem: DispatchWorkItem?

        func isAlreadySettled() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            return settled
        }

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

        let watchdog = DispatchWorkItem { [weak self] in
            guard claim() else { return }
            os_log("Timed out reading pending update restoration marker; preserving marker", log: Self.logger, type: .error)
            DispatchQueue.main.async {
                guard self != nil else { return }
                completion(.timedOut)
            }
        }
        settleLock.lock()
        timeoutItem = watchdog
        settleLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let customSync = pendingSynchronizeForTesting
        let customPostSync = pendingPostRemovalSynchronizeForTesting
        let customRestoreSync = pendingRestoreSynchronizeForTesting
        pendingIOQueue.async { [weak self] in
            guard let self else {
                _ = claim()
                return
            }
            guard !isAlreadySettled() else { return }
            guard self.store.bool(forKey: self.pendingUpdateKey) else {
                guard claim() else { return }
                self.lock.lock()
                self.cachedPendingUpdate = .value(false)
                self.lock.unlock()
                DispatchQueue.main.async { completion(.notPending) }
                return
            }

            // Read restoration fields and verify preference-daemon durability BEFORE clearing
            // `pendingUpdateKey` so a timeout or failed sync leaves the marker intact (R52 F-03).
            let enabled = LaunchDocumentRestoration.isEnabled(in: self.store)
            let path = self.store.string(forKey: self.lastOpenedFileKey)
            self.lock.lock()
            self.cachedRestorationEnabled = enabled
            // R59 Q-F15: Populate `cachedLastOpenedPath` from the off-main snapshot under a
            // generation check so later failure recovery clears never trigger a second synchronous
            // `UserDefaults` read on the main thread while holding `lock`.
            if self.restorationGeneration == expectedGeneration,
               case .uncached = self.cachedLastOpenedPath {
                self.cachedLastOpenedPath = path.map { .value($0) } ?? .absent
            }
            self.lock.unlock()
            let syncOK = customSync?() ?? self.store.synchronize()
            guard syncOK else {
                guard claim() else { return }
                os_log("Failed synchronizing preferences while consuming update marker; preserving marker", log: Self.logger, type: .error)
                DispatchQueue.main.async { completion(.syncFailed) }
                return
            }

            guard !isAlreadySettled() else { return }

            // R53 Q-02: Remove `pendingUpdateKey` AND verify final post-removal durability BEFORE
            // claiming completion and reporting `.scheduled` / `.skipped`. If the post-removal sync
            // fails or misses the deadline, restore `pendingUpdateKey` and never double-consume.
            self.store.removeObject(forKey: self.pendingUpdateKey)
            let postRemovalSyncOK: Bool
            if let customPostSync {
                postRemovalSyncOK = customPostSync()
            } else if customSync == nil {
                postRemovalSyncOK = self.store.synchronize()
            } else {
                postRemovalSyncOK = true
            }

            guard postRemovalSyncOK else {
                self.store.set(true, forKey: self.pendingUpdateKey)
                // R56 P2-02: Durably synchronize restored marker back to preferences before reporting failure.
                let restoreSyncOK = customRestoreSync?() ?? self.store.synchronize()
                if !restoreSyncOK {
                    os_log("Failed synchronizing restored pending update marker after post-removal sync failure", log: Self.logger, type: .error)
                }
                self.lock.lock()
                self.cachedPendingUpdate = .value(true)
                self.lock.unlock()
                guard claim() else { return }
                os_log("Failed confirming durable removal of pending update marker; preserving marker", log: Self.logger, type: .error)
                DispatchQueue.main.async { completion(.syncFailed) }
                return
            }

            guard claim() else {
                // Deadline expired while post-removal sync was blocked: restore and durably synchronize
                // the marker so the caller's `.timedOut` outcome matches persisted preference state (R56 P2-02).
                self.store.set(true, forKey: self.pendingUpdateKey)
                let restoreSyncOK = customRestoreSync?() ?? self.store.synchronize()
                if !restoreSyncOK {
                    os_log("Failed synchronizing restored pending update marker after consumption timeout", log: Self.logger, type: .error)
                }
                self.lock.lock()
                self.cachedPendingUpdate = .value(true)
                self.lock.unlock()
                return
            }

            self.lock.lock()
            self.cachedPendingUpdate = .value(false)
            self.lock.unlock()

            let outcome: PendingConsumptionOutcome
            if enabled, let path, !path.isEmpty, self.isGenerationCurrent(expectedGeneration) {
                outcome = .scheduled(path)
            } else {
                outcome = .skipped
            }
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    func restoreLastOpenedFile(controller: DocumentOpening = NSDocumentController.shared, delay: TimeInterval = 0.5) {
        // R52 Host F-03: Capture only the in-memory generation on the launch thread and consume
        // the pending update marker / synchronize UserDefaults on a bounded background queue so
        // stalled preferences never freeze GUI startup.
        let expectedGeneration: UInt64 = {
            lock.lock()
            defer { lock.unlock() }
            return restorationGeneration
        }()

        consumePendingRestorationSnapshotAsync(expectedGeneration: expectedGeneration) { [weak self] outcome in
            guard let self else { return }
            self.pendingConsumptionOutcomeForTesting?(outcome)
            guard case .scheduled(let path) = outcome else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isGenerationCurrent(expectedGeneration) else { return }
                // R54 Q-04: Never re-read `UserDefaults` synchronously on the main thread after
                // bounded background consumption; re-verify off-main with fallback to the already
                // verified cached value before restoring the target.
                self.verifyRestorationEnabledAsync(expectedGeneration: expectedGeneration, fallback: true) { [weak self] in
                    guard let self, self.isGenerationCurrent(expectedGeneration) else { return }
                    self.attemptRestoreUnavailableTarget(
                        path: path,
                        generation: expectedGeneration,
                        controller: controller
                    )
                }
            }
        }
    }
}
