import Darwin
import Foundation

/// User-selected material only. Never placed in diagnostic history or URLs.
enum FeedbackReproduction {
    static let inputLimit = 20 * 1024 * 1024
    private static let reservedRootNamesLowercased: Set<String> = [
        "document.md", "sample.md", "diagnostics.txt", "manifest.json"
    ]

    struct Entry { let name: String; let data: Data }
    struct Snapshot { let source: String }
    struct Package {
        let entries: [Entry]
        let missing: [String]
        func writeZIP(
            to url: URL,
            shouldCancel: (() -> Bool)? = nil,
            compressorURL: URL = URL(fileURLWithPath: "/usr/bin/ditto")
        ) throws {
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
            try PrivateFileWriter.writeAtomic(archive, to: url)
        }
    }

    /// Descriptor-safe read of a user-selected document with `O_NOFOLLOW` + `fstat` regular-file verification.
    static func document(_ url: URL) throws -> Snapshot {
        let data = try BoundedFileReader.read(url, maxBytes: inputLimit, rejectSymlink: true)
        let source = try DocumentTextDecoder.decode(data).text
        return Snapshot(source: source)
    }

    /// Includes explicit inline, HTML and reference-definition image destinations.
    /// Conservative parser: unsupported forms remain listed in the document, never guessed by directory scanning.
    static func references(_ source: String) -> [String] {
        let patterns = [#"!\[[^\]\r\n]*\]\(\s*<?([^\s<>\)]+)>?(?:\s+[^\)]*)?\)"#,
                        #"(?mi)^\s{0,3}\[[^\]\r\n]+\]:\s*<?([^\s<>]+)>?"#,
                        #"(?i)<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["']"#]
        var found = Set<String>()
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                if let range = Range(match.range(at: 1), in: source) { found.insert(String(source[range])) }
            }
        }
        return found.sorted()
    }

    static func relativeName(_ reference: String) -> String? {
        guard let decoded = reference.removingPercentEncoding,
              !decoded.isEmpty,
              !decoded.hasPrefix("/"),
              !decoded.contains(":"),
              !decoded.contains("\\"),
              !decoded.contains("\0"),
              !decoded.contains("#"),
              !decoded.contains("?") else { return nil }
        let parts = decoded.split(separator: "/", omittingEmptySubsequences: false).filter { $0 != "." }
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != ".." }), decoded.utf8.count < 1024 else { return nil }
        let result = parts.joined(separator: "/")
        let normalized = result.precomposedStringWithCanonicalMapping.lowercased()
        guard !reservedRootNamesLowercased.contains(normalized) else { return nil }
        return result
    }

    static func prepare(
        source: String,
        mode: String,
        diagnostics: String,
        incident: UUID,
        originalURL: URL? = nil,
        resources: [URL] = [],
        provenance: String = "selected-at-report-time"
    ) throws -> Package {
        guard ["sample", "document"].contains(mode), resources.count <= 96 else { throw CocoaError(.fileReadTooLarge) }
        var entries = [
            Entry(name: mode == "document" ? "document.md" : "sample.md", data: Data(source.utf8)),
            Entry(name: "diagnostics.txt", data: Data(diagnostics.utf8))
        ]
        var total = entries.reduce(0) { $0 + $1.data.count }
        guard total <= inputLimit else { throw CocoaError(.fileReadTooLarge) }
        let refs = references(source)
        let rawBase = originalURL?.deletingLastPathComponent().standardizedFileURL
        let canonicalBase = rawBase?.resolvingSymlinksInPath().standardizedFileURL
        var included = Set<String>()
        var includedNormalized = Set<String>(reservedRootNamesLowercased)

        for url in resources {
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
            // Descriptor-safe read relative to canonical base directory with O_NOFOLLOW on every segment.
            let secureRead = try BoundedFileReader.readSecure(
                relativeTo: canonicalBase,
                relativeComponents: components,
                maxBytes: inputLimit - total
            )
            total += secureRead.data.count
            entries.append(Entry(name: name, data: secureRead.data))
            included.insert(name)
            includedNormalized.insert(normalizedName)
        }
        let missing = refs.filter { ref in relativeName(ref).map { !included.contains($0) } ?? true }
        let manifest: [String: Any] = [
            "schema": 1,
            "incident": incident.uuidString,
            "mode": mode,
            "provenance": provenance,
            "resourcesProvenance": "selected-at-report-time",
            "files": entries.map { ["name": $0.name, "bytes": $0.data.count] },
            "notIncludedReferences": missing
        ]
        let metadata = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        guard total + metadata.count <= inputLimit else { throw CocoaError(.fileReadTooLarge) }
        entries.append(Entry(name: "manifest.json", data: metadata))
        return Package(entries: entries, missing: missing)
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

    private static func withReferenceContext(_ fragment: String, document: String) -> String {
        guard let refs = try? NSRegularExpression(pattern: #"\\(?:eqref|ref)\{([^{}]+)\}"#),
              let formulas = try? NSRegularExpression(pattern: #"(?s)\$\$.*?\$\$|\\\[.*?\\\]|\\\(.*?\\\)|\$[^$\n]+\$|(?m)^```(?:math|latex|tex)[^\n]*\n.*?^```"#) else { return fragment }
        let matches = refs.matches(in: fragment, range: NSRange(fragment.startIndex..., in: fragment))
        let labels = Set(matches.compactMap { Range($0.range(at: 1), in: fragment).map { String(fragment[$0]) } })
        var result = fragment
        for match in formulas.matches(in: document, range: NSRange(document.startIndex..., in: document)) {
            guard let range = Range(match.range, in: document) else { continue }
            let formula = String(document[range])
            guard labels.contains(where: { formula.contains("\\label{" + $0 + "}") }), !result.contains(formula) else { continue }
            if result.utf8.count + formula.utf8.count + 2 <= 6000 { result += "\n\n" + formula }
        }
        return result
    }

    static func captured(
        document: String,
        url: URL?,
        first: Int?,
        last: Int?,
        startLineOffset: Int = 0
    ) -> Self {
        var sample: String?
        let safeOffset = max(0, startLineOffset)
        if let first, let last, last >= first, last - first < 100 {
            let localFirst = first - safeOffset
            let localLast = last - safeOffset
            if localFirst > 0, localLast >= localFirst, localLast <= 1_000_000 {
                let lines = document.components(separatedBy: "\n")
                if localLast <= lines.count {
                    let value = lines[(localFirst - 1)..<localLast].joined(separator: "\n")
                    if value.utf8.count <= 6000 {
                        sample = FeedbackMaterialContext.withReferenceContext(value, document: document)
                    }
                }
            }
        }
        return Self(
            document: document.utf8.count <= FeedbackReproduction.inputLimit ? document : nil,
            sample: sample,
            originalURL: url,
            provenance: "captured-render-input",
            startLineOffset: safeOffset
        )
    }
}
