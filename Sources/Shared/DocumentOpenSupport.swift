import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Single source of truth for readable and writable Markdown/TSV content types
/// shared by `MarkdownDocument` (`DocumentGroup`) and `WelcomeView`'s open panel.
enum DocumentContentTypes {
    /// Every UTI declared in `Sources/Markdown/Info.plist` `CFBundleDocumentTypes`,
    /// ordered with canonical Markdown first so new documents default to `.md`.
    static let declaredIdentifiers: [String] = [
        "net.daringfireball.markdown",
        "public.markdown",
        "net.ia.markdown",
        "com.fluxmarkdown.mdx",
        "com.fluxmarkdown.rmd",
        "com.fluxmarkdown.qmd",
        "com.fluxmarkdown.mdoc",
        "com.fluxmarkdown.mdc",
        "com.fluxmarkdown.mmd",
        "com.fluxmarkdown.livemd",
        "com.fluxmarkdown.markdown",
        "com.fluxmarkdown.mdown",
        "com.fluxmarkdown.mkd",
        "com.fluxmarkdown.mkdn",
        "com.fluxmarkdown.mkdown",
        "com.fluxmarkdown.mdwn",
        "public.tab-separated-values-text",
    ]

    private static let declaredIdentifierSet = Set(declaredIdentifiers)

    /// Supported filename extensions (matches `LinkNavigation.documentExtensions`).
    static let supportedExtensions: [String] = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mkdown", "mdwn",
        "mdx", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "tsv",
    ]

    /// Rejects non-regular-file types (packages, directories, symlinks, aliases) and
    /// unrelated binary media/archive/executable types so third-party extension collisions
    /// can never route a package `FileWrapper` into `MarkdownDocument`.
    static func isReadableCandidate(_ type: UTType) -> Bool {
        if type.conforms(to: .directory)
            || type.conforms(to: .package)
            || type.conforms(to: .symbolicLink)
            || type.conforms(to: .aliasFile) {
            return false
        }
        if declaredIdentifierSet.contains(type.identifier) {
            return true
        }
        if type.conforms(to: .image)
            || type.conforms(to: .audiovisualContent)
            || type.conforms(to: .archive)
            || type.conforms(to: .pdf)
            || type.conforms(to: .executable) {
            return false
        }
        return true
    }

    /// Content types advertised by `WelcomeView`'s open panel, aligned strictly with
    /// `CFBundleDocumentTypes` (Markdown and TSV extensions) without claiming generic `.txt`
    /// plain-text files that Launch Services does not register for FluxMarkdown (R52 Host F-04).
    static var openPanelContentTypes: [UTType] {
        var result: [UTType] = []
        var seen = Set<String>()
        func append(_ type: UTType?) {
            guard let type,
                  type != .plainText,
                  isReadableCandidate(type),
                  seen.insert(type.identifier).inserted else { return }
            result.append(type)
        }

        append(UTType("net.daringfireball.markdown"))
        append(UTType(filenameExtension: "md"))

        for identifier in declaredIdentifiers {
            append(UTType(identifier))
        }
        for ext in supportedExtensions {
            for type in UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil) {
                append(type)
            }
            append(UTType(filenameExtension: ext))
        }
        return result
    }

    /// Content types accepted by SwiftUI's `PlatformDocumentController` and `MarkdownDocument`.
    /// Includes all declared UTIs plus every regular-file LaunchServices/dynamic UTI mapped
    /// to a supported extension — even when a third-party app (e.g., Microsoft Word's
    /// `public.markdown`) omits `public.plain-text` conformance — plus `.plainText`.
    static var readableContentTypes: [UTType] {
        var result = openPanelContentTypes
        var seen = Set(result.map(\.identifier))
        if seen.insert(UTType.plainText.identifier).inserted {
            result.append(.plainText)
        }
        return result
    }

    /// Narrow deterministic writable types for `MarkdownDocument` so SwiftUI never
    /// advertises third-party or dynamic UTIs as save formats.
    static var writableContentTypes: [UTType] {
        var result: [UTType] = []
        var seen = Set<String>()
        func append(_ type: UTType?) {
            guard let type, !type.isDynamic, isReadableCandidate(type), seen.insert(type.identifier).inserted else { return }
            result.append(type)
        }
        append(UTType("net.daringfireball.markdown"))
        append(.plainText)
        append(.tabSeparatedText)
        return result
    }

    static func accepts(_ contentType: UTType) -> Bool {
        readableContentTypes.contains { contentType.conforms(to: $0) }
    }
}

