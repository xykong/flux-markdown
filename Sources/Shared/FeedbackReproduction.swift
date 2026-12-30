import CryptoKit
import Darwin
import Foundation

/// User-selected material only. Never placed in diagnostic history or URLs.
enum FeedbackReproduction {
    static let inputLimit = 20 * 1024 * 1024
    private static let reservedRootNamesLowercased: Set<String> = [
        "document.md", "sample.md",
        "document.mmd", "sample.mmd",
        "document.tsv", "sample.tsv",
        "diagnostics.txt", "manifest.json"
    ]

    struct Entry { let name: String; let data: Data }
    struct Snapshot { let source: String }
    struct Package {
        let entries: [Entry]
        let missing: [String]
        @discardableResult
        func writeZIP(
            to url: URL,
            shouldCancel: (() -> Bool)? = nil,
            beforeCommit: (() -> Bool)? = nil,
            compressorURL: URL = URL(fileURLWithPath: "/usr/bin/ditto"),
            destinationExpectation: DestinationExpectation = .allowOverwrite,
            selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil
        ) throws -> String {
            try writeZIPWithRevision(
                to: url,
                shouldCancel: shouldCancel,
                beforeCommit: beforeCommit,
                compressorURL: compressorURL,
                destinationExpectation: destinationExpectation,
                selfPublishedRevision: selfPublishedRevision
            ).digest
        }

        /// R44 Host F-01: Returns BOTH the staged archive SHA-256 digest AND the writer's verified
        /// post-publication `FileRevisionSnapshot?` (which is `nil` when another writer replaced or
        /// removed the destination before verification) so queued saves never credit an unrelated file.
        func writeZIPWithRevision(
            to url: URL,
            shouldCancel: (() -> Bool)? = nil,
            beforeCommit: (() -> Bool)? = nil,
            compressorURL: URL = URL(fileURLWithPath: "/usr/bin/ditto"),
            destinationExpectation: DestinationExpectation = .allowOverwrite,
            selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil
        ) throws -> (digest: String, publishedRevision: BoundedFileReader.FileRevisionSnapshot?) {
            if shouldCancel?() == true { throw CancellationError() }
            // Use the system ZIP implementation rather than maintain a custom archive format.
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("FluxMarkdown-reproduction-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: work) }
            let input = work.appendingPathComponent("input")
            try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

            var seenNormalized = Set<String>()
            for entry in entries {
                if shouldCancel?() == true { throw CancellationError() }
                let parts = entry.name.split(separator: "/", omittingEmptySubsequences: false)
                guard !parts.isEmpty,
                      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                      !entry.name.contains("\\"),
                      !entry.name.contains("\0") else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                let normalizedKey = entry.name.precomposedStringWithCanonicalMapping.lowercased()
                guard seenNormalized.insert(normalizedKey).inserted else {
                    throw CocoaError(.fileWriteFileExists)
                }
                let file = input.appendingPathComponent(entry.name)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                // Create each archive entry exclusively so case-insensitive collisions fail instead of overwriting.
                let fd: Int32 = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { errno = EINVAL; return -1 }
                    return Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard fd >= 0 else {
                    throw errno == EEXIST ? CocoaError(.fileWriteFileExists) : NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                defer { Darwin.close(fd) }
                try entry.data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                        }
                        written += n
                    }
                }
            }
            if shouldCancel?() == true { throw CancellationError() }
            let output = work.appendingPathComponent("package.zip")
            let process = Process(); process.executableURL = compressorURL
            process.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", input.path, output.path]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run()
            let deadline = Date().addingTimeInterval(20)
            while process.isRunning && Date() < deadline {
                if shouldCancel?() == true {
                    process.terminate()
                    let killDeadline = Date().addingTimeInterval(0.5)
                    while process.isRunning && Date() < killDeadline { Thread.sleep(forTimeInterval: 0.01) }
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    throw CancellationError()
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                process.terminate()
                let killDeadline = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < killDeadline { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                throw CocoaError(.fileWriteUnknown)
            }
            if shouldCancel?() == true { throw CancellationError() }
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            let archive = try BoundedFileReader.read(output, maxBytes: 25 * 1024 * 1024 - 1, rejectSymlink: true)
            let stagedDigest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
            if shouldCancel?() == true { throw CancellationError() }
            if let beforeCommit, !beforeCommit() { throw CancellationError() }
            let publishedRevision = try PrivateFileWriter.writeAtomicWithExpectation(
                archive,
                to: url,
                expectation: destinationExpectation,
                selfPublishedRevision: selfPublishedRevision
            )
            return (stagedDigest, publishedRevision)
        }
    }

