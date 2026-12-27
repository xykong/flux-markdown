import Foundation

enum DiagramBlockerEngine: String, Codable, Equatable {
    case mermaid
    case vega
    case graphviz
    case typst
}

enum ImageBlockerCategory: String, Codable, Equatable {
    case local
    case remote
    case embedded
    case mixed
}

struct ImageBlockerDetails: Equatable {
    let category: ImageBlockerCategory
    let canChooseImageFolder: Bool
}

enum RendererExportFailure: Error {
    case mathematics
    case diagram(DiagramBlockerEngine?)
    case image(ImageBlockerDetails? = nil)
    case frontmatterTruncated
    case timeout
    case renderFailed
    case themeSyncFailed
    case documentChanged
    case budgetExceeded
    case resourceModified
    case missingResource
    case other(Error?)
}

struct ExportImageCandidate: Equatable {
    let url: String
    let descriptor: String?
    let isLocal: Bool
    let fragment: String?
    let selected: Bool

    init(url: String, descriptor: String?, isLocal: Bool, fragment: String?, selected: Bool = false) {
        self.url = url
        self.descriptor = descriptor
        self.isLocal = isLocal
        self.fragment = fragment
        self.selected = selected
    }
}

struct ExportImageSlot: Equatable {
    let token: String
    let attribute: String
    let required: Bool
    let groupId: String?
    let candidates: [ExportImageCandidate]

    init(token: String, attribute: String, required: Bool, candidates: [ExportImageCandidate], groupId: String? = nil) {
        self.token = token
        self.attribute = attribute
        self.required = required
        self.groupId = groupId
        self.candidates = candidates
    }
}

struct HTMLExportPackage: Equatable {
    let html: String
    let slots: [ExportImageSlot]
}

enum RendererExportPreparation: Equatable {
    case ready(html: String?)
    case readyPackage(HTMLExportPackage)
    case mathematics
    case diagram(engine: DiagramBlockerEngine?)
    case image(ImageBlockerDetails? = nil)
    case frontmatterTruncated
    case timeout
    case renderFailed

    private static let allowedSlotAttributes: Set<String> = ["src", "srcset", "href", "xlink:href"]

