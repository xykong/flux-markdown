import Foundation

enum RendererExportFailure: Error {
    case mathematics
    case diagram
    case image
    case timeout
    case renderFailed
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
}

struct ExportImageSlot: Equatable {
    let token: String
    let attribute: String
    let required: Bool
    let candidates: [ExportImageCandidate]
}

struct HTMLExportPackage: Equatable {
    let html: String
    let slots: [ExportImageSlot]
}

enum RendererExportPreparation: Equatable {
    case ready(html: String?)
    case readyPackage(HTMLExportPackage)
    case mathematics
    case diagram
    case image
    case timeout
    case renderFailed

    private static let allowedSlotAttributes: Set<String> = ["src", "srcset", "href", "xlink:href"]

    static func decode(_ value: Any) -> Self? {
        guard let body = value as? [String: Any], let status = body["status"] as? String else { return nil }
        if status == "mathematics" {
            return Set(body.keys) == ["status"] ? .mathematics : nil
        }
        if status == "diagram" {
            return Set(body.keys) == ["status"] ? .diagram : nil
        }
        if status == "image" {
            return Set(body.keys) == ["status"] ? .image : nil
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
                    candidates.append(ExportImageCandidate(url: url, descriptor: descriptor, isLocal: isLocal, fragment: fragment))
                }
                slots.append(ExportImageSlot(token: token, attribute: attribute, required: required, candidates: candidates))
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

    /// Indexes all slot tokens in ONE linear UTF-8 traversal over `html`, enforcing:
    /// 1. Every token occurs strictly once in the entire document (never duplicated in prose/code).
    /// 2. Every occurrence is a complete quoted HTML attribute value matching the slot's declared
    ///    attribute name AND enclosed inside a permitted image start tag (S2-26).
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

        // Compute longest common UTF-8 prefix across all tokens. Production tokens from
        // `exportHTMLPackage()` always share `__FLUX_IMG_<nonce>_` (>= 24 bytes),
        // letting us jump directly over non-matching spans in O(N) time.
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
        @inline(__always) func isAttrChar(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                || b == 0x2D || b == 0x5F || b == 0x3A
        }

        func isValidQuotedAttributeBoundary(startByte: Int, endByte: Int, expectedAttribute: String) -> Bool {
            guard startByte > 0, endByte < n else { return false }
            let openQuote = htmlBytes[startByte - 1]
            let closeQuote = htmlBytes[endByte]
            guard (openQuote == 0x22 || openQuote == 0x27), closeQuote == openQuote else { return false }

            // 1. Walk backwards across optional whitespace to '='.
            var p = startByte - 2
            while p >= 0 && isASCIIWS(htmlBytes[p]) { p -= 1 }
            guard p >= 0 && htmlBytes[p] == 0x3D else { return false } // '='
            p -= 1
            while p >= 0 && isASCIIWS(htmlBytes[p]) { p -= 1 }

            // 2. Read attribute name immediately before '=' and match declared slot attribute.
            let attrEnd = p + 1
            while p >= 0 && isAttrChar(htmlBytes[p]) { p -= 1 }
            let attrStart = p + 1
            guard attrEnd > attrStart, p >= 0, isASCIIWS(htmlBytes[p]) else { return false }
            let attrName = String(decoding: htmlBytes[attrStart..<attrEnd], as: UTF8.self).lowercased()
            guard attrName == expectedAttribute else { return false }

            // 3. Walk backwards to enclosing unquoted start tag '<tagName ...' (rejecting any unquoted '>' before '<').
            let allowedTags = permittedTags(forAttribute: expectedAttribute)
            var inQuote: UInt8? = nil
            var tagStart = -1
            let minScan = max(0, attrStart - 65536)
            var q = p
            while q >= minScan {
                let b = htmlBytes[q]
                if let activeQuote = inQuote {
                    if b == activeQuote { inQuote = nil }
                } else {
                    if b == 0x22 || b == 0x27 {
                        inQuote = b
                    } else if b == 0x3E { // unquoted '>' means we are outside any start tag (prose/code)
                        return false
                    } else if b == 0x3C { // '<'
                        tagStart = q
                        break
                    }
                }
                q -= 1
            }
            guard tagStart >= 0, tagStart + 1 < attrStart else { return false }
            let nameStart = tagStart + 1
            var nameEnd = nameStart
            while nameEnd < attrStart && ((htmlBytes[nameEnd] >= 0x41 && htmlBytes[nameEnd] <= 0x5A)
                || (htmlBytes[nameEnd] >= 0x61 && htmlBytes[nameEnd] <= 0x7A)
                || (htmlBytes[nameEnd] >= 0x30 && htmlBytes[nameEnd] <= 0x39)) {
                nameEnd += 1
            }
            guard nameEnd > nameStart, nameEnd < attrStart, isASCIIWS(htmlBytes[nameEnd]) else { return false }
            let tagName = String(decoding: htmlBytes[nameStart..<nameEnd], as: UTF8.self).lowercased()
            return allowedTags.contains(tagName)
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
                            guard isValidQuotedAttributeBoundary(startByte: i, endByte: endPos, expectedAttribute: expectedAttr) else { return nil }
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
                                  isValidQuotedAttributeBoundary(startByte: i, endByte: i + tLen, expectedAttribute: expectedAttr) else { return nil }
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
        var totalBytes = package.html.utf8.count
        guard totalBytes <= maxTotalOutputBytes else {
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

        let perImageLimit = Int(min(snapshot.limits.maxImageBytes, UInt64(maxTotalOutputBytes)))
        var encodedCache: [String: String] = [:]

        struct PlannedReplacement {
            let range: Range<String.Index>
            let value: String
        }
        var planned: [PlannedReplacement] = []
        planned.reserveCapacity(package.slots.count)

        for slot in package.slots {
            if shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            guard let tokenRange = tokenRanges[slot.token] else {
                return .failure(.renderFailed)
            }

            let tokenBytes = slot.token.utf8.count
            let baseBytesWithoutToken = max(0, totalBytes - tokenBytes)
            let slotMaxBytes = maxTotalOutputBytes - baseBytesWithoutToken
            guard slotMaxBytes >= 0 else {
                return .failure(.budgetExceeded)
            }

            var slotEscaped = ""
            var slotBytes = 0
            var candidateCount = 0
            var firstFailure: RendererExportFailure?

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
                    rawCandidateValue = frag.isEmpty ? (baseDataURI + descSuffix) : (baseDataURI + frag + descSuffix)
                } else {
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
            }

            if candidateCount == 0 {
                if slot.required {
                    return .failure(firstFailure ?? .missingResource)
                }
                totalBytes = baseBytesWithoutToken
                planned.append(PlannedReplacement(range: tokenRange, value: ""))
                continue
            }

            let (nextTotal, overflow) = baseBytesWithoutToken.addingReportingOverflow(slotBytes)
            if overflow || nextTotal > maxTotalOutputBytes {
                return .failure(.budgetExceeded)
            }
            totalBytes = nextTotal
            planned.append(PlannedReplacement(range: tokenRange, value: slotEscaped))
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