    /// Descriptor-safe read of a user-selected document with `O_NOFOLLOW` + `fstat` regular-file verification.
    /// Validates BOTH raw input size and decoded UTF-8 byte count against `inputLimit` so UTF-16 files whose
    /// decoded UTF-8 exceeds 20 MiB fail fast with the size error instead of committing nil material (Q12-23).
    /// Supports cooperative cancellation so superseded or timed-out material picks abort between chunks (H35-12).
    static func document(_ url: URL, shouldCancel: (() -> Bool)? = nil) throws -> Snapshot {
        if shouldCancel?() == true { throw CancellationError() }
        // QS-12: Capture a revision-verified snapshot on a single open descriptor so an in-place
        // rewrite or truncation mid-read is rejected rather than captured as a mixed document.
        let readResult: (data: Data, revision: BoundedFileReader.FileRevisionSnapshot, changedDuringRead: Bool)
        do {
            readResult = try BoundedFileReader.readWithRevision(
                url,
                maxBytes: inputLimit,
                rejectSymlink: true,
                shouldCancel: shouldCancel
            )
        } catch let wrapped as BoundedFileReader.ReadWithRevisionError {
            throw wrapped.underlying
        }
        if readResult.changedDuringRead || UInt64(readResult.data.count) != readResult.revision.size {
            throw CocoaError(.fileReadUnknown)
        }
        let data = readResult.data
        if shouldCancel?() == true { throw CancellationError() }
        let source = try DocumentTextDecoder.decode(data).text
        if shouldCancel?() == true { throw CancellationError() }
        guard source.utf8.count <= inputLimit else {
            throw CocoaError(.fileReadTooLarge)
        }
        return Snapshot(source: source)
    }

    /// Reuses `MarkdownImageDataCollector`'s masked, container-aware CommonMark + HTML/SVG image
    /// destination stream so the reproduction picker always accepts every local image displayed in preview (S2-15, Q20-11).
    /// TSV files are rendered purely as tabular text and never invent Markdown image dependencies (Q21-11).
    static func references(
        _ source: String,
        sourceFormat: FeedbackDocumentFormat = .markdown,
        windowScope: FeedbackPreviewWindowScope = .full,
        startLineUnknown: Bool = false,
        shouldCancel: (() -> Bool)? = nil
    ) -> [String] {
        // Q30-22: Only Markdown sources use Markdown/HTML local image references; standalone `.mmd`
        // Mermaid diagrams and `.tsv` tables never invent Markdown image dependencies.
        guard sourceFormat == .markdown else { return [] }
        let beginsAtFileStart = windowScope == .full || (windowScope == .head && !startLineUnknown)
        return MarkdownImageDataCollector.extractDocumentImageDestinations(
            in: source,
            stripLeadingFrontMatter: beginsAtFileStart,
            shouldCancel: shouldCancel
        )
    }

