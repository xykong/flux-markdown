import AppKit
import Foundation
import UniformTypeIdentifiers

/// Single source of truth for readable Markdown/TSV content types shared by
/// `MarkdownDocument` (`DocumentGroup`) and `WelcomeView`'s open panel.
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

    /// Supported filename extensions (matches `LinkNavigation.documentExtensions`).
    static let supportedExtensions: [String] = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mkdown", "mdwn",
        "mdx", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "tsv",
    ]

    /// Content types accepted by SwiftUI's `PlatformDocumentController` and `NSOpenPanel`.
    /// Includes all declared UTIs plus every LaunchServices/dynamic UTI mapped to a
    /// supported extension — even when a third-party app (e.g., Microsoft Word's
    /// `public.markdown`) omits `public.plain-text` conformance — plus `.plainText`.
    static var readableContentTypes: [UTType] {
        var result: [UTType] = []
        var seen = Set<String>()
        func append(_ type: UTType?) {
            guard let type, seen.insert(type.identifier).inserted else { return }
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
        append(.plainText)
        return result
    }

    static func accepts(_ contentType: UTType) -> Bool {
        readableContentTypes.contains { contentType.conforms(to: $0) }
    }
}

/// Shared URL normalization and failure classification for app-side document opens.
enum DocumentOpenSupport {
    private static let iCloudFaultType = UTType("com.apple.icloud-file-fault")

    /// Resolves POSIX symlinks (absolute, relative, chained) and Finder aliases so
    /// `NSDocumentController.openDocument(withContentsOf:)` does not reject them as
    /// `public.symlink` / `com.apple.alias-file` with `NSCocoaErrorDomain:256 → 256`.
    /// Returns an explicit error for unresolvable broken aliases or symlink loops.
    static func resolveForOpening(_ url: URL) -> Result<URL, Error> {
        guard url.isFileURL else { return .success(url) }
        let standardized = url.standardizedFileURL
        do {
            let resolved = try URL(resolvingAliasFileAt: standardized, options: [.withoutUI, .withoutMounting])
            return .success(resolved.standardizedFileURL)
        } catch {
            return .failure(error)
        }
    }

    /// Best-effort non-throwing variant for background/restoration callers.
    static func resolve(_ url: URL) -> URL {
        switch resolveForOpening(url) {
        case .success(let resolved): return resolved
        case .failure: return url.isFileURL ? url.standardizedFileURL : url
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

    /// Maps an app-side document open failure to an allowlisted `IncidentReason`
    /// without storing file paths, filenames, or raw UTI strings in diagnostics.
    static func failureReason(for error: Error, url: URL?) -> IncidentReason {
        var current = error as NSError?
        var sawUnknownReadError = false
        var depth = 0
        while let item = current, depth < 8 {
            if item.domain == NSCocoaErrorDomain {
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

        if isICloudStub(url) {
            return .resourceUnavailable
        }

        var valuesURL = url
        valuesURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey, .contentTypeKey]
        guard let values = try? valuesURL.resourceValues(forKeys: keys) else {
            return FileManager.default.fileExists(atPath: url.path) ? .operationFailed : .resourceUnavailable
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
    /// `.fileTooLarge` and avoiding duplicate incidents); otherwise captures a `.fileRead`
    /// incident with a privacy-safe typed `IncidentReason`.
    static func captureOpenFailure(_ error: Error, for url: URL?, scope: UUID? = nil) -> ErrorIncident {
        if let failure = extractDocumentReadFailure(from: error) {
            return failure.incident
        }
        let reason = failureReason(for: error, url: url)
        return ErrorFeedback.capture(.fileRead, error: error, scope: scope, reason: reason)
    }

    private static func isICloudStub(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".") && name.hasSuffix(".icloud")
    }
}
