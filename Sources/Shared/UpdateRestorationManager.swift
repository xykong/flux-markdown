import Foundation
import Cocoa
import os.log

enum LaunchDocumentRestoration {
    static let preferenceKey = "reopenDocumentsOnLaunch"
    static let defaultEnabled = true

    static func isEnabled(in store: UserDefaults) -> Bool {
        store.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
    }
}

/// Manages persistence of the last opened file for restoration after updates.
public class UpdateRestorationManager {
    public static let shared = UpdateRestorationManager()

    private let lastOpenedFileKey = "lastOpenedFilePath"
    private let pendingUpdateKey = "pendingUpdate"
    private let store: UserDefaults
    private let lock = NSLock()
    private var restorationGeneration: UInt64 = 0
    private static let ioQueue = DispatchQueue(label: "com.xykong.Markdown.UpdateRestoration", qos: .utility)
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "UpdateRestoration")

    init(store: UserDefaults = .standard) {
        // Main-app-only storage — no need for cross-process sharing.
        self.store = store
    }

    public func saveLastOpenedFile(url: URL) {
        lock.lock()
        restorationGeneration &+= 1
        store.set(url.path, forKey: lastOpenedFileKey)
        store.synchronize()
        lock.unlock()
    }

    /// Updates the persisted restoration target when a mounted document scene's URL changes
    /// (rename A -> B or untitled first save nil -> B) atomically under `lock` without letting an
    /// unrelated or stale background rename overwrite a newer active restoration choice (H8-33, Q22-50).
    func handleMountedDocumentURLChange(
        from oldURL: URL?,
        to newURL: URL?,
        isActiveWindow: Bool
    ) {
        guard let newURL, newURL.isFileURL else { return }
        lock.lock()
        defer { lock.unlock() }
        if isActiveWindow {
            restorationGeneration &+= 1
            store.set(newURL.path, forKey: lastOpenedFileKey)
            store.synchronize()
        } else if let oldURL, store.string(forKey: lastOpenedFileKey) == oldURL.path {
            restorationGeneration &+= 1
            store.set(newURL.path, forKey: lastOpenedFileKey)
            store.synchronize()
        }
    }

    public func getLastOpenedFile() -> URL? {
        guard let path = store.string(forKey: lastOpenedFileKey) else { return nil }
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
        store.removeObject(forKey: lastOpenedFileKey)
        store.synchronize()
        lock.unlock()
    }

    /// Clears the persisted last-opened file ONLY if it still matches `expectedPath`,
    /// advancing the generation on explicit user cancellation/override while keeping
    /// internal failure recovery cleanup separate (`clearStoredPathWithoutInvalidatingGeneration`).
    func clearLastOpenedFile(ifMatchingPath expectedPath: String) {
        lock.lock()
        guard store.string(forKey: lastOpenedFileKey) == expectedPath else {
            lock.unlock()
            return
        }
        restorationGeneration &+= 1
        store.removeObject(forKey: lastOpenedFileKey)
        store.synchronize()
        lock.unlock()
    }

    private func clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath expectedPath: String) {
        lock.lock()
        if store.string(forKey: lastOpenedFileKey) == expectedPath {
            store.removeObject(forKey: lastOpenedFileKey)
            store.synchronize()
        }
        lock.unlock()
    }

    public func markUpdatePending() {
        store.set(true, forKey: pendingUpdateKey)
        store.synchronize()
    }

    public func isUpdatePending() -> Bool {
        store.bool(forKey: pendingUpdateKey)
    }

    public func clearUpdatePending() {
        store.removeObject(forKey: pendingUpdateKey)
        store.synchronize()
    }

    /// Consume the update marker even if the user opted out or the file is gone.
    func takePendingRestoration() -> URL? {
        guard isUpdatePending() else { return nil }
        clearUpdatePending()
        guard LaunchDocumentRestoration.isEnabled(in: store) else { return nil }
        return getLastOpenedFile()
    }

    private func takePendingRestorationSnapshot() -> (path: String, generation: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard isUpdatePending() else { return nil }
        clearUpdatePending()
        guard LaunchDocumentRestoration.isEnabled(in: store),
              let path = store.string(forKey: lastOpenedFileKey),
              !path.isEmpty else { return nil }
        let generation = restorationGeneration
        return (path, generation)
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
                guard let self,
                      self.isGenerationCurrent(generation),
                      LaunchDocumentRestoration.isEnabled(in: self.store) else { return }

                switch result {
                case .missing:
                    // Keep the saved path intact when a removable/network volume is temporarily absent
                    // and present nonblocking retry / choose-another recovery (H7-18, Q22-49).
                    let missingError = CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: fileURL])
                    DocumentOpenSupport.captureOpenFailureAsync(missingError, for: fileURL) { [weak self] incident in
                        guard let self,
                              self.isGenerationCurrent(generation),
                              LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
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

                case .failed(let probeError):
                    // Preserve permission denials, timeouts, and I/O errors instead of misreporting them
                    // as a missing file, while keeping retry available on transient timeouts (Q22-49).
                    let isTimeout = (probeError.domain == NSPOSIXErrorDomain && probeError.code == Int(ETIMEDOUT))
                    if !isTimeout {
                        self.clearStoredPathWithoutInvalidatingGeneration(ifMatchingPath: path)
                    }
                    DocumentOpenSupport.captureOpenFailureAsync(probeError, for: fileURL) { [weak self] incident in
                        guard let self,
                              self.isGenerationCurrent(generation),
                              LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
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

                case .available:
                    DocumentOpenSupport.resolveForOpeningAsync(fileURL) { [weak self] result in
                        guard let self,
                              self.isGenerationCurrent(generation),
                              LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
                        switch result {
                        case .failure(let error):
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
                        case .success(let resolvedURL):
                            controller.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                                DispatchQueue.main.async { [weak self] in
                                    guard let self,
                                          self.isGenerationCurrent(generation),
                                          LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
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

        // Bound the pre-open metadata probe on a concurrent queue so a disconnected/stalled drive
        // never hangs restoration indefinitely or blocks unrelated restoration attempts (Q22-49).
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT), userInfo: [NSURLErrorKey: fileURL])
            settleOnce(.failed(timeoutErr))
        }
        Self.probeIOQueue.async {
            let result = probe(fileURL)
            settleOnce(result)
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
        guard isGenerationCurrent(generation),
              LaunchDocumentRestoration.isEnabled(in: store) else { return }
        if let hook = restorationFailurePresenterForTesting {
            hook(incident, targetURL)
            return
        }
        let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: targetURL) {
            controller.openDocument(nil)
        }
        ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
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

    func restoreLastOpenedFile(controller: DocumentOpening = NSDocumentController.shared, delay: TimeInterval = 0.5) {
        guard let snapshot = takePendingRestorationSnapshot() else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.isGenerationCurrent(snapshot.generation),
                  LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
            self.attemptRestoreUnavailableTarget(
                path: snapshot.path,
                generation: snapshot.generation,
                controller: controller
            )
        }
    }
}