    static func relativeName(_ reference: String) -> String? {
        // Use the exact same trailing image suffix stripper and lenient one-pass percent decoder
        // as preview resolution so encoded punctuation (`plot%231.png` -> `plot#1.png`) and stray
        // `%` characters (`100%.png`) remain selectable in reproduction archives (S5-21, Q9-21).
        let baseReference = MarkdownImageDataCollector.stripLocalImageSuffix(reference)
        let decoded = MarkdownImageDataCollector.decodePercentEscapesLenient(baseReference)
        guard !decoded.isEmpty,
              !decoded.hasPrefix("/"),
              !decoded.contains(":"),
              !decoded.contains("\\"),
              !decoded.contains("\0") else { return nil }
        let parts = decoded.split(separator: "/", omittingEmptySubsequences: false).filter { $0 != "." }
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != ".." }), decoded.utf8.count < 1024 else { return nil }
        let result = parts.joined(separator: "/")
        let normalized = result.precomposedStringWithCanonicalMapping.lowercased()
        // R45 F-10: Also check the normalized first path component against reserved root archive
        // entries (`diagnostics.txt`, `sample.*`, `document.*`) so a referenced folder like
        // `diagnostics.txt/plot.png` is rejected up front instead of failing during ZIP staging.
        let firstComponentNormalized = String(parts[0]).precomposedStringWithCanonicalMapping.lowercased()
        guard !reservedRootNamesLowercased.contains(normalized),
              !reservedRootNamesLowercased.contains(firstComponentNormalized) else { return nil }
        return result
    }

    static func prepare(
        source: String,
        mode: String,
        diagnostics: String,
        incident: UUID,
        originalURL: URL? = nil,
        resources: [URL] = [],
        provenance: String = "selected-at-report-time",
        sourceFormat: FeedbackDocumentFormat? = nil,
        windowScope: FeedbackPreviewWindowScope = .full,
        startLineOffset: Int = 0,
        startLineUnknown: Bool = false,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Package {
        if shouldCancel?() == true { throw CancellationError() }
        guard ["sample", "document"].contains(mode), resources.count <= 96 else { throw CocoaError(.fileReadTooLarge) }
        let resolvedFormat = sourceFormat ?? FeedbackDocumentFormat.infer(from: originalURL)
        let primaryName = (mode == "document" ? "document." : "sample.") + resolvedFormat.fileExtension
        var entries = [
            Entry(name: primaryName, data: Data(source.utf8)),
            Entry(name: "diagnostics.txt", data: Data(diagnostics.utf8))
        ]
        var total = entries.reduce(0) { $0 + $1.data.count }
        guard total <= inputLimit else { throw CocoaError(.fileReadTooLarge) }
        let refs = references(source, sourceFormat: resolvedFormat, windowScope: windowScope, startLineUnknown: startLineUnknown, shouldCancel: shouldCancel)
        if shouldCancel?() == true { throw CancellationError() }
        // Q33-02: Only touch the filesystem for symlink/base-directory resolution when linked
        // resources are actually requested.
        let rawBase = resources.isEmpty ? nil : originalURL?.deletingLastPathComponent().standardizedFileURL
        let canonicalBase = rawBase?.resolvingSymlinksInPath().standardizedFileURL
        var included = Set<String>()
        var includedNormalized = Set<String>(reservedRootNamesLowercased)

        for url in resources {
            if shouldCancel?() == true { throw CancellationError() }
            guard let rawBase, let canonicalBase, url.isFileURL else {
                throw CocoaError(.fileReadNoPermission)
            }
            let standardizedURL = url.standardizedFileURL
            let canonicalURL = standardizedURL.resolvingSymlinksInPath().standardizedFileURL
            guard let reference = refs.first(where: { ref in
                guard let rel = relativeName(ref) else { return false }
                let rawCandidate = rawBase.appendingPathComponent(rel).standardizedFileURL
                let canonicalCandidate = canonicalBase.appendingPathComponent(rel).standardizedFileURL
                return rawCandidate == standardizedURL || canonicalCandidate == canonicalURL
            }),
            let name = relativeName(reference) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let normalizedName = name.precomposedStringWithCanonicalMapping.lowercased()
            guard !included.contains(name), !includedNormalized.contains(normalizedName) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let components = name.split(separator: "/").map(String.init)
            // Descriptor-safe read relative to canonical base directory with O_NOFOLLOW on every segment,
            // plus pre/post `fstat` and byte-count stability validation so concurrent rewrites are never
            // archived as mixed bytes (QS-12).
            let secureRead = try BoundedFileReader.readSecure(
                relativeTo: canonicalBase,
                relativeComponents: components,
                maxBytes: inputLimit - total,
                shouldCancel: shouldCancel
            )
            let preRev = BoundedFileReader.FileRevisionSnapshot(secureRead.stat)
            let postRev = BoundedFileReader.FileRevisionSnapshot(secureRead.postStat)
            guard preRev == postRev, UInt64(secureRead.data.count) == preRev.size else {
                throw CocoaError(.fileReadUnknown)
            }
            total += secureRead.data.count
            entries.append(Entry(name: name, data: secureRead.data))
            included.insert(name)
            includedNormalized.insert(normalizedName)
        }
        let missing = refs.filter { ref in relativeName(ref).map { !included.contains($0) } ?? true }
        var manifest: [String: Any] = [
            "schema": 1,
            "incident": incident.uuidString,
            "mode": mode,
            "sourceFormat": resolvedFormat.rawValue,
            "windowScope": windowScope.rawValue,
            "provenance": provenance,
            "resourcesProvenance": "selected-at-report-time",
            "files": entries.map { ["name": $0.name, "bytes": $0.data.count] },
            "notIncludedReferences": missing
        ]
        if windowScope != .full {
            let effectiveStartLineUnknown = startLineUnknown || windowScope == .unknown
            manifest["startLineUnknown"] = effectiveStartLineUnknown
            if !effectiveStartLineUnknown && startLineOffset > 0 {
                manifest["startLineOffset"] = startLineOffset
            }
        }
        let metadata = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        guard total + metadata.count <= inputLimit else { throw CocoaError(.fileReadTooLarge) }
        entries.append(Entry(name: "manifest.json", data: metadata))
        return Package(entries: entries, missing: missing)
    }

    /// Typed result distinguishing a confirmed 20 MB budget overflow from resource/stat errors
    /// so UI never misdiagnoses a disk/validation failure as a size limit (H16-17).
    enum PackageBudgetOutcome: Equatable {
        case fits
        case exceedsLimit
        case indeterminate
    }

    /// Test seam observing whether `fitsWithinPackageBudgetDetailed` runs on the main thread (Q33-02).
    static var onBudgetCheckThreadForTesting: ((Bool) -> Void)?

    static func fitsWithinPackageBudgetDetailed(
        source: String,
        mode: String,
        diagnostics: String,
        incident: UUID,
        originalURL: URL? = nil,
        resources: [URL] = [],
        provenance: String = "selected-at-report-time",
        sourceFormat: FeedbackDocumentFormat? = nil,
        windowScope: FeedbackPreviewWindowScope = .full,
        startLineOffset: Int = 0,
        startLineUnknown: Bool = false,
        limit: Int = FeedbackReproduction.inputLimit
    ) -> PackageBudgetOutcome {
        onBudgetCheckThreadForTesting?(Thread.isMainThread)
        guard ["sample", "document"].contains(mode) else { return .indeterminate }
        guard resources.count <= 96 else { return .exceedsLimit }
        let resolvedFormat = sourceFormat ?? FeedbackDocumentFormat.infer(from: originalURL)
        let primaryName = (mode == "document" ? "document." : "sample.") + resolvedFormat.fileExtension
        let sourceBytes = source.utf8.count
        let diagBytes = diagnostics.utf8.count
        var total = sourceBytes + diagBytes
        guard total <= limit else { return .exceedsLimit }

        var fileEntries: [[String: Any]] = [
            ["name": primaryName, "bytes": sourceBytes],
            ["name": "diagnostics.txt", "bytes": diagBytes],
        ]
        let refs = references(source, sourceFormat: resolvedFormat, windowScope: windowScope, startLineUnknown: startLineUnknown)
        let rawBase = resources.isEmpty ? nil : originalURL?.deletingLastPathComponent().standardizedFileURL
        let canonicalBase = rawBase?.resolvingSymlinksInPath().standardizedFileURL
        var included = Set<String>()
        var includedNormalized = Set<String>(reservedRootNamesLowercased)

        for url in resources {
            guard let rawBase, let canonicalBase, url.isFileURL else { return .indeterminate }
            let standardizedURL = url.standardizedFileURL
            let canonicalURL = standardizedURL.resolvingSymlinksInPath().standardizedFileURL
            guard let reference = refs.first(where: { ref in
                guard let rel = relativeName(ref) else { return false }
                let rawCandidate = rawBase.appendingPathComponent(rel).standardizedFileURL
                let canonicalCandidate = canonicalBase.appendingPathComponent(rel).standardizedFileURL
                return rawCandidate == standardizedURL || canonicalCandidate == canonicalURL
            }),
            let name = relativeName(reference) else {
                return .indeterminate
            }
            let normalizedName = name.precomposedStringWithCanonicalMapping.lowercased()
            guard !included.contains(name), !includedNormalized.contains(normalizedName) else { return .indeterminate }
            let components = name.split(separator: "/").map(String.init)
            guard let statInfo = try? BoundedFileReader.statSecureNoFollow(
                relativeTo: canonicalBase,
                relativeComponents: components
            ) else {
                return .indeterminate
            }
            guard statInfo.size <= UInt64(limit - total) else { return .exceedsLimit }
            let sz = Int(statInfo.size)
            total += sz
            fileEntries.append(["name": name, "bytes": sz])
            included.insert(name)
            includedNormalized.insert(normalizedName)
        }

        let missing = refs.filter { ref in relativeName(ref).map { !included.contains($0) } ?? true }
        var manifest: [String: Any] = [
            "schema": 1,
            "incident": incident.uuidString,
            "mode": mode,
            "sourceFormat": resolvedFormat.rawValue,
            "windowScope": windowScope.rawValue,
            "provenance": provenance,
            "resourcesProvenance": "selected-at-report-time",
            "files": fileEntries,
            "notIncludedReferences": missing
        ]
        if windowScope != .full {
            let effectiveStartLineUnknown = startLineUnknown || windowScope == .unknown
            manifest["startLineUnknown"] = effectiveStartLineUnknown
            if !effectiveStartLineUnknown && startLineOffset > 0 {
                manifest["startLineOffset"] = startLineOffset
            }
        }
        guard let metadata = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) else {
            return .indeterminate
        }
        return total + metadata.count <= limit ? .fits : .exceedsLimit
    }

    /// Computes the exact package input budget including `manifest.json` and selected resources
    /// using the same schema as `prepare(...)` so oversized-draft prompts never offer a ZIP that
    /// cannot fit at the exact boundary (H14-14).
    static func fitsWithinPackageBudget(
        source: String,
        mode: String,
        diagnostics: String,
        incident: UUID,
        originalURL: URL? = nil,
        resources: [URL] = [],
        provenance: String = "selected-at-report-time",
        sourceFormat: FeedbackDocumentFormat? = nil,
        windowScope: FeedbackPreviewWindowScope = .full,
        startLineOffset: Int = 0,
        startLineUnknown: Bool = false,
        limit: Int = FeedbackReproduction.inputLimit
    ) -> Bool {
        fitsWithinPackageBudgetDetailed(
            source: source,
            mode: mode,
            diagnostics: diagnostics,
            incident: incident,
            originalURL: originalURL,
            resources: resources,
            provenance: provenance,
            sourceFormat: sourceFormat,
            windowScope: windowScope,
            startLineOffset: startLineOffset,
            startLineUnknown: startLineUnknown,
            limit: limit
        ) == .fits
    }
}

