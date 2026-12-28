import Cocoa
import Sparkle
import os.log

class UpdateDelegate: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateDelegate()
    private let diagnostics: UpdateDiagnostics
    private(set) var targetVersion: String?
    /// R47 Host F-01: Tracks whether Sparkle reached `willInstallUpdate` with a saved active
    /// document during the current update cycle so install/relaunch aborts preserve the pending
    /// restoration marker while pre-handoff errors and explicit cancellations clear it.
    private(set) var hasReachedInstallHandoff = false
    private let clearPending: () -> Void
    private let restorationManager: UpdateRestorationManager
    private let activeDocumentURLProvider: () -> URL?

    init(diagnostics: UpdateDiagnostics = .shared,
         restorationManager: UpdateRestorationManager = .shared,
         activeDocumentURLProvider: @escaping () -> URL? = {
             if let current = NSDocumentController.shared.currentDocument?.fileURL, current.isFileURL {
                 return current
             }
             return NSDocumentController.shared.documents.compactMap(\.fileURL).first(where: \.isFileURL)
         },
         clearPending: (() -> Void)? = nil) {
        self.diagnostics = diagnostics
        self.restorationManager = restorationManager
        self.activeDocumentURLProvider = activeDocumentURLProvider
        self.clearPending = clearPending ?? { _ = restorationManager.clearUpdatePendingBounded() }
        super.init()
    }

    func updater(_: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        targetVersion = nil
        hasReachedInstallHandoff = false
        diagnostics.beginSession()
    }

    func updater(_: SPUUpdater, didFinishLoading appcast: SUAppcast) { diagnostics.event(.appcastLoaded) }
    func updater(_: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) { diagnostics.event(.downloadStarted) }
    func updater(_: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { diagnostics.event(.downloadCompleted) }
    func updater(_: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) { diagnostics.event(.downloadFailed) }
    func userDidCancelDownload(_: SPUUpdater) {
        hasReachedInstallHandoff = false
        clearPending()
        diagnostics.event(.cancelled)
    }
    func updater(_: SPUUpdater, willExtractUpdate item: SUAppcastItem) { diagnostics.event(.extractionStarted) }
    func updater(_: SPUUpdater, didExtractUpdate item: SUAppcastItem) { diagnostics.event(.extractionCompleted) }

    func updater(_: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        handleInstallHandoff()
    }

    @discardableResult
    internal func handleInstallHandoff() -> Bool {
        diagnostics.event(.installHandoff)
        // Capture one eligible currently open document at install handoff and commit the
        // `(lastOpenedFilePath, pendingUpdate)` pair as one bounded off-main operation so a
        // stalled preferences daemon never freezes Sparkle handoff (H9-15, R53 Q-01).
        if let activeURL = activeDocumentURLProvider(), activeURL.isFileURL {
            let committed = restorationManager.commitUpdateHandoff(activeURL: activeURL)
            hasReachedInstallHandoff = committed
            return committed
        } else {
            let cleared = restorationManager.commitUpdateHandoff(activeURL: nil)
            hasReachedInstallHandoff = false
            return cleared
        }
    }

    func updater(_: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        targetVersion = item.displayVersionString
        diagnostics.event(.updateFound)
    }

    func updater(_: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        // Sparkle reports these normal outcomes through the same callback.
        guard !(nsError.domain == "SUSparkleErrorDomain" && [1001, 4007].contains(nsError.code)) else {
            hasReachedInstallHandoff = false
            clearPending()
            diagnostics.event(nsError.code == 1001 ? .noUpdate : .cancelled)
            return
        }
        // R47 Host F-01: Clear the pending restoration marker for pre-handoff failures (appcast,
        // download, extraction), but preserve it when an abort occurs AFTER install handoff so the
        // next launch can still restore the user's open document.
        if !hasReachedInstallHandoff {
            clearPending()
        }
        diagnostics.freeze(error: error)
        diagnostics.record(error: error,
                                        sourceVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                                        targetVersion: targetVersion)
        os_log("Update aborted: %{public}@", log: OSLog(subsystem: "com.markdownquicklook.app", category: "Updater"),
               type: .error, diagnostics.summary())
    }

    func updater(_: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        diagnostics.event(.cycleFinished)
        hasReachedInstallHandoff = false
        targetVersion = nil
    }
}
