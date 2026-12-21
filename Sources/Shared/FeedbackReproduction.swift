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
    /// Strict O(N) forward-only parser: never rescans suffixes on unmatched openers and supports cancellation.
    static func references(_ source: String, shouldCancel: (() -> Bool)? = nil) -> [String] {
        let units = Array(source.utf16)
        let count = units.count
        var found = Set<String>()
        var i = 0
        var atLineStart = true
        var leadingSpaces = 0
        var steps = 0
        var nextGTCached = -1
        var noGTToEnd = false

        @inline(__always) func isWS(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 }
        @inline(__always) func isNewline(_ u: UInt16) -> Bool { u == 0x0A || u == 0x0D }
        @inline(__always) func isAnyWS(_ u: UInt16) -> Bool { isWS(u) || isNewline(u) || u == 0x0C }
        @inline(__always) func slice(_ a: Int, _ b: Int) -> String {
            String(decoding: units[a..<b], as: UTF16.self)
        }

        while i < count {
            steps += 1
            if (steps & 4095) == 0, shouldCancel?() == true { return [] }
            let u = units[i]

            if isNewline(u) {
                atLineStart = true
                leadingSpaces = 0
                i += 1
                continue
            }

            // 1. Reference definition at start of line (0-3 leading spaces): `[label]: <dest>` or `[label]: dest`
            if atLineStart {
                if u == 0x20 && leadingSpaces < 3 {
                    leadingSpaces += 1
                    i += 1
                    continue
                }
                atLineStart = false
                if u == 0x5B { // '['
                    var j = i + 1
                    while j < count && !isNewline(units[j]) && units[j] != 0x5D && units[j] != 0x5B {
                        j += 1
                    }
                    if j > i + 1, j + 1 < count, units[j] == 0x5D, units[j + 1] == 0x3A { // "]:"
                        var k = j + 2
                        while k < count && isWS(units[k]) { k += 1 }
                        if k < count && !isNewline(units[k]) {
                            let destStart: Int
                            let destEnd: Int
                            if units[k] == 0x3C { // '<'
                                destStart = k + 1
                                var m = destStart
                                while m < count && !isAnyWS(units[m]) && units[m] != 0x3E && units[m] != 0x3C {
                                    m += 1
                                }
                                destEnd = m
                                i = (m < count && units[m] == 0x3E) ? m + 1 : m
                            } else {
                                destStart = k
                                var m = destStart
                                while m < count && !isAnyWS(units[m]) && units[m] != 0x3C && units[m] != 0x3E {
                                    m += 1
                                }
                                destEnd = m
                                i = m
                            }
                            if destEnd > destStart {
                                found.insert(slice(destStart, destEnd))
                            }
                            continue
                        }
                    }
                    // Advance monotonically past the failed '[' without revisiting inner bytes.
                    i += 1
                    continue
                }
            }

            // 2. Inline Markdown image: `![alt](dest ...)` (strictly single-line alt, bounded monotonic advance)
            if u == 0x21, i + 1 < count, units[i + 1] == 0x5B { // "!["
                var j = i + 2
                while j < count && !isNewline(units[j]) && units[j] != 0x5D {
                    // Restart monotonically if another `![` appears before `]`
                    if units[j] == 0x21 && j + 1 < count && units[j + 1] == 0x5B {
                        break
                    }
                    j += 1
                }
                if j < count && units[j] == 0x5D && j + 1 < count && units[j + 1] == 0x28 { // "]("
                    var k = j + 2
                    while k < count && isAnyWS(units[k]) { k += 1 }
                    if k < count {
                        let destStart: Int
                        let destEnd: Int
                        var m: Int
                        if units[k] == 0x3C { // '<'
                            destStart = k + 1
                            m = destStart
                            while m < count && !isAnyWS(units[m]) && units[m] != 0x3E && units[m] != 0x3C && units[m] != 0x29 {
                                m += 1
                            }
                            destEnd = m
                            if m < count && units[m] == 0x3E { m += 1 }
                        } else {
                            destStart = k
                            m = destStart
                            while m < count && !isAnyWS(units[m]) && units[m] != 0x3C && units[m] != 0x3E && units[m] != 0x29 {
                                m += 1
                            }
                            destEnd = m
                        }
                        // Scan forward for closing ')' on this tag (bounded to 1024 units past destEnd).
                        let closeLimit = min(count, m + 1024)
                        var closeIdx = m
                        while closeIdx < closeLimit && units[closeIdx] != 0x29 && !isNewline(units[closeIdx]) {
                            closeIdx += 1
                        }
                        if destEnd > destStart && closeIdx < closeLimit && units[closeIdx] == 0x29 {
                            found.insert(slice(destStart, destEnd))
                            i = closeIdx + 1
                            continue
                        }
                        i = max(i + 2, m)
                        continue
                    }
                }
                // Advance monotonically to j so unmatched `![` openers never rescan the same line suffix.
                i = max(i + 2, j)
                continue
            }

            // 3. HTML `<img ... src="..." >` (monotonic tag scan with cached nextGT so unterminated tags never swallow subsequent Markdown or rescan suffixes)
            if u == 0x3C, i + 4 < count { // '<'
                let c1 = units[i + 1] | 0x20
                let c2 = units[i + 2] | 0x20
                let c3 = units[i + 3] | 0x20
                let c4 = units[i + 4]
                if c1 == 0x69 && c2 == 0x6D && c3 == 0x67 && (isAnyWS(c4) || c4 == 0x2F) { // "<img"
                    if nextGTCached < i + 4 && !noGTToEnd {
                        var scan = i + 4
                        var foundGT = -1
                        while scan < count {
                            steps += 1
                            if (steps & 4095) == 0, shouldCancel?() == true { return [] }
                            if units[scan] == 0x3E { foundGT = scan; break }
                            scan += 1
                        }
                        if foundGT >= 0 {
                            nextGTCached = foundGT
                        } else {
                            noGTToEnd = true
                        }
                    }
                    if noGTToEnd || nextGTCached - i >= 32768 {
                        // Unterminated `<img` with no closing `>` within tag cap: skip opener in O(1) without swallowing later Markdown.
                        i += 4
                        continue
                    }
                    var j = i + 4
                    let tagLimit = min(count, i + 32768)
                    var restartedAt: Int? = nil
                    var closed = false
                    while j < tagLimit {
                        steps += 1
                        if (steps & 4095) == 0, shouldCancel?() == true { return [] }
                        let ch = units[j]
                        if ch == 0x3E { // '>'
                            j += 1
                            closed = true
                            break
                        }
                        if ch == 0x3C { // unquoted '<' starts a new tag; restart here without rescanning
                            restartedAt = j
                            break
                        }
                        if isAnyWS(ch) || ch == 0x2F {
                            j += 1
                            continue
                        }
                        // Read attribute name
                        let nameStart = j
                        while j < tagLimit && !isAnyWS(units[j]) && units[j] != 0x3D && units[j] != 0x3E && units[j] != 0x3C && units[j] != 0x2F {
                            j += 1
                        }
                        let nameEnd = j
                        let isSrc = (nameEnd - nameStart == 3)
                            && ((units[nameStart] | 0x20) == 0x73)
                            && ((units[nameStart + 1] | 0x20) == 0x72)
                            && ((units[nameStart + 2] | 0x20) == 0x63)
                        while j < tagLimit && isAnyWS(units[j]) { j += 1 }
                        if j < tagLimit && units[j] == 0x3D { // '='
                            j += 1
                            while j < tagLimit && isAnyWS(units[j]) { j += 1 }
                            if j < tagLimit && (units[j] == 0x22 || units[j] == 0x27) {
                                let quote = units[j]
                                j += 1
                                let valStart = j
                                while j < tagLimit && units[j] != quote { j += 1 }
                                let valEnd = j
                                if j < tagLimit && units[j] == quote {
                                    if isSrc && valEnd > valStart {
                                        found.insert(slice(valStart, valEnd))
                                    }
                                    j += 1
                                }
                            } else {
                                let valStart = j
                                while j < tagLimit && !isAnyWS(units[j]) && units[j] != 0x3E && units[j] != 0x3C {
                                    j += 1
                                }
                                if isSrc && j > valStart {
                                    found.insert(slice(valStart, j))
                                }
                            }
                        }
                    }
                    i = restartedAt ?? (closed ? j : i + 4)
                    continue
                }
            }

            i += 1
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
        provenance: String = "selected-at-report-time",
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Package {
        if shouldCancel?() == true { throw CancellationError() }
        guard ["sample", "document"].contains(mode), resources.count <= 96 else { throw CocoaError(.fileReadTooLarge) }
        var entries = [
            Entry(name: mode == "document" ? "document.md" : "sample.md", data: Data(source.utf8)),
            Entry(name: "diagnostics.txt", data: Data(diagnostics.utf8))
        ]
        var total = entries.reduce(0) { $0 + $1.data.count }
        guard total <= inputLimit else { throw CocoaError(.fileReadTooLarge) }
        let refs = references(source, shouldCancel: shouldCancel)
        if shouldCancel?() == true { throw CancellationError() }
        let rawBase = originalURL?.deletingLastPathComponent().standardizedFileURL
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
            // Descriptor-safe read relative to canonical base directory with O_NOFOLLOW on every segment.
            let secureRead = try BoundedFileReader.readSecure(
                relativeTo: canonicalBase,
                relativeComponents: components,
                maxBytes: inputLimit - total,
                shouldCancel: shouldCancel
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
        guard fragment.contains("\\ref{") || fragment.contains("\\eqref{"),
              let refs = try? NSRegularExpression(pattern: #"\\(?:eqref|ref)\{([^{}]+)\}"#) else { return fragment }
        let matches = refs.matches(in: fragment, range: NSRange(fragment.startIndex..., in: fragment))
        let labels = Set(matches.compactMap { Range($0.range(at: 1), in: fragment).map { String(fragment[$0]) } })
        guard !labels.isEmpty,
              let formulas = try? NSRegularExpression(pattern: #"(?s)\$\$.*?\$\$|\\\[.*?\\\]|\\\(.*?\\\)|\$[^$\n]+\$|(?m)^```(?:math|latex|tex)[^\n]*\n.*?^```"#) else {
            return fragment
        }
        var result = fragment
        for match in formulas.matches(in: document, range: NSRange(document.startIndex..., in: document)) {
            guard let range = Range(match.range, in: document) else { continue }
            let formula = String(document[range])
            guard labels.contains(where: { formula.contains("\\label{" + $0 + "}") }), !result.contains(formula) else { continue }
            if result.utf8.count + formula.utf8.count + 2 <= 6000 { result += "\n\n" + formula }
        }
        return result
    }

    /// Slices 1-based inclusive line range `[first...last]` in a single pass without splitting the entire document.
    private static func sliceLines(in document: String, first: Int, last: Int) -> String? {
        guard first >= 1, last >= first else { return nil }
        let utf8 = document.utf8
        var currentLine = 1
        var rangeStart: String.Index? = (first == 1) ? document.startIndex : nil
        var rangeEnd: String.Index? = nil
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            if utf8[idx] == 0x0A { // '\n'
                if currentLine == last {
                    rangeEnd = idx
                    break
                }
                currentLine += 1
                let nextIdx = utf8.index(after: idx)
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
            if localFirst > 0, localLast >= localFirst, localLast <= 1_000_000,
               let value = sliceLines(in: document, first: localFirst, last: localLast),
               value.utf8.count <= 6000 {
                sample = FeedbackMaterialContext.withReferenceContext(value, document: document)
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