/// Ephemeral native context; never persisted with the diagnostic incident.
struct FeedbackMaterialContext {
    let document: String?
    let sample: String?
    let originalURL: URL?
    let provenance: String
    var displayName: String? = nil
    var startLineOffset: Int = 0
    var mode: String = "document"
    var sourceFormat: FeedbackDocumentFormat = .markdown
    var windowScope: FeedbackPreviewWindowScope = .full
    var startLineUnknown: Bool = false

    private static let refPattern = try? NSRegularExpression(pattern: #"\\(?:eqref|ref)\{([^{}]+)\}"#)
    private static let labelPattern = try? NSRegularExpression(pattern: #"\\label\{([^{}]+)\}"#)
    private static let formulaPattern = try? NSRegularExpression(pattern: #"(?s)\$\$.*?\$\$|\\\[.*?\\\]|\\\(.*?\\\)|\$[^$\n]+\$|(?m)^```(?:math|latex|tex)[^\n]*\n.*?^```"#)

    /// Extracts ordered unique referenced equation labels (`\ref{...}` / `\eqref{...}`) from a short excerpt.
    static func extractReferenceLabels(from fragment: String) -> [String] {
        guard (fragment.contains("\\ref{") || fragment.contains("\\eqref{")),
              let refs = refPattern else { return [] }
        var ordered: [String] = []
        var seen = Set<String>()
        for match in refs.matches(in: fragment, range: NSRange(fragment.startIndex..., in: fragment)) {
            guard let range = Range(match.range(at: 1), in: fragment) else { continue }
            let label = String(fragment[range])
            if seen.insert(label).inserted {
                ordered.append(label)
            }
        }
        return ordered
    }

    /// Appends referenced formula definitions from a pre-built bounded label index within the 6,000-byte budget.
    static func appendReferenceContext(_ fragment: String, labels: [String], index: [String: String]) -> String {
        guard !labels.isEmpty, !index.isEmpty else { return fragment }
        var result = fragment
        for label in labels {
            guard let formula = index[label], !result.contains(formula) else { continue }
            if result.utf8.count + formula.utf8.count + 2 <= 6000 {
                result += "\n\n" + formula
            }
        }
        return result
    }

    /// Builds a bounded `label -> formula` index in a single pass with scan-count and wall-clock caps (R62 Q-F11).
    static func buildBoundedLabeledFormulaIndex(
        in document: String,
        maxScannedFormulas: Int = 2000,
        budgetSeconds: TimeInterval = 0.25
    ) -> [String: String] {
        LineIndex.referenceFormulaScanCountForTesting &+= 1
        if Thread.isMainThread {
            LineIndex.referenceFormulaScanRanOnMainThreadForTesting = true
        }
        guard document.contains("\\label{"),
              let formulas = formulaPattern,
              let labelRe = labelPattern else {
            return [:]
        }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, budgetSeconds)
        var map: [String: String] = [:]
        var scanned = 0
        formulas.enumerateMatches(in: document, range: NSRange(document.startIndex..., in: document)) { match, _, stop in
            scanned += 1
            if scanned > maxScannedFormulas || (scanned % 64 == 0 && ProcessInfo.processInfo.systemUptime >= deadline) {
                stop.pointee = true
                return
            }
            guard let match, let range = Range(match.range, in: document) else { return }
            let slice = document[range]
            guard slice.contains("\\label{"), slice.utf8.count <= 6000 else { return }
            let formula = String(slice)
            for lm in labelRe.matches(in: formula, range: NSRange(formula.startIndex..., in: formula)) {
                guard let lr = Range(lm.range(at: 1), in: formula) else { continue }
                let label = String(formula[lr])
                if map[label] == nil {
                    map[label] = formula
                }
            }
        }
        return map
    }

    private static func withReferenceContext(_ fragment: String, document: String) -> String {
        let labels = extractReferenceLabels(from: fragment)
        guard !labels.isEmpty else { return fragment }
        let index = buildBoundedLabeledFormulaIndex(in: document)
        return appendReferenceContext(fragment, labels: labels, index: index)
    }

    /// Slices 1-based inclusive line range `[first...last]` in a single pass without splitting the entire document.
    /// Recognizes LF (`\n`), CRLF (`\r\n`), and bare CR (`\r`) line endings uniformly (S5-09).
    private static func sliceLines(in document: String, first: Int, last: Int) -> String? {
        guard first >= 1, last >= first else { return nil }
        let utf8 = document.utf8
        var currentLine = 1
        var rangeStart: String.Index? = (first == 1) ? document.startIndex : nil
        var rangeEnd: String.Index? = nil
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == 0x0A || b == 0x0D { // '\n' or '\r' (CRLF or bare CR)
                if currentLine == last {
                    rangeEnd = idx
                    break
                }
                let nextIdx: String.Index
                let after = utf8.index(after: idx)
                if b == 0x0D && after < utf8.endIndex && utf8[after] == 0x0A {
                    nextIdx = utf8.index(after: after)
                } else {
                    nextIdx = after
                }
                currentLine += 1
                if currentLine == first {
                    rangeStart = nextIdx
                }
                idx = nextIdx
            } else {
                idx = utf8.index(after: idx)
            }
        }
        guard let start = rangeStart else { return nil }
        if rangeEnd == nil {
            guard currentLine == last else { return nil }
            rangeEnd = document.endIndex
        }
        return String(document[start..<rangeEnd!])
    }

    private static func lineCount(in document: String) -> Int {
        guard !document.isEmpty else { return 0 }
        let utf8 = document.utf8
        var count = 1
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            let b = utf8[idx]
            let after = utf8.index(after: idx)
            if b == 0x0A {
                count += 1
                idx = after
            } else if b == 0x0D {
                count += 1
                idx = (after < utf8.endIndex && utf8[after] == 0x0A) ? utf8.index(after: after) : after
            } else {
                idx = after
            }
        }
        return count
    }

