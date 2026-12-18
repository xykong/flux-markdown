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
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "UpdateRestoration")

    init(store: UserDefaults = .standard) {
        // Main-app-only storage — no need for cross-process sharing.
        self.store = store
    }

    public func saveLastOpenedFile(url: URL) {
        store.set(url.path, forKey: lastOpenedFileKey)
        store.synchronize()
    }

    public func getLastOpenedFile() -> URL? {
        guard let path = store.string(forKey: lastOpenedFileKey) else { return nil }
        guard FileManager.default.fileExists(atPath: path) else {
            clearLastOpenedFile()
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    public func clearLastOpenedFile() {
        store.removeObject(forKey: lastOpenedFileKey)
        store.synchronize()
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

    /// Restore the last opened file on app startup after an update.
    public func restoreLastOpenedFile() {
        guard let fileURL = takePendingRestoration() else { return }

        // Schedule the file opening with a slight delay to ensure the app is fully launched.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
            DocumentOpenSupport.resolveForOpeningAsync(fileURL) { [weak self] result in
                guard let self, LaunchDocumentRestoration.isEnabled(in: self.store) else { return }
                switch result {
                case .failure:
                    os_log("Could not resolve the previous document after the update", log: Self.logger, type: .error)
                    self.clearLastOpenedFile()
                case .success(let resolvedURL):
                    NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { _, _, error in
                        if error != nil {
                            os_log("Could not reopen the previous document after the update", log: Self.logger, type: .error)
                            self.clearLastOpenedFile()
                        } else {
                            os_log("Reopened the previous document after the update", log: Self.logger, type: .info)
                        }
                    }
                }
            }
        }
    }
}