/// Shared URL resolution, off-main-thread helpers, and privacy-safe failure
/// classification for app-side and CLI document opens.
enum DocumentOpenSupport {
    private static let iCloudFaultType = UTType("com.apple.icloud-file-fault")
    /// Bounded concurrent resolution pool so one stalled network/external volume never blocks
    /// unrelated local document opens in WelcomeView or URL events (H14-10).
    private static let ioQueue = DispatchQueue(
        label: "com.xykong.Markdown.DocumentOpenSupport",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let resolutionAdmission = BoundedProbeAdmission(maxActive: 6, maxStalledTotal: 24)
    private static let classificationSemaphore = DispatchSemaphore(value: 4)
    private static let maxResolutionHops = 16
    /// Injectable test overrides for per-resolution/classification timeouts and slow-mount simulation (H14-10, Q35-07, Q35-08).
    static var resolutionTimeoutForTesting: TimeInterval?
    static var resolverForTesting: ((URL) -> Result<URL, Error>)?
    static var canonicalPathResolverForTesting: ((URL) -> String)?
    static var classificationTimeoutForTesting: TimeInterval?
    static var failureReasonClassifierForTesting: ((Error, URL?) -> IncidentReason)?
    private static let defaultResolutionTimeout: TimeInterval = 10.0
    private static let defaultClassificationTimeout: TimeInterval = 1.5

    private struct FileIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    /// Joins a raw CLI path string with `currentDirectory` WITHOUT Foundation's lexical `..` collapse,
    /// preserving intermediate `symlink/..` segments for kernel POSIX `realpath` resolution (H6-01).
    static func rawAbsolutePath(
        _ rawPath: String,
        relativeTo currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> String {
        if rawPath.hasPrefix("/") {
            return rawPath
        }
        if currentDirectory.hasSuffix("/") {
            return currentDirectory + rawPath
        }
        return currentDirectory + "/" + rawPath
    }

    /// Resolves a raw filesystem path string using POSIX kernel `realpath` semantics FIRST (so
    /// `one/link/../source.md` traverses `one/link` before stepping up `..`), then delegates to
    /// `resolveForOpening` so macOS Finder aliases and cycle checks also apply (H6-01).
    static func resolveRawPathForOpening(
        _ rawPath: String,
        relativeTo currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> Result<URL, Error> {
        guard !rawPath.isEmpty else {
            return .failure(cocoaError(forPOSIX: EINVAL))
        }
        let rawAbs = rawAbsolutePath(rawPath, relativeTo: currentDirectory)
        var err: Int32 = 0
        let resolvedPtr: UnsafeMutablePointer<CChar>? = rawAbs.withCString { cstr in
            let ptr = Darwin.realpath(cstr, nil)
            if ptr == nil { err = errno }
            return ptr
        }
        guard let ptr = resolvedPtr else {
            return .failure(cocoaError(forPOSIX: err))
        }
        defer { free(ptr) }
        let resolvedURL = URL(fileURLWithPath: String(cString: ptr), isDirectory: false)
        return resolveForOpening(resolvedURL)
    }

    /// Resolves POSIX symlinks using kernel `realpath` semantics FIRST (preserving
    /// directory-symlink + `..` traversal) and then resolves macOS Finder aliases in a
    /// bounded cycle-checked loop. Prevents AppKit from rejecting symlinks/aliases as
    /// `public.symlink` / `com.apple.alias-file` with `NSCocoaErrorDomain:256 → 256`,
    /// while leaving ordinary regular files on their original path (e.g. preserving `/var`).
    /// Resolves one physical canonical path (including symlinked parent directories) for indexing
    /// deep-link position, search, and reading-state requests consistently (H10-05).
    static func canonicalPhysicalPath(for url: URL) -> String {
        guard url.isFileURL else { return url.standardizedFileURL.path }
        if case .success(let resolved) = realpathURL(for: url) {
            return resolved.standardizedFileURL.path
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func resolveForOpening(_ url: URL) -> Result<URL, Error> {
        guard url.isFileURL else { return .success(url) }
        var current = url
        var visited = Set<FileIdentity>()

        for hop in 0..<maxResolutionHops {
            var st = stat()
            let statResult = current.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { errno = EINVAL; return -1 }
                return lstat(path, &st)
            }
            if statResult != 0 {
                let err = errno
                // Plain missing path on the initial hop: let NSDocumentController (or mock
                // DocumentOpening) produce its standard file-not-found error without mutating
                // non-existent mock paths.
                if err == ENOENT && hop == 0 && !containsRelativeSegments(current) {
                    return .success(current)
                }
                return .failure(cocoaError(forPOSIX: err))
            }

            let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
            if isSymlink || containsRelativeSegments(current) {
                switch realpathURL(for: current) {
                case .failure(let error):
                    return .failure(error)
                case .success(let resolved):
                    current = resolved
                    // Refresh lstat for the POSIX-resolved target before checking Finder alias status.
                    let postStat = current.withUnsafeFileSystemRepresentation { path -> Int32 in
                        guard let path else { errno = EINVAL; return -1 }
                        return lstat(path, &st)
                    }
                    if postStat != 0 {
                        return .failure(cocoaError(forPOSIX: errno))
                    }
                }
            }

            // Only true Finder alias files (regular files flagged as alias, not symlinks)
            // go through Foundation's bookmark/alias resolver.
            var checkURL = current
            checkURL.removeAllCachedResourceValues()
            let values = try? checkURL.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
            let isTrueFinderAlias = (values?.isAliasFile == true) && (values?.isSymbolicLink != true)
            guard isTrueFinderAlias else {
                return .success(current)
            }

            let identity = FileIdentity(dev: st.st_dev, ino: st.st_ino)
            guard visited.insert(identity).inserted else {
                return .failure(cocoaError(forPOSIX: ELOOP))
            }

            do {
                current = try URL(resolvingAliasFileAt: current, options: [.withoutUI, .withoutMounting])
            } catch {
                return .failure(error)
            }
        }

        return .failure(cocoaError(forPOSIX: ELOOP))
    }

    /// Runs `resolveForOpening` off the main thread with bounded concurrency and a single
    /// monotonic per-resolution deadline shared by the timer and permit wait (H14-10, Q35-07).
    static func resolveForOpeningAsync(
        _ url: URL,
        timeout: TimeInterval? = nil,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        let effectiveTimeout = max(0.05, timeout ?? resolutionTimeoutForTesting ?? defaultResolutionTimeout)
        let deadline = DispatchTime.now() + effectiveTimeout
        let customResolver = resolverForTesting
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        var activeTicket: BoundedProbeAdmission.Ticket?

        func isExpiredOrSettled() -> Bool {
            settleLock.lock()
            let done = settled
            settleLock.unlock()
            return done || DispatchTime.now() >= deadline
        }

        func finishOnce(_ result: Result<URL, Error>) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            settleLock.unlock()
            activeTimer?.cancel()
            DispatchQueue.main.async { completion(result) }
        }

        let timeoutWork = DispatchWorkItem {
            settleLock.lock()
            let ticketToRetire = activeTicket
            settleLock.unlock()
            ticketToRetire?.markTimedOut()
            finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        }
        settleLock.lock()
        timer = timeoutWork
        settleLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timeoutWork)

        ioQueue.async {
            if isExpiredOrSettled() {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            guard let ticket = resolutionAdmission.acquire(
                until: deadline,
                pathKey: url.standardizedFileURL.path,
                isCancelled: isExpiredOrSettled
            ) else {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            defer { ticket.finishPhysicalWork() }
            settleLock.lock()
            let alreadySettled = settled
            if !alreadySettled {
                activeTicket = ticket
            }
            settleLock.unlock()
            if alreadySettled || isExpiredOrSettled() {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            let result = customResolver?(url) ?? resolveForOpening(url)
            finishOnce(result)
        }
    }

    /// Resolves opening target AND one physical canonical path (resolving symlinked parent directories)
    /// off the main thread with bounded concurrency and a single monotonic deadline (H10-05, H14-10, Q35-07).
    static func resolveForOpeningWithCanonicalPathAsync(
        _ url: URL,
        timeout: TimeInterval? = nil,
        completion: @escaping (Result<(url: URL, canonicalPath: String), Error>) -> Void
    ) {
        let effectiveTimeout = max(0.05, timeout ?? resolutionTimeoutForTesting ?? defaultResolutionTimeout)
        let deadline = DispatchTime.now() + effectiveTimeout
        let customResolver = resolverForTesting
        let customCanonical = canonicalPathResolverForTesting
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?
        var activeTicket: BoundedProbeAdmission.Ticket?

        func isExpiredOrSettled() -> Bool {
            settleLock.lock()
            let done = settled
            settleLock.unlock()
            return done || DispatchTime.now() >= deadline
        }

        func finishOnce(_ result: Result<(url: URL, canonicalPath: String), Error>) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            settleLock.unlock()
            activeTimer?.cancel()
            DispatchQueue.main.async { completion(result) }
        }

        let timeoutWork = DispatchWorkItem {
            settleLock.lock()
            let ticketToRetire = activeTicket
            settleLock.unlock()
            ticketToRetire?.markTimedOut()
            finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        }
        settleLock.lock()
        timer = timeoutWork
        settleLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timeoutWork)

        ioQueue.async {
            if isExpiredOrSettled() {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            guard let ticket = resolutionAdmission.acquire(
                until: deadline,
                pathKey: url.standardizedFileURL.path,
                isCancelled: isExpiredOrSettled
            ) else {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            defer { ticket.finishPhysicalWork() }
            settleLock.lock()
            let alreadySettled = settled
            if !alreadySettled {
                activeTicket = ticket
            }
            settleLock.unlock()
            if alreadySettled || isExpiredOrSettled() {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            let resolvedResult = customResolver?(url) ?? resolveForOpening(url)
            if isExpiredOrSettled() {
                finishOnce(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            let result = resolvedResult.map { resolved in
                (url: resolved, canonicalPath: customCanonical?(resolved) ?? canonicalPhysicalPath(for: resolved))
            }
            finishOnce(result)
        }
    }

    /// Best-effort non-throwing synchronous variant.
    static func resolve(_ url: URL) -> URL {
        switch resolveForOpening(url) {
        case .success(let resolved): return resolved
        case .failure: return url
        }
    }

    /// Recovers a `DocumentReadFailure` thrown by `MarkdownDocument.init(configuration:)`,
    /// even when AppKit bridges and wraps it inside an outer `NSError`.
    static func extractDocumentReadFailure(from error: Error) -> DocumentReadFailure? {
        if let direct = error as? DocumentReadFailure { return direct }
        var current = error as NSError?
        var depth = 0
        while let item = current, depth < 8 {
            if let direct = item as? DocumentReadFailure { return direct }
            if let attempter = item.userInfo[NSRecoveryAttempterErrorKey] as? DocumentErrorRecoveryAttempter {
                return attempter.failure
            }
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return nil
    }

    /// Determines the failure kind when an NSError was copied/stripped of its recovery attempter.
    static func failureKind(for error: Error) -> FailureKind {
        if let failure = extractDocumentReadFailure(from: error) {
            return failure.incident.kind
        }
        var current = error as NSError?
        var depth = 0
        while let item = current, depth < 8 {
            if (item.domain == DocumentReadFailure.errorDomain || item.domain == NSCocoaErrorDomain),
               item.code == CocoaError.fileReadTooLarge.rawValue {
                return .fileTooLarge
            }
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return .fileRead
    }

    /// Maps an app-side document open failure to an allowlisted `IncidentReason`
    /// without storing file paths, filenames, or raw UTI strings in diagnostics.
    static func failureReason(for error: Error, url: URL?) -> IncidentReason {
        var current = error as NSError?
        var sawUnknownReadError = false
        var depth = 0
        while let item = current, depth < 8 {
            if item.domain == DocumentReadFailure.errorDomain {
                switch item.code {
                case CocoaError.fileReadTooLarge.rawValue,
                     CocoaError.fileReadCorruptFile.rawValue,
                     CocoaError.fileReadInapplicableStringEncoding.rawValue,
                     CocoaError.fileReadUnsupportedScheme.rawValue:
                    return .invalidInput
                default:
                    break
                }
            } else if item.domain == NSCocoaErrorDomain {
                switch item.code {
                case CocoaError.fileNoSuchFile.rawValue,
                     CocoaError.fileReadNoSuchFile.rawValue,
                     CocoaError.fileReadNoPermission.rawValue:
                    return .resourceUnavailable
                case CocoaError.fileReadCorruptFile.rawValue,
                     CocoaError.fileReadInapplicableStringEncoding.rawValue,
                     CocoaError.fileReadUnsupportedScheme.rawValue,
                     CocoaError.fileReadTooLarge.rawValue:
                    return .invalidInput
                case CocoaError.fileReadUnknown.rawValue:
                    sawUnknownReadError = true
                default:
                    break
                }
            } else if item.domain == NSPOSIXErrorDomain {
                switch item.code {
                case Int(ENOENT), Int(EACCES), Int(EPERM), Int(ELOOP):
                    return .resourceUnavailable
                default:
                    break
                }
            }
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }

        guard sawUnknownReadError, let url, url.isFileURL else {
            return .operationFailed
        }

        var valuesURL = url
        valuesURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isAliasFileKey,
            .contentTypeKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        guard let values = try? valuesURL.resourceValues(forKeys: keys) else {
            return FileManager.default.fileExists(atPath: url.path) ? .operationFailed : .resourceUnavailable
        }

        if values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus == .notDownloaded {
            return .resourceUnavailable
        }
        if let contentType = values.contentType, let iCloudFaultType, contentType.conforms(to: iCloudFaultType) {
            return .resourceUnavailable
        }
        if values.isDirectory == true || values.isSymbolicLink == true || values.isAliasFile == true || values.isRegularFile != true {
            return .invalidInput
        }
        if let contentType = values.contentType, !DocumentContentTypes.accepts(contentType) {
            return .invalidInput
        }
        return .operationFailed
    }

    /// Reuses an already-captured `DocumentReadFailure` incident when present (preserving
    /// `.fileTooLarge` and avoiding duplicate incidents); otherwise captures `.fileTooLarge`
    /// or `.fileRead` with a privacy-safe typed `IncidentReason`.
    static func captureOpenFailure(_ error: Error, for url: URL?, scope: UUID? = nil) -> ErrorIncident {
        if let failure = extractDocumentReadFailure(from: error) {
            return failure.incident
        }
        let kind = failureKind(for: error)
        let reason = failureReason(for: error, url: url)
        return ErrorFeedback.capture(kind, error: error, scope: scope, reason: reason)
    }

    /// Classifies failure kind and privacy-safe reason off the main thread with a bounded pool
    /// and short deadline so a disconnected volume never stalls the original open-error notice (Q35-08).
    static func classifyOpenFailureAsync(
        _ error: Error,
        for url: URL?,
        timeout: TimeInterval? = nil,
        completion: @escaping (FailureKind, IncidentReason) -> Void
    ) {
        let kind = failureKind(for: error)
        let effectiveTimeout = max(0.05, timeout ?? classificationTimeoutForTesting ?? defaultClassificationTimeout)
        let deadline = DispatchTime.now() + effectiveTimeout
        let customClassifier = failureReasonClassifierForTesting
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchWorkItem?

        func isExpiredOrSettled() -> Bool {
            settleLock.lock()
            let done = settled
            settleLock.unlock()
            return done || DispatchTime.now() >= deadline
        }

        func finishOnce(_ reason: IncidentReason) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let activeTimer = timer
            timer = nil
            settleLock.unlock()
            activeTimer?.cancel()
            DispatchQueue.main.async {
                completion(kind, reason)
            }
        }

        let timeoutWork = DispatchWorkItem {
            finishOnce(.operationFailed)
        }
        settleLock.lock()
        timer = timeoutWork
        settleLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timeoutWork)

        ioQueue.async {
            if isExpiredOrSettled() {
                finishOnce(.operationFailed)
                return
            }
            if classificationSemaphore.wait(timeout: deadline) == .timedOut {
                finishOnce(.operationFailed)
                return
            }
            defer { classificationSemaphore.signal() }
            if isExpiredOrSettled() {
                finishOnce(.operationFailed)
                return
            }
            let reason = customClassifier?(error, url) ?? failureReason(for: error, url: url)
            finishOnce(reason)
        }
    }

    /// Classifies filesystem metadata off the main thread and captures/delivers the incident on main,
    /// freezing the cached language and settings snapshot at failure time with ZERO synchronous disk
    /// I/O so a stalled preferences volume cannot block recovery UI and later language edits never
    /// mutate the failure's recorded context (R41 F-12).
    static func captureOpenFailureAsync(_ error: Error, for url: URL?, scope: UUID? = nil, completion: @escaping (ErrorIncident) -> Void) {
        if let failure = extractDocumentReadFailure(from: error) {
            if Thread.isMainThread { completion(failure.incident) }
            else { DispatchQueue.main.async { completion(failure.incident) } }
            return
        }
        let preferences = ErrorFeedback.preferenceProvider()
        let frozenUILanguage = preferences.cachedUILanguage
        let frozenSettings = preferences.cachedDiagnosticSettings
        classifyOpenFailureAsync(error, for: url) { kind, reason in
            let incident = ErrorFeedback.capture(
                kind,
                error: error,
                scope: scope,
                reason: reason,
                useCachedPreferences: true,
                frozenUILanguage: frozenUILanguage,
                frozenSettings: frozenSettings
            )
            completion(incident)
        }
    }

    /// Chooses an executable primary recovery action matching the incident's guidance:
    /// oversized documents and unrecognized-encoding files open the failed target in the
    /// user's external editor; other read failures open the file picker.
    static func recoveryAction(for incident: ErrorIncident, targetURL: URL?, chooseAnotherFile: @escaping () -> Void) -> (title: String, action: () -> Void) {
        if (incident.kind == .fileTooLarge || incident.isEncodingFailure), let targetURL, targetURL.isFileURL {
            return ("Open in External Editor", {
                openInExternalEditor(targetURL) { error in
                    // R42 F-07: Capture incident from cached preferences so displaying external-editor
                    // failure guidance never blocks the main thread on preference file I/O.
                    let failureIncident = ErrorFeedback.capture(.link, error: error, scope: incident.scope, stage: "external-editor", useCachedPreferences: true)
                    ErrorFeedback.present(failureIncident, recoveryTitle: "Copy Document Path", recovery: {
                        if !DocumentPathClipboard.copy(targetURL) {
                            // Q35-09: Keep the path locally selectable with contextual copy-failure feedback
                            // rather than opening an unrelated file picker.
                            DocumentFinderReveal.presentSelectablePathFallback(for: targetURL)
                        }
                    })
                }
            })
        }
        return ("Choose Another File", chooseAnotherFile)
    }

    static func openInExternalEditor(
        _ url: URL,
        executablePath: String = "/usr/bin/open",
        arguments: [String]? = nil,
        onFailure: ((Error?) -> Void)? = nil
    ) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executablePath)
        task.arguments = arguments ?? ["-t", url.path]
        task.terminationHandler = { process in
            guard process.terminationStatus != 0 else { return }
            // Q35-13: Record nonzero `/usr/bin/open` exit status under ExternalEditor domain
            // (matching host editor recovery) instead of mislabeling it as a POSIX errno.
            let exitError = NSError(
                domain: "com.xykong.Markdown.ExternalEditor",
                code: Int(process.terminationStatus)
            )
            DispatchQueue.main.async {
                onFailure?(exitError)
            }
        }
        do {
            try task.run()
        } catch {
            DispatchQueue.main.async {
                onFailure?(error)
            }
        }
    }

    private static func containsRelativeSegments(_ url: URL) -> Bool {
        url.pathComponents.contains("..") || url.pathComponents.contains(".")
    }

    private static func realpathURL(for url: URL) -> Result<URL, Error> {
        var resolvedPtr: UnsafeMutablePointer<CChar>?
        var err: Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { err = EINVAL; return }
            resolvedPtr = Darwin.realpath(path, nil)
            if resolvedPtr == nil { err = errno }
        }
        guard let ptr = resolvedPtr else {
            return .failure(cocoaError(forPOSIX: err))
        }
        defer { free(ptr) }
        return .success(URL(fileURLWithPath: String(cString: ptr)))
    }

    private static func cocoaError(forPOSIX code: Int32) -> NSError {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        switch code {
        case ENOENT:
            return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue,
                           userInfo: [NSUnderlyingErrorKey: underlying])
        case EACCES, EPERM:
            return NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue,
                           userInfo: [NSUnderlyingErrorKey: underlying])
        default:
            return underlying
        }
    }
}