    static func selectedAtReportTime(
        document: String,
        url: URL?
    ) -> Self {
        Self(
            document: document.utf8.count <= FeedbackReproduction.inputLimit ? document : nil,
            sample: nil,
            originalURL: url,
            provenance: "selected-at-report-time",
            startLineOffset: 0,
            sourceFormat: FeedbackDocumentFormat.infer(from: url),
            windowScope: .full,
            startLineUnknown: false
        )
    }

    /// Lazily populated sparse-checkpoint 1-based line index for one immutable document snapshot
    /// (R42 F-17, R59 Q-F06). Scans only as far as the highest requested line and stores one
    /// checkpoint every `checkpointStride` lines so even 16M-newline documents allocate kilobytes
    /// instead of hundreds of megabytes and never stall the main thread on early-line errors.
    final class LineIndex {
        let document: String
        private static let checkpointStride = 1024
        private let lock = NSLock()
        /// Checkpoint `k` stores the start index of 1-based line `(k * checkpointStride) + 1`.
        private var checkpoints: [String.Index] = []
        /// 1-based line number reached by `scanCursor` (which sits at the start of `scannedLineNumber`).
        private var scannedLineNumber: Int = 0
        private var scanCursor: String.Index
        private var finishedScan: Bool
        private var totalLinesCount: Int = 0

