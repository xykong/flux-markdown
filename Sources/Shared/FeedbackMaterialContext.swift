import Foundation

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