    static func decode(_ value: Any) -> Self? {
        guard let body = value as? [String: Any], let status = body["status"] as? String else { return nil }
        if status == "mathematics" {
            return Set(body.keys) == ["status"] ? .mathematics : nil
        }
        if status == "diagram" {
            let keys = Set(body.keys)
            if keys == ["status"] {
                return .diagram(engine: nil)
            }
            if keys == ["status", "engine"],
               let rawEngine = body["engine"] as? String,
               let engine = DiagramBlockerEngine(rawValue: rawEngine) {
                return .diagram(engine: engine)
            }
            return nil
        }
        if status == "image" {
            let keys = Set(body.keys)
            if keys == ["status"] {
                return .image(nil)
            }
            guard keys.isSubset(of: ["status", "imageCategory", "canChooseImageFolder"]) else {
                return nil
            }
            guard let rawCategory = body["imageCategory"] as? String,
                  let category = ImageBlockerCategory(rawValue: rawCategory) else {
                return nil
            }
            let canChoose: Bool
            if let rawChoose = body["canChooseImageFolder"] {
                guard let num = rawChoose as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
                    return nil
                }
                canChoose = num.boolValue
            } else {
                canChoose = false
            }
            return .image(ImageBlockerDetails(category: category, canChooseImageFolder: canChoose))
        }
        if status == "frontmatterTruncated" {
            return Set(body.keys) == ["status"] ? .frontmatterTruncated : nil
        }
        if status == "timeout" {
            return Set(body.keys) == ["status"] ? .timeout : nil
        }
        if status == "renderFailed" {
            return Set(body.keys) == ["status"] ? .renderFailed : nil
        }
        guard status == "ready" else { return nil }
        let keys = Set(body.keys)
        if keys.contains("slots") {
            guard keys == ["status", "html", "slots"],
                  let html = body["html"] as? String,
                  let rawSlots = body["slots"] as? [[String: Any]] else { return nil }
            var slots: [ExportImageSlot] = []
            slots.reserveCapacity(rawSlots.count)
            for raw in rawSlots {
                guard let token = raw["token"] as? String, !token.isEmpty,
                      let attribute = raw["attribute"] as? String, allowedSlotAttributes.contains(attribute),
                      let required = raw["required"] as? Bool,
                      let rawCandidates = raw["candidates"] as? [[String: Any]], !rawCandidates.isEmpty else { return nil }
                var candidates: [ExportImageCandidate] = []
                candidates.reserveCapacity(rawCandidates.count)
                for rawCand in rawCandidates {
                    guard let url = rawCand["url"] as? String, !url.isEmpty,
                          let isLocal = rawCand["isLocal"] as? Bool else { return nil }
                    let descriptor: String?
                    if let rawDesc = rawCand["descriptor"], !(rawDesc is NSNull) {
                        guard let text = rawDesc as? String else { return nil }
                        descriptor = text.isEmpty ? nil : text
                    } else {
                        descriptor = nil
                    }
                    let fragment: String?
                    if let rawFrag = rawCand["fragment"], !(rawFrag is NSNull) {
                        guard let text = rawFrag as? String else { return nil }
                        fragment = text.isEmpty ? nil : text
                    } else {
                        fragment = nil
                    }
                    let selected: Bool
                    if let rawSel = rawCand["selected"], !(rawSel is NSNull) {
                        guard let sel = rawSel as? Bool else { return nil }
                        selected = sel
                    } else {
                        selected = false
                    }
                    candidates.append(ExportImageCandidate(url: url, descriptor: descriptor, isLocal: isLocal, fragment: fragment, selected: selected))
                }
                let groupId: String?
                if let rawGroup = raw["groupId"], !(rawGroup is NSNull) {
                    guard let gid = rawGroup as? String, !gid.isEmpty else { return nil }
                    groupId = gid
                } else {
                    groupId = nil
                }
                slots.append(ExportImageSlot(token: token, attribute: attribute, required: required, candidates: candidates, groupId: groupId))
            }
            return .readyPackage(HTMLExportPackage(html: html, slots: slots))
        }
        guard keys.isSubset(of: ["status", "html"]) else { return nil }
        if let html = body["html"] {
            guard let text = html as? String else { return nil }
            return .ready(html: text)
        }
        return .ready(html: nil)
    }

    static let htmlScript = """
    const rs = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
    if (rs && rs.status && rs.status !== 'completed') return { status: 'renderFailed' };
    const preparation = await window.prepareExport();
    return preparation.status === 'ready' ? { status: 'ready', html: window.exportHTML() } : preparation;
    """

    static let htmlPackageScript = """
    const rs = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
    if (rs && rs.status && rs.status !== 'completed') return { status: 'renderFailed' };
    const preparation = await window.prepareExport();
    if (preparation.status !== 'ready') return preparation;
    if (typeof window.exportHTMLPackage === 'function') {
        const pkg = await window.exportHTMLPackage();
        if (!pkg || pkg.status !== 'ok' || typeof pkg.html !== 'string' || !Array.isArray(pkg.slots)) {
            return { status: 'renderFailed' };
        }
        return { status: 'ready', html: pkg.html, slots: pkg.slots };
    }
    return { status: 'ready', html: window.exportHTML(), slots: [] };
    """

    static let pdfScript = """
    const rs = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
    if (rs && rs.status && rs.status !== 'completed') return { status: 'renderFailed' };
    const preparation = await window.prepareExport();
    if (preparation.status === 'ready') document.documentElement.style.setProperty('--print-font-size', String(fontSize) + 'px');
    return preparation;
    """
}

/// Revision-safe, budget-bounded HTML export assembler.
/// Replaces ONLY exact, single-occurrence, attribute-scoped image slot tokens produced by
/// `await window.exportHTMLPackage()` in one linear pass, verifying exact UTF-8 byte bounds
/// before allocation and never running global replacements over prose, code, or links.
enum HTMLExportAssembler {
    static let defaultMaxTotalOutputBytes: Int = 64 * 1024 * 1024