        /// Test-only counter tracking `LineIndex` allocations on immutable snapshots.
        nonisolated(unsafe) static var scanCountForTesting: Int = 0
        /// Test-only counters observing whole-document formula reference scans (R62 Q-F11).
        nonisolated(unsafe) static var referenceFormulaScanCountForTesting: Int = 0
        nonisolated(unsafe) static var referenceFormulaScanRanOnMainThreadForTesting: Bool = false

        private static let referenceIndexQueue = DispatchQueue(
            label: "com.xykong.Markdown.FeedbackReferenceIndex",
            qos: .utility
        )
        private var labeledFormulasCache: [String: String]?
        private var referenceIndexInFlight = false
        private var referenceIndexWaiters: [([String: String]) -> Void] = []

        func cachedLabeledFormulasIfReady() -> [String: String]? {
            lock.lock()
            defer { lock.unlock() }
            return labeledFormulasCache
        }

        /// Builds or reuses the bounded labeled-formula index ONCE off the main thread per frozen
        /// document snapshot so recording renderer formula errors never stalls the UI thread (R62 Q-F11).
        func loadLabeledFormulasAsync(
            maxScannedFormulas: Int = 2000,
            budgetSeconds: TimeInterval = 0.25,
            completion: @escaping ([String: String]) -> Void
        ) {
            lock.lock()
            if let ready = labeledFormulasCache {
                lock.unlock()
                if Thread.isMainThread { completion(ready) }
                else { DispatchQueue.main.async { completion(ready) } }
                return
            }
            referenceIndexWaiters.append(completion)
            if referenceIndexInFlight {
                lock.unlock()
                return
            }
            referenceIndexInFlight = true
            let doc = document
            lock.unlock()

            Self.referenceIndexQueue.async { [weak self] in
                let built = FeedbackMaterialContext.buildBoundedLabeledFormulaIndex(
                    in: doc,
                    maxScannedFormulas: maxScannedFormulas,
                    budgetSeconds: budgetSeconds
                )
                guard let self else { return }
                self.lock.lock()
                self.labeledFormulasCache = built
                self.referenceIndexInFlight = false
                let waiters = self.referenceIndexWaiters
                self.referenceIndexWaiters.removeAll()
                self.lock.unlock()
                DispatchQueue.main.async {
                    for cb in waiters { cb(built) }
                }
            }
        }

