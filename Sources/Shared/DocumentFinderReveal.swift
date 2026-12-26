import AppKit
import Darwin
import Foundation

/// Reveals a saved local document in Finder without blocking the main thread on
/// filesystem checks, and routes missing/unreadable targets through shared ErrorFeedback.
enum DocumentFinderReveal {
    enum Outcome: Equatable {
        case revealed
        case invalidURL
        case missingFile(parentDirectory: URL?, error: NSError)
        case unreadable(error: NSError)
    }

    static let finderGuidanceKey = "The document could not be revealed in Finder. Open its containing folder or copy its path to locate it."

    struct FailurePresentation {
        let reason: IncidentReason
        let error: Error
        let guidance: String
        let recoveryTitle: String
        let recoveryAction: () -> Void
    }

    enum Inspection {
        case exists
        case invalidURL
        case missingFile(parentDirectory: URL?, error: NSError)
        case unreadable(error: NSError)
    }

    private static let ioQueue = DispatchQueue(
        label: "com.xykong.Markdown.DocumentFinderReveal",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let probeLock = NSLock()
    private static var activePhysicalProbes = 0
    private static let maxConcurrentPhysicalProbes = 4
    /// Optional test override for bounded reveal inspection timeout (Q24-09).
    static var defaultTimeoutForTesting: TimeInterval?
    private static let defaultRevealTimeout: TimeInterval = 5.0

    @discardableResult
    static func reveal(
        _ url: URL,
        activateFileViewer: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    ) -> Outcome {
        switch inspect(url) {
        case .exists:
            activateFileViewer([url])
            return .revealed
        case .invalidURL:
            return .invalidURL
        case .missingFile(let parentDirectory, let error):
            return .missingFile(parentDirectory: parentDirectory, error: error)
        case .unreadable(let error):
            return .unreadable(error: error)
        }
    }

    static func revealAsync(
        _ url: URL,
        timeout: TimeInterval? = nil,
        isCurrent: @escaping () -> Bool = { true },
        inspector: @escaping (URL) -> Inspection = { inspect($0) },
        activateFileViewer: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) },
        completion: @escaping (Outcome) -> Void = { _ in }
    ) {
        guard url.isFileURL else {
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                completion(.invalidURL)
            }
            return
        }
        let acquiredSlot: Bool = {
            probeLock.lock()
            defer { probeLock.unlock() }
            guard activePhysicalProbes < maxConcurrentPhysicalProbes else { return false }
            activePhysicalProbes += 1
            return true
        }()
        guard acquiredSlot else {
            let busyErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            DispatchQueue.main.async {
                guard isCurrent() else { return }
                completion(.unreadable(error: busyErr))
            }
            return
        }

        let settleLock = NSLock()
        var settled = false
        let claimSettlement: () -> Bool = {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            return true
        }

        let effectiveTimeout = max(0.05, timeout ?? defaultTimeoutForTesting ?? defaultRevealTimeout)
        let timeoutWork = DispatchWorkItem {
            guard claimSettlement() else { return }
            guard isCurrent() else { return }
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            completion(.unreadable(error: err))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutWork)

        ioQueue.async {
            let inspection = inspector(url)
            probeLock.lock()
            activePhysicalProbes = max(0, activePhysicalProbes - 1)
            probeLock.unlock()
            DispatchQueue.main.async {
                timeoutWork.cancel()
                guard claimSettlement() else { return }
                // Recheck request/document currency IMMEDIATELY before activating Finder so a late
                // stalled probe can never steal Finder focus for a retired preview (Q24-09).
                guard isCurrent() else { return }
                switch inspection {
                case .exists:
                    activateFileViewer([url])
                    completion(.revealed)
                case .invalidURL:
                    completion(.invalidURL)
                case .missingFile(let parentDirectory, let error):
                    completion(.missingFile(parentDirectory: parentDirectory, error: error))
                case .unreadable(let error):
                    completion(.unreadable(error: error))
                }
            }
        }
    }

    static func failurePresentation(
        for outcome: Outcome,
        originalURL: URL,
        openFolder: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        pasteboard: NSPasteboard = .general,
        onFolderOpenFailure: ((URL) -> Void)? = nil,
        onCopyFailure: ((URL) -> Void)? = nil
    ) -> FailurePresentation? {
        switch outcome {
        case .revealed, .invalidURL:
            return nil
        case .missingFile(let parentDirectory, let error):
            if let parentDirectory {
                return FailurePresentation(
                    reason: .resourceUnavailable,
                    error: error,
                    guidance: finderGuidanceKey,
                    recoveryTitle: "Open Containing Folder",
                    recoveryAction: {
                        if !openFolder(parentDirectory) {
                            // Never silently overwrite the user's clipboard when opening the folder fails;
                            // present an explicit user-triggered "Copy Document Path" option instead.
                            if let onFolderOpenFailure {
                                onFolderOpenFailure(originalURL)
                            } else {
                                presentCopyPathFollowUp(for: originalURL, error: error, pasteboard: pasteboard, onCopyFailure: onCopyFailure)
                            }
                        }
                    }
                )
            }
            return FailurePresentation(
                reason: .resourceUnavailable,
                error: error,
                guidance: finderGuidanceKey,
                recoveryTitle: "Copy Document Path",
                recoveryAction: {
                    if !DocumentPathClipboard.copy(originalURL, to: pasteboard) {
                        if let onCopyFailure {
                            onCopyFailure(originalURL)
                        } else {
                            presentSelectablePathFallback(for: originalURL)
                        }
                    }
                }
            )
        case .unreadable(let error):
            return FailurePresentation(
                reason: .operationFailed,
                error: error,
                guidance: finderGuidanceKey,
                recoveryTitle: "Copy Document Path",
                recoveryAction: {
                    if !DocumentPathClipboard.copy(originalURL, to: pasteboard) {
                        if let onCopyFailure {
                            onCopyFailure(originalURL)
                        } else {
                            presentSelectablePathFallback(for: originalURL)
                        }
                    }
                }
            )
        }
    }

    private static func presentCopyPathFollowUp(
        for originalURL: URL,
        error: Error,
        pasteboard: NSPasteboard,
        onCopyFailure: ((URL) -> Void)?
    ) {
        let incident = ErrorFeedback.capture(.link, error: error, reason: .resourceUnavailable, useCachedPreferences: Thread.isMainThread)
        ErrorFeedback.present(
            incident,
            guidance: finderGuidanceKey,
            recoveryTitle: "Copy Document Path",
            recovery: {
                if !DocumentPathClipboard.copy(originalURL, to: pasteboard) {
                    if let onCopyFailure {
                        onCopyFailure(originalURL)
                    } else {
                        presentSelectablePathFallback(for: originalURL)
                    }
                }
            }
        )
    }

    /// Test hook capturing the final selectable-path fallback dialog & safe `.copy` incident (H14-24).
    static var selectablePathFallbackPresenterForTesting: ((ErrorIncident, String, NSAlert) -> Void)?

    internal static func presentSelectablePathFallback(for originalURL: URL) {
        // Capture a safe clipboard-copy failure incident (path stays strictly local in the
        // selectable field and is NEVER included in diagnostics or the feedback report, H14-24).
        let incident = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "finder-copy-path", useCachedPreferences: Thread.isMainThread)
        let draft = IncidentDraft(incident)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ErrorFeedback.text(FailureKind.copy.title)
        alert.informativeText = ErrorFeedback.text("Could not copy the document path. Select it below to copy manually.")
        alert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(address: originalURL.path, draft: draft)
        alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
        alert.addButton(withTitle: ErrorFeedback.text("Close"))
        if let hook = selectablePathFallbackPresenterForTesting {
            hook(incident, originalURL.path, alert)
            return
        }
        guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
        if alert.runModal() == .alertFirstButtonReturn {
            ErrorFeedback.report(draft, failure: { ErrorFeedback.showDraft($0, failed: true) })
        }
    }

    /// Test hook stubbing `NSWorkspace.shared.activateFileViewerSelecting` so wiring tests verify
    /// exact revealed URLs across context menu, File menu, and toolbar without launching Finder (H17-41).
    static var activateFileViewerForTesting: (([URL]) -> Void)?

    static func revealWithFeedback(_ url: URL) {
        let activate: ([URL]) -> Void = activateFileViewerForTesting ?? {
            NSWorkspace.shared.activateFileViewerSelecting($0)
        }
        revealAsync(url, activateFileViewer: activate, completion: { outcome in
            guard let presentation = failurePresentation(for: outcome, originalURL: url) else { return }
            let incident = ErrorFeedback.capture(.link, error: presentation.error, reason: presentation.reason, useCachedPreferences: Thread.isMainThread)
            ErrorFeedback.present(
                incident,
                guidance: presentation.guidance,
                recoveryTitle: presentation.recoveryTitle,
                recovery: presentation.recoveryAction
            )
        })
    }

    static func inspect(_ url: URL) -> Inspection {
        guard url.isFileURL else { return .invalidURL }

        var st = stat()
        var err: Int32 = 0
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { err = EINVAL; return -1 }
            let result = lstat(path, &st)
            if result != 0 { err = errno }
            return result
        }
        if rc == 0 {
            return .exists
        }

        let error = cocoaError(forPOSIX: err)
        if err == ENOENT || err == ENOTDIR {
            let parent = url.deletingLastPathComponent()
            let existingParent = isExistingDirectory(parent) ? parent : nil
            return .missingFile(parentDirectory: existingParent, error: error)
        }
        return .unreadable(error: error)
    }

    private static func isExistingDirectory(_ url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &st)
        }
        return rc == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func cocoaError(forPOSIX code: Int32) -> NSError {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        switch code {
        case ENOENT, ENOTDIR:
            return NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileReadNoSuchFile.rawValue,
                userInfo: [NSUnderlyingErrorKey: underlying]
            )
        case EACCES, EPERM:
            return NSError(
                domain: NSCocoaErrorDomain,
                code: CocoaError.fileReadNoPermission.rawValue,
                userInfo: [NSUnderlyingErrorKey: underlying]
            )
        default:
            return underlying
        }
    }
}
