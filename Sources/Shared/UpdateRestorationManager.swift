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
        lock.unlock()
        store.set(url.path, forKey: lastOpenedFileKey)
        store.synchronize()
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
        store.removeObject(forKey: lastOpenedFileKey)
        store.synchronize()
    }

    /// Clears the persisted last-opened file ONLY if it still matches `expectedPath`,
    /// preventing a failed restoration of document A from erasing a newly opened document B.
    func clearLastOpenedFile(ifMatchingPath expectedPath: String) {
        guard store.string(forKey: lastOpenedFileKey) == expectedPath else { return }
        clearLastOpenedFile()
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
        guard isUpdatePending() else { return nil }
        clearUpdatePending()
        guard LaunchDocumentRestoration.isEnabled(in: store),
              let path = store.string(forKey: lastOpenedFileKey),
              !path.isEmpty else { return nil }
        lock.lock()
        let generation = restorationGeneration
        lock.unlock()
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

    func restoreLastOpenedFile(controller: DocumentOpening = NSDocumentController.shared, delay: TimeInterval = 0.5) {
        guard let snapshot = takePendingRestorationSnapshot() else { return }
        let fileURL = URL(fileURLWithPath: snapshot.path)

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.isGenerationCurrent(snapshot.generation),
                  LaunchDocumentRestoration.isEnabled(in: self.store) else { return }

            Self.ioQueue.async { [weak self] in
                guard let self else { return }
                let exists = FileManager.default.fileExists(atPath: snapshot.path)
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.isGenerationCurrent(snapshot.generation),
                          LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
                    guard exists else {
                        self.clearLastOpenedFile(ifMatchingPath: snapshot.path)
                        return
                    }
                    DocumentOpenSupport.resolveForOpeningAsync(fileURL) { [weak self] result in
                        guard let self,
                              self.isGenerationCurrent(snapshot.generation),
                              LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
                        switch result {
                        case .failure(let error):
                            os_log("Could not resolve the previous document after the update", log: Self.logger, type: .error)
                            self.clearLastOpenedFile(ifMatchingPath: snapshot.path)
                            DocumentOpenSupport.captureOpenFailureAsync(error, for: fileURL) { incident in
                                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: fileURL) {
                                    controller.openDocument(nil)
                                }
                                ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                            }
                        case .success(let resolvedURL):
                            controller.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                                DispatchQueue.main.async {
                                    guard self.isGenerationCurrent(snapshot.generation) else { return }
                                    if let error {
                                        os_log("Could not reopen the previous document after the update", log: Self.logger, type: .error)
                                        self.clearLastOpenedFile(ifMatchingPath: snapshot.path)
                                        DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                            let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) {
                                                controller.openDocument(nil)
                                            }
                                            ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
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