        init(document: String) {
            Self.scanCountForTesting &+= 1
            self.document = document
            self.scanCursor = document.startIndex
            if document.isEmpty {
                self.finishedScan = true
                self.totalLinesCount = 0
            } else {
                self.finishedScan = false
                self.scannedLineNumber = 1
                self.checkpoints = [document.startIndex]
            }
        }

        /// Exposed for regression testing bounded checkpoint allocation on newline-heavy files (R59 Q-F06).
        internal var storedCheckpointCountForTesting: Int {
            lock.lock()
            defer { lock.unlock() }
            return checkpoints.count
        }

        /// Advances the lazy checkpoint scan ONLY up to `targetLine` (or EOF if `targetLine == nil`).
        private func advanceScanLocked(upToLine targetLine: Int?) {
            guard !finishedScan else { return }
            let utf8 = document.utf8
            var idx = scanCursor
            var curLine = scannedLineNumber
            while idx < utf8.endIndex {
                if let targetLine, curLine > targetLine {
                    break
                }
                let b = utf8[idx]
                if b == 0x0A || b == 0x0D {
                    let after = utf8.index(after: idx)
                    let nextIdx = (b == 0x0D && after < utf8.endIndex && utf8[after] == 0x0A)
                        ? utf8.index(after: after)
                        : after
                    curLine += 1
                    if (curLine - 1) % Self.checkpointStride == 0 {
                        checkpoints.append(nextIdx)
                    }
                    idx = nextIdx
                } else {
                    idx = utf8.index(after: idx)
                }
            }
            scanCursor = idx
            scannedLineNumber = curLine
            if idx >= utf8.endIndex {
                finishedScan = true
                totalLinesCount = curLine
            }
        }

        /// Returns `min(actualLineCount, requested)` while scanning at most up to `requested` lines,
        /// avoiding an EOF scan when clamping wrapped virtual line ranges (R59 Q-F06).
        func clampedLastLine(requested: Int) -> Int {
            guard requested > 0 else { return 0 }
            lock.lock()
            defer { lock.unlock() }
            if document.isEmpty { return 0 }
            advanceScanLocked(upToLine: requested)
            if finishedScan {
                return min(totalLinesCount, requested)
            }
            return requested
        }

        var lineCount: Int {
            lock.lock()
            defer { lock.unlock() }
            advanceScanLocked(upToLine: nil)
            return totalLinesCount
        }