    private static func escapeHTMLAttributeBounded(
        _ value: String,
        maxBytes: Int,
        shouldCancel: (() -> Bool)? = nil
    ) -> Result<String, RendererExportFailure> {
        var out = ""
        out.reserveCapacity(min(value.utf8.count, max(0, maxBytes)))
        var outBytes = 0
        var count = 0
        for ch in value {
            count += 1
            if (count & 0x3FFF) == 0, shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            let addition: String
            switch ch {
            case "&": addition = "&amp;"
            case "\"": addition = "&quot;"
            case "'": addition = "&#39;"
            case "<": addition = "&lt;"
            case ">": addition = "&gt;"
            default:
                let chBytes = ch.utf8.count
                let (next, overflow) = outBytes.addingReportingOverflow(chBytes)
                if overflow || next > maxBytes { return .failure(.budgetExceeded) }
                out.append(ch)
                outBytes = next
                continue
            }
            let addBytes = addition.utf8.count
            let (next, overflow) = outBytes.addingReportingOverflow(addBytes)
            if overflow || next > maxBytes { return .failure(.budgetExceeded) }
            out.append(addition)
            outBytes = next
        }
        return .success(out)
    }

    private static func sanitizeFragment(_ fragment: String?) -> String {
        guard let fragment, fragment.hasPrefix("#"), fragment.count > 1 else { return "" }
        if fragment.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "<" || $0 == ">" }) {
            return ""
        }
        return fragment
    }

    private static func permittedTags(forAttribute attr: String) -> Set<String> {
        switch attr {
        case "src": return ["img"]
        case "srcset": return ["img", "source"]
        case "href", "xlink:href": return ["image"]
        default: return []
        }
    }

    /// Indexes all slot tokens in ONE forward linear UTF-8 HTML scan (S5-22), enforcing:
    /// 1. Every token occurs strictly once in the entire document (never duplicated in prose/code/comments/attributes).
    /// 2. Every occurrence is a complete quoted HTML attribute value matching the slot's declared
    ///    attribute name AND enclosed inside a permitted image start tag — with NO distance limit
    ///    between `<img` and `srcset` (even when preceded by a large inline SVG `src` data URI).
    /// Returns nil on any missing, duplicated, non-attribute, or wrong-tag/attribute occurrence.
    private static func indexUniqueAttributeTokens(
        in html: String,
        slots: [ExportImageSlot],
        shouldCancel: (() -> Bool)? = nil
    ) -> [String: Range<String.Index>]? {
        let tokens = slots.map(\.token)
        guard !tokens.isEmpty else { return [:] }
        var expectedAttributeByToken: [String: String] = [:]
        expectedAttributeByToken.reserveCapacity(slots.count)
        for slot in slots {
            guard !slot.token.isEmpty, expectedAttributeByToken[slot.token] == nil else { return nil }
            expectedAttributeByToken[slot.token] = slot.attribute.lowercased()
        }

        let tokenBytesList = tokens.map { Array($0.utf8) }
        var commonPrefix = tokenBytesList[0]
        for bytes in tokenBytesList.dropFirst() {
            var k = 0
            let limit = min(commonPrefix.count, bytes.count)
            while k < limit && commonPrefix[k] == bytes[k] { k += 1 }
            commonPrefix = Array(commonPrefix.prefix(k))
            if commonPrefix.isEmpty { break }
        }

        let utf8View = html.utf8
        let htmlBytes = Array(utf8View)
        let n = htmlBytes.count

        var cursorOffset = 0
        var cursorIndex = utf8View.startIndex
        func stringIndex(atByteOffset target: Int) -> String.Index {
            let delta = target - cursorOffset
            cursorIndex = utf8View.index(cursorIndex, offsetBy: delta)
            cursorOffset = target
            return cursorIndex
        }

        @inline(__always) func isASCIIWS(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
        }
        @inline(__always) func isASCIIAlpha(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        @inline(__always) func isTagNameChar(_ b: UInt8) -> Bool {
            isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39)
        }
        @inline(__always) func isAttrChar(_ b: UInt8) -> Bool {
            isTagNameChar(b) || b == 0x2D || b == 0x5F || b == 0x3A
        }
        @inline(__always) func lowerASCII(_ b: UInt8) -> UInt8 {
            (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
        }
        func matchesClosingRawTag(at pos: Int, tagBytes: [UInt8]) -> Bool {
            guard pos + 2 + tagBytes.count < n,
                  htmlBytes[pos] == 0x3C, htmlBytes[pos + 1] == 0x2F else { return false }
            for idx in 0..<tagBytes.count {
                if lowerASCII(htmlBytes[pos + 2 + idx]) != tagBytes[idx] { return false }
            }
            let after = htmlBytes[pos + 2 + tagBytes.count]
            return after == 0x3E || isASCIIWS(after) || after == 0x2F
        }

        // Pass 1: Forward O(N) HTML lexical scan collecting exact permitted quoted attribute spans
        // keyed by value start byte offset. Handles arbitrarily large attributes (e.g. inline SVG
        // data URIs exceeding 64 KiB) with zero backward distance caps.
        var permittedValuesByStart: [Int: (endByte: Int, attrName: String, tagName: String)] = [:]
        let styleCloseBytes: [UInt8] = Array("style".utf8)
        let scriptCloseBytes: [UInt8] = Array("script".utf8)
        var rawTextEndTag: [UInt8]? = nil
        var pos = 0
        while pos < n {
            if (pos & 0xFFFF) == 0, shouldCancel?() == true { return nil }
            if let rawEnd = rawTextEndTag {
                if htmlBytes[pos] == 0x3C && matchesClosingRawTag(at: pos, tagBytes: rawEnd) {
                    pos += 2 + rawEnd.count
                    while pos < n && htmlBytes[pos] != 0x3E { pos += 1 }
                    if pos < n { pos += 1 }
                    rawTextEndTag = nil
                } else {
                    pos += 1
                }
                continue
            }
            if htmlBytes[pos] != 0x3C {
                pos += 1
                continue
            }
            // Comment `<!-- ... -->`
            if pos + 3 < n && htmlBytes[pos + 1] == 0x21 && htmlBytes[pos + 2] == 0x2D && htmlBytes[pos + 3] == 0x2D {
                pos += 4
                while pos + 2 < n {
                    if htmlBytes[pos] == 0x2D && htmlBytes[pos + 1] == 0x2D && htmlBytes[pos + 2] == 0x3E {
                        pos += 3
                        break
                    }
                    pos += 1
                }
                if pos + 2 >= n { pos = n }
                continue
            }
            // Start tag `<tagName ...>`
            guard pos + 1 < n, isASCIIAlpha(htmlBytes[pos + 1]) else {
                pos += 1
                continue
            }
            let nameStart = pos + 1
            var nameEnd = nameStart
            while nameEnd < n && isTagNameChar(htmlBytes[nameEnd]) { nameEnd += 1 }
            let tagName = String(decoding: htmlBytes[nameStart..<nameEnd], as: UTF8.self).lowercased()
            let trackTag = (tagName == "img" || tagName == "source" || tagName == "image")
            var selfClosing = false
            pos = nameEnd

            while pos < n {
                if (pos & 0xFFFF) == 0, shouldCancel?() == true { return nil }
                while pos < n && isASCIIWS(htmlBytes[pos]) { pos += 1 }
                if pos >= n { break }
                if htmlBytes[pos] == 0x3E { // '>'
                    pos += 1
                    break
                }
                if htmlBytes[pos] == 0x2F { // '/'
                    if pos + 1 < n && htmlBytes[pos + 1] == 0x3E {
                        selfClosing = true
                        pos += 2
                        break
                    }
                    pos += 1
                    continue
                }
                let attrStart = pos
                while pos < n && isAttrChar(htmlBytes[pos]) { pos += 1 }
                if pos == attrStart {
                    pos += 1
                    continue
                }
                let attrName = trackTag ? String(decoding: htmlBytes[attrStart..<pos], as: UTF8.self).lowercased() : ""
                while pos < n && isASCIIWS(htmlBytes[pos]) { pos += 1 }
                guard pos < n && htmlBytes[pos] == 0x3D else { continue } // boolean attribute
                pos += 1
                while pos < n && isASCIIWS(htmlBytes[pos]) { pos += 1 }
                guard pos < n else { break }
                let quote = htmlBytes[pos]
                if quote == 0x22 || quote == 0x27 {
                    pos += 1
                    let valStart = pos
                    while pos < n && htmlBytes[pos] != quote { pos += 1 }
                    let valEnd = pos
                    if pos < n { pos += 1 }
                    if trackTag && permittedTags(forAttribute: attrName).contains(tagName) {
                        permittedValuesByStart[valStart] = (endByte: valEnd, attrName: attrName, tagName: tagName)
                    }
                } else {
                    while pos < n && !isASCIIWS(htmlBytes[pos]) && htmlBytes[pos] != 0x3E { pos += 1 }
                }
            }
            if !selfClosing {
                if tagName == "style" { rawTextEndTag = styleCloseBytes }
                else if tagName == "script" { rawTextEndTag = scriptCloseBytes }
            }
        }

        // Pass 2: Verify every token occurrence across the ENTIRE HTML matches one of the
        // forward-indexed permitted quoted attribute values strictly once (rejecting prose/code/duplicates).
        func isValidForwardMatchedSlot(startByte: Int, endByte: Int, expectedAttribute: String) -> Bool {
            guard let span = permittedValuesByStart[startByte] else { return false }
            return span.endByte == endByte && span.attrName == expectedAttribute
        }

        var found: [String: Range<String.Index>] = [:]
        found.reserveCapacity(tokens.count)

        if commonPrefix.count >= 4 {
            let pLen = commonPrefix.count
            let p0 = commonPrefix[0]
            let pLast = commonPrefix[pLen - 1]
            let maxTokenLen = tokenBytesList.map(\.count).max() ?? pLen
            var i = 0
            while i + pLen <= n {
                if (i & 0xFFFF) == 0, shouldCancel?() == true { return nil }
                if htmlBytes[i] == p0 && htmlBytes[i + pLen - 1] == pLast {
                    var match = true
                    var j = 1
                    while j < pLen - 1 {
                        if htmlBytes[i + j] != commonPrefix[j] { match = false; break }
                        j += 1
                    }
                    if match {
                        var endPos = i + pLen
                        let scanLimit = min(n, i + maxTokenLen)
                        while endPos < scanLimit && htmlBytes[endPos] != 0x22 && htmlBytes[endPos] != 0x27 {
                            endPos += 1
                        }
                        let candidate = String(decoding: htmlBytes[i..<endPos], as: UTF8.self)
                        if let expectedAttr = expectedAttributeByToken[candidate] {
                            if found[candidate] != nil { return nil }
                            guard isValidForwardMatchedSlot(startByte: i, endByte: endPos, expectedAttribute: expectedAttr) else { return nil }
                            let lower = stringIndex(atByteOffset: i)
                            let upper = stringIndex(atByteOffset: endPos)
                            found[candidate] = lower..<upper
                            i = endPos
                            continue
                        }
                        for tokenBytes in tokenBytesList {
                            let tLen = tokenBytes.count
                            if i + tLen <= n && htmlBytes[i..<(i + tLen)].elementsEqual(tokenBytes) {
                                return nil
                            }
                        }
                    }
                }
                i += 1
            }
        } else {
            var buckets: [[(token: String, bytes: [UInt8])]] = Array(repeating: [], count: 256)
            for (idx, bytes) in tokenBytesList.enumerated() {
                buckets[Int(bytes[0])].append((tokens[idx], bytes))
            }
            for b in 0..<256 where buckets[b].count > 1 {
                buckets[b].sort { $0.bytes.count > $1.bytes.count }
            }
            var i = 0
            while i < n {
                if (i & 0xFFFF) == 0, shouldCancel?() == true { return nil }
                let bucket = buckets[Int(htmlBytes[i])]
                if !bucket.isEmpty {
                    var advanced = false
                    for entry in bucket {
                        let tLen = entry.bytes.count
                        if i + tLen <= n && htmlBytes[i..<(i + tLen)].elementsEqual(entry.bytes) {
                            guard let expectedAttr = expectedAttributeByToken[entry.token],
                                  found[entry.token] == nil,
                                  isValidForwardMatchedSlot(startByte: i, endByte: i + tLen, expectedAttribute: expectedAttr) else { return nil }
                            let lower = stringIndex(atByteOffset: i)
                            let upper = stringIndex(atByteOffset: i + tLen)
                            found[entry.token] = lower..<upper
                            i += tLen
                            advanced = true
                            break
                        }
                    }
                    if advanced { continue }
                }
                i += 1
            }
        }

        return found.count == tokens.count ? found : nil
    }

    static func assemble(
        package: HTMLExportPackage,
        snapshot: LocalSchemeHandler.AuthorizedResourcesSnapshot,
        maxTotalOutputBytes: Int = defaultMaxTotalOutputBytes,
        shouldCancel: (() -> Bool)? = nil,
        readResource: ((AuthorizedLocalResource, Int, (() -> Bool)?) throws -> Data)? = nil
    ) -> Result<String, RendererExportFailure> {
        let inputBytes = package.html.utf8.count
        guard inputBytes <= maxTotalOutputBytes else {
            return .failure(.budgetExceeded)
        }
        if package.slots.isEmpty {
            return .success(package.html)
        }
        if shouldCancel?() == true {
            return .failure(.documentChanged)
        }

        guard let tokenRanges = indexUniqueAttributeTokens(
            in: package.html,
            slots: package.slots,
            shouldCancel: shouldCancel
        ) else {
            if shouldCancel?() == true { return .failure(.documentChanged) }
            return .failure(.renderFailed)
        }

        // Subtract all verified unique token lengths ONCE before accumulating replacement bytes
        // so the output budget check is strictly independent of slot order (Q9-22).
        let totalTokenBytes = package.slots.reduce(0) { $0 + $1.token.utf8.count }
        guard totalTokenBytes <= inputBytes else {
            return .failure(.renderFailed)
        }
        var totalBytes = inputBytes - totalTokenBytes
        guard totalBytes <= maxTotalOutputBytes else {
            return .failure(.budgetExceeded)
        }

        let perImageLimit = Int(min(snapshot.limits.maxImageBytes, UInt64(maxTotalOutputBytes)))
        var encodedCache: [String: String] = [:]

        struct PlannedReplacement {
            let range: Range<String.Index>
            let value: String
        }
        var planned: [PlannedReplacement] = []
        planned.reserveCapacity(package.slots.count)

        // Track responsive `<picture>` alternative groups (W14-05) so a loaded `<picture>`
        // succeeds when an unused fallback is missing, while a `<picture>` with NO surviving
        // representation fails instead of emitting a broken empty image.
        var groupHadUsable: [String: Bool] = [:]
        var groupFirstFailure: [String: RendererExportFailure] = [:]
        var groupBestDataURI: [String: String] = [:]
        var groupEmptySrcPlannedIndex: [String: Int] = [:]
        var groupOrder: [String] = []
        var seenGroups: Set<String> = []

        for slot in package.slots {
            if let gid = slot.groupId, seenGroups.insert(gid).inserted {
                groupOrder.append(gid)
            }
            if shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            guard let tokenRange = tokenRanges[slot.token] else {
                return .failure(.renderFailed)
            }

            let slotMaxBytes = maxTotalOutputBytes - totalBytes
            guard slotMaxBytes >= 0 else {
                return .failure(.budgetExceeded)
            }

            var slotEscaped = ""
            var slotBytes = 0
            var candidateCount = 0
            var firstFailure: RendererExportFailure?
            var slotBestDataURI: String?

            for candidate in slot.candidates {
                if shouldCancel?() == true {
                    return .failure(.documentChanged)
                }
                if slot.attribute != "srcset" && candidateCount > 0 {
                    break
                }

                let separator = (slot.attribute == "srcset" && candidateCount > 0) ? ", " : ""
                let sepBytes = separator.utf8.count
                let frag = candidate.isLocal ? sanitizeFragment(candidate.fragment) : ""
                let descSuffix = (slot.attribute == "srcset" && !(candidate.descriptor ?? "").isEmpty)
                    ? " \(candidate.descriptor!)"
                    : ""

                let rawCandidateValue: String
                var candidatePlainURI: String?
                if candidate.isLocal {
                    guard let resource = snapshot.resolve(rawTarget: candidate.url) else {
                        if firstFailure == nil { firstFailure = .missingResource }
                        continue
                    }
                    let baseDataURI: String
                    if let cached = encodedCache[resource.canonicalPath] {
                        // Preflight cached length BEFORE allocating combined candidate string (S2-11).
                        let minNeeded = sepBytes + cached.utf8.count + frag.utf8.count + descSuffix.utf8.count
                        let (projected, ov) = slotBytes.addingReportingOverflow(minNeeded)
                        if ov || projected > slotMaxBytes {
                            return .failure(.budgetExceeded)
                        }
                        baseDataURI = cached
                    } else {
                        // Preflight expected base64 expansion BEFORE reading or encoding the file (S2-11).
                        let prefix = "data:\(resource.mimeType);base64,"
                        let (rawPlus2, ov1) = resource.size.addingReportingOverflow(2)
                        let base64Groups = ov1 ? UInt64.max : (rawPlus2 / 3)
                        let (base64Len64, ov2) = base64Groups.multipliedReportingOverflow(by: 4)
                        let overhead = UInt64(sepBytes + prefix.utf8.count + frag.utf8.count + descSuffix.utf8.count)
                        let (minNeeded64, ov3) = base64Len64.addingReportingOverflow(overhead)
                        let remaining64 = UInt64(max(0, slotMaxBytes - slotBytes))
                        if ov1 || ov2 || ov3 || minNeeded64 > remaining64 {
                            return .failure(.budgetExceeded)
                        }
                        // Also tighten maxReadBytes to what can still fit in the remaining output allowance.
                        let availableBase64Bytes = Int(min(UInt64(Int.max), remaining64 - overhead))
                        let maxRawFit = (availableBase64Bytes / 4) * 3
                        let effectiveReadCap = min(perImageLimit, maxRawFit)
                        do {
                            let bytes: Data
                            if let readResource {
                                bytes = try readResource(resource, effectiveReadCap, shouldCancel)
                            } else {
                                bytes = try resource.readBounded(
                                    maxBytes: effectiveReadCap,
                                    verifyRevision: true,
                                    shouldCancel: shouldCancel
                                )
                            }
                            let encoded = prefix + bytes.base64EncodedString()
                            encodedCache[resource.canonicalPath] = encoded
                            baseDataURI = encoded
                        } catch let error as CocoaError where error.code == .userCancelled {
                            return .failure(.documentChanged)
                        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                            if firstFailure == nil { firstFailure = .resourceModified }
                            continue
                        } catch let error as CocoaError where error.code == .fileReadTooLarge {
                            return .failure(.budgetExceeded)
                        } catch {
                            if firstFailure == nil { firstFailure = .missingResource }
                            continue
                        }
                    }
                    candidatePlainURI = frag.isEmpty ? baseDataURI : (baseDataURI + frag)
                    rawCandidateValue = frag.isEmpty ? (baseDataURI + descSuffix) : (baseDataURI + frag + descSuffix)
                } else {
                    candidatePlainURI = candidate.url
                    rawCandidateValue = candidate.url + descSuffix
                }

                let remainingForCandidate = slotMaxBytes - slotBytes - sepBytes
                guard remainingForCandidate >= 0 else {
                    return .failure(.budgetExceeded)
                }
                let escapedPart: String
                switch escapeHTMLAttributeBounded(rawCandidateValue, maxBytes: remainingForCandidate, shouldCancel: shouldCancel) {
                case .success(let value):
                    escapedPart = value
                case .failure(let err):
                    return .failure(err)
                }
                if !separator.isEmpty {
                    slotEscaped.append(separator)
                    slotBytes += sepBytes
                }
                slotEscaped.append(escapedPart)
                slotBytes += escapedPart.utf8.count
                candidateCount += 1
                if let plain = candidatePlainURI, (candidate.selected || slotBestDataURI == nil) {
                    slotBestDataURI = plain
                }
            }

            if candidateCount == 0 {
                if let gid = slot.groupId, groupFirstFailure[gid] == nil, let ff = firstFailure {
                    groupFirstFailure[gid] = ff
                }
                if slot.required && slot.groupId == nil {
                    return .failure(firstFailure ?? .missingResource)
                }
                if let gid = slot.groupId, slot.attribute == "src" {
                    groupEmptySrcPlannedIndex[gid] = planned.count
                }
                planned.append(PlannedReplacement(range: tokenRange, value: ""))
                continue
            }

            if let gid = slot.groupId {
                groupHadUsable[gid] = true
                if let best = slotBestDataURI,
                   (slot.candidates.contains(where: { $0.selected }) || groupBestDataURI[gid] == nil) {
                    groupBestDataURI[gid] = best
                }
            }

            let (nextTotal, overflow) = totalBytes.addingReportingOverflow(slotBytes)
            if overflow || nextTotal > maxTotalOutputBytes {
                return .failure(.budgetExceeded)
            }
            totalBytes = nextTotal
            planned.append(PlannedReplacement(range: tokenRange, value: slotEscaped))
        }

        // Verify every `<picture>` group retained at least one usable representation, and require
        // backfilling an unavailable `<img src>` fallback inside that `<picture>` with the surviving
        // selected representation within byte budget so conditional `<source media="...">` images
        // never export with an empty `src=""` fallback (W14-05, R44 F-04).
        for gid in groupOrder {
            if groupHadUsable[gid] != true {
                return .failure(groupFirstFailure[gid] ?? .missingResource)
            }
            if let emptyIdx = groupEmptySrcPlannedIndex[gid] {
                guard let bestURI = groupBestDataURI[gid] else {
                    return .failure(groupFirstFailure[gid] ?? .missingResource)
                }
                let remainingBudget = maxTotalOutputBytes - totalBytes
                guard remainingBudget > 0 else {
                    return .failure(.budgetExceeded)
                }
                switch escapeHTMLAttributeBounded(bestURI, maxBytes: remainingBudget, shouldCancel: shouldCancel) {
                case .success(let escapedFallback):
                    let (nextTotal, ov) = totalBytes.addingReportingOverflow(escapedFallback.utf8.count)
                    guard !ov && nextTotal <= maxTotalOutputBytes else {
                        return .failure(.budgetExceeded)
                    }
                    planned[emptyIdx] = PlannedReplacement(range: planned[emptyIdx].range, value: escapedFallback)
                    totalBytes = nextTotal
                case .failure(let escapeFailure):
                    return .failure(escapeFailure)
                }
            }
        }

        // Single-pass assembly over sorted, non-overlapping ranges with guaranteed preflight byte cap.
        planned.sort { $0.range.lowerBound < $1.range.lowerBound }
        var output = ""
        output.reserveCapacity(totalBytes)
        var cursor = package.html.startIndex
        for item in planned {
            if shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            guard item.range.lowerBound >= cursor else {
                return .failure(.renderFailed)
            }
            output.append(contentsOf: package.html[cursor..<item.range.lowerBound])
            output.append(contentsOf: item.value)
            cursor = item.range.upperBound
        }
        output.append(contentsOf: package.html[cursor..<package.html.endIndex])

        guard output.utf8.count <= maxTotalOutputBytes else {
            return .failure(.budgetExceeded)
        }
        return .success(output)
    }
}
