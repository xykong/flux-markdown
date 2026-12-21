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

    struct FailurePresentation {
        let reason: IncidentReason
        let error: Error
        let recoveryTitle: String
        let recoveryAction: () -> Void
    }

    private enum Inspection {
        case exists
        case invalidURL
        case missingFile(parentDirectory: URL?, error: NSError)
        case unreadable(error: NSError)
    }

    private static let ioQueue = DispatchQueue(label: "com.xykong.Markdown.DocumentFinderReveal", qos: .userInitiated)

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
        activateFileViewer: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) },
        completion: @escaping (Outcome) -> Void = { _ in }
    ) {
        guard url.isFileURL else {
            DispatchQueue.main.async { completion(.invalidURL) }
            return
        }
        ioQueue.async {
            let inspection = inspect(url)
            DispatchQueue.main.async {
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
        pasteboard: NSPasteboard = .general
    ) -> FailurePresentation? {
        switch outcome {
        case .revealed, .invalidURL:
            return nil
        case .missingFile(let parentDirectory, let error):
            if let parentDirectory {
                return FailurePresentation(
                    reason: .resourceUnavailable,
                    error: error,
                    recoveryTitle: "Open Containing Folder",
                    recoveryAction: {
                        if !openFolder(parentDirectory) {
                            _ = DocumentPathClipboard.copy(originalURL, to: pasteboard)
                        }
                    }
                )
            }
            return FailurePresentation(
                reason: .resourceUnavailable,
                error: error,
                recoveryTitle: "Copy Document Path",
                recoveryAction: {
                    _ = DocumentPathClipboard.copy(originalURL, to: pasteboard)
                }
            )
        case .unreadable(let error):
            return FailurePresentation(
                reason: .operationFailed,
                error: error,
                recoveryTitle: "Copy Document Path",
                recoveryAction: {
                    _ = DocumentPathClipboard.copy(originalURL, to: pasteboard)
                }
            )
        }
    }

    static func revealWithFeedback(_ url: URL) {
        revealAsync(url, completion: { outcome in
            guard let presentation = failurePresentation(for: outcome, originalURL: url) else { return }
            let incident = ErrorFeedback.capture(.link, error: presentation.error, reason: presentation.reason)
            ErrorFeedback.present(
                incident,
                recoveryTitle: presentation.recoveryTitle,
                recovery: presentation.recoveryAction
            )
        })
    }

    private static func inspect(_ url: URL) -> Inspection {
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