        func sliceLines(first: Int, last: Int, maxUTF8Bytes: Int? = nil) -> String? {
            guard first >= 1, last >= first else { return nil }
            lock.lock()
            if document.isEmpty {
                lock.unlock()
                return nil
            }
            // Advance lazy checkpoints at most up to `last` (stops early on near-top errors!).
            advanceScanLocked(upToLine: last)
            if finishedScan && last > totalLinesCount {
                lock.unlock()
                return nil
            }
            let cpIdx = (first - 1) / Self.checkpointStride
            guard cpIdx < checkpoints.count else {
                lock.unlock()
                return nil
            }
            let cpStart = checkpoints[cpIdx]
            let cpLine = (cpIdx * Self.checkpointStride) + 1
            lock.unlock()

            let utf8 = document.utf8
            var curLine = cpLine
            var idx = cpStart
            var sliceStart: String.Index? = (curLine == first) ? idx : nil
            var sliceEnd: String.Index?

            while idx < utf8.endIndex {
                let b = utf8[idx]
                if b == 0x0A || b == 0x0D {
                    if curLine == last {
                        sliceEnd = idx
                        break
                    }
                    let after = utf8.index(after: idx)
                    idx = (b == 0x0D && after < utf8.endIndex && utf8[after] == 0x0A)
                        ? utf8.index(after: after)
                        : after
                    curLine += 1
                    if curLine == first {
                        sliceStart = idx
                    }
                } else {
                    idx = utf8.index(after: idx)
                }
            }
            if curLine == last && sliceEnd == nil {
                sliceEnd = utf8.endIndex
            }
            guard let start = sliceStart, let end = sliceEnd else { return nil }
            if let maxUTF8Bytes {
                let dist = document.utf8.distance(from: start, to: end)
                if dist > maxUTF8Bytes { return nil }
            }
            return String(document[start..<end])
        }
    }

    static func captured(
        document: String,
        url: URL?,
        first: Int?,
        last: Int?,
        startLineOffset: Int = 0,
        virtualWrapperLeadingLines: Int = 0,
        virtualWrapperTrailingLines: Int = 0,
        sourceFormat: FeedbackDocumentFormat? = nil,
        windowScope: FeedbackPreviewWindowScope = .full,
        startLineUnknown: Bool = false,
        lineIndex: LineIndex? = nil,
        includeReferenceContextSynchronously: Bool = true
    ) -> Self {
        var sample: String?
        let safeOffset = startLineUnknown ? 0 : max(0, startLineOffset)
        if let first, let last, last >= first, last - first < 100 {
            var localFirst = first - safeOffset - max(0, virtualWrapperLeadingLines)
            var localLast = last - safeOffset - max(0, virtualWrapperLeadingLines)
            if virtualWrapperLeadingLines > 0 || virtualWrapperTrailingLines > 0 {
                // Clamp wrapped virtual ranges (e.g. standalone `.mmd` wrapped in ```mermaid ... ```)
                // to the actual original document line interval [1...totalLines] without forcing
                // an EOF scan on newline-heavy documents (S5-25, R59 Q-F06).
                if let lineIndex {
                    let clampedLast = lineIndex.clampedLastLine(requested: max(1, localLast))
                    if clampedLast > 0 {
                        localFirst = max(1, localFirst)
                        localLast = min(clampedLast, localLast)
                    }
                } else {
                    let totalLines = lineCount(in: document)
                    if totalLines > 0 {
                        localFirst = max(1, localFirst)
                        localLast = min(totalLines, localLast)
                    }
                }
            }
            // Q30-23 & R42 F-17: Use cached O(1) line index with pre-slice 6000-byte check when provided.
            if localFirst > 0, localLast >= localFirst {
                let sliced: String?
                if let lineIndex {
                    sliced = lineIndex.sliceLines(first: localFirst, last: localLast, maxUTF8Bytes: 6000)
                } else if let raw = sliceLines(in: document, first: localFirst, last: localLast), raw.utf8.count <= 6000 {
                    sliced = raw
                } else {
                    sliced = nil
                }
                if let value = sliced {
                    if includeReferenceContextSynchronously {
                        if let cached = lineIndex?.cachedLabeledFormulasIfReady() {
                            let labels = FeedbackMaterialContext.extractReferenceLabels(from: value)
                            sample = FeedbackMaterialContext.appendReferenceContext(value, labels: labels, index: cached)
                        } else {
                            sample = FeedbackMaterialContext.withReferenceContext(value, document: document)
                        }
                    } else if let cached = lineIndex?.cachedLabeledFormulasIfReady() {
                        let labels = FeedbackMaterialContext.extractReferenceLabels(from: value)
                        sample = FeedbackMaterialContext.appendReferenceContext(value, labels: labels, index: cached)
                    } else {
                        sample = value
                    }
                }
            }
        }
        return Self(
            document: document.utf8.count <= FeedbackReproduction.inputLimit ? document : nil,
            sample: sample,
            originalURL: url,
            provenance: "captured-render-input",
            startLineOffset: safeOffset,
            sourceFormat: sourceFormat ?? FeedbackDocumentFormat.infer(from: url),
            windowScope: windowScope,
            startLineUnknown: startLineUnknown
        )
    }
}
