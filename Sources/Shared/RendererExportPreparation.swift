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

    private static func escapeHTMLAttribute(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            switch ch {
            case "&": out.append("&amp;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func sanitizeFragment(_ fragment: String?) -> String {
        guard let fragment, fragment.hasPrefix("#"), fragment.count > 1 else { return "" }
        if fragment.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "<" || $0 == ">" }) {
            return ""
        }
        return fragment
    }

    /// Indexes all slot tokens in ONE linear UTF-8 traversal over `html`, enforcing:
    /// 1. Every token occurs strictly once in the entire document (never duplicated in prose/code).
    /// 2. Every occurrence is a complete quoted HTML attribute value (`="TOKEN"` or `='TOKEN'`).
    /// Returns nil on any missing, duplicated, or non-attribute occurrence.
    private static func indexUniqueAttributeTokens(
        in html: String,
        tokens: [String],
        shouldCancel: (() -> Bool)? = nil
    ) -> [String: Range<String.Index>]? {
        guard !tokens.isEmpty else { return [:] }
        var expected = Set<String>()
        expected.reserveCapacity(tokens.count)
        for t in tokens {
            guard !t.isEmpty, expected.insert(t).inserted else { return nil }
        }

        // Compute longest common UTF-8 prefix across all tokens. Production tokens from
        // `exportHTMLPackage()` always share `__FLUX_EXPORT_IMG_<nonce>_` (>= 24 bytes),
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

        // Map UTF-8 byte offsets back to String.Index in O(1) via UTF8View index advancing.
        // Because hits are discovered strictly left-to-right, maintaining a running (offset, index)
        // pair converts every hit to String.Index in O(N) total across the whole document.
        var cursorOffset = 0
        var cursorIndex = utf8View.startIndex
        func stringIndex(atByteOffset target: Int) -> String.Index {
            let delta = target - cursorOffset
            cursorIndex = utf8View.index(cursorIndex, offsetBy: delta)
            cursorOffset = target
            return cursorIndex
        }

        func isValidQuotedAttributeBoundary(startByte: Int, endByte: Int) -> Bool {
            guard startByte > 0, endByte < n else { return false }
            let openQuote = htmlBytes[startByte - 1]
            let closeQuote = htmlBytes[endByte]
            guard (openQuote == 0x22 || openQuote == 0x27), closeQuote == openQuote else { return false }
            var eqPos = startByte - 2
            while eqPos >= 0 {
                let b = htmlBytes[eqPos]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    eqPos -= 1
                    continue
                }
                return b == 0x3D // '='
            }
            return false
        }

        var found: [String: Range<String.Index>] = [:]
        found.reserveCapacity(tokens.count)

        if commonPrefix.count >= 4 {
            // Fast single-pass prefix scan: check the shared prefix and match suffix against exact token set.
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
                        // Look for closing quote or end of candidate token within maxTokenLen.
                        var endPos = i + pLen
                        let scanLimit = min(n, i + maxTokenLen)
                        while endPos < scanLimit && htmlBytes[endPos] != 0x22 && htmlBytes[endPos] != 0x27 {
                            // Also check if an exact token ended at any prefix (catches bare prose duplicates).
                            endPos += 1
                        }
                        let candidate = String(decoding: htmlBytes[i..<endPos], as: UTF8.self)
                        if expected.contains(candidate) {
                            if found[candidate] != nil { return nil }
                            guard isValidQuotedAttributeBoundary(startByte: i, endByte: endPos) else { return nil }
                            let lower = stringIndex(atByteOffset: i)
                            let upper = stringIndex(atByteOffset: endPos)
                            found[candidate] = lower..<upper
                            i = endPos
                            continue
                        }
                        // Check if any expected token is a prefix right here (duplicate token in prose/code).
                        for tokenBytes in tokenBytesList {
                            let tLen = tokenBytes.count
                            if i + tLen <= n && htmlBytes[i..<(i + tLen)].elementsEqual(tokenBytes) {
                                // Duplicate or non-attribute occurrence!
                                return nil
                            }
                        }
                    }
                }
                i += 1
            }
        } else {
            // General single-pass bucketed byte scan for arbitrary synthetic tokens.
            var buckets: [[(token: String, bytes: [UInt8])]] = Array(repeating: [], count: 256)
            for (idx, bytes) in tokenBytesList.enumerated() {
                buckets[Int(bytes[0])].append((tokens[idx], bytes))
            }
            // Sort longer tokens first in each bucket.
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
                            if found[entry.token] != nil { return nil }
                            guard isValidQuotedAttributeBoundary(startByte: i, endByte: i + tLen) else { return nil }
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
        shouldCancel: (() -> Bool)? = nil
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
            tokens: package.slots.map(\.token),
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

            var renderedCandidates: [String] = []
            var firstFailure: RendererExportFailure?

            for candidate in slot.candidates {
                if shouldCancel?() == true {
                    return .failure(.documentChanged)
                }
                let resolvedURL: String
                if candidate.isLocal {
                    guard let resource = snapshot.resolve(rawTarget: candidate.url) else {
                        if firstFailure == nil { firstFailure = .missingResource }
                        continue
                    }
                    let baseDataURI: String
                    if let cached = encodedCache[resource.canonicalPath] {
                        baseDataURI = cached
                    } else {
                        do {
                            let bytes = try resource.readBounded(
                                maxBytes: perImageLimit,
                                verifyRevision: true,
                                shouldCancel: shouldCancel
                            )
                            let encoded = "data:\(resource.mimeType);base64,\(bytes.base64EncodedString())"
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
                    let frag = sanitizeFragment(candidate.fragment)
                    resolvedURL = frag.isEmpty ? baseDataURI : (baseDataURI + frag)
                } else {
                    resolvedURL = candidate.url
                }

                if slot.attribute == "srcset", let desc = candidate.descriptor, !desc.isEmpty {
                    renderedCandidates.append("\(resolvedURL) \(desc)")
                } else {
                    renderedCandidates.append(resolvedURL)
                }
            }

            if renderedCandidates.isEmpty {
                if slot.required {
                    return .failure(firstFailure ?? .missingResource)
                }
                let tokenBytes = slot.token.utf8.count
                totalBytes = max(0, totalBytes - tokenBytes)
                planned.append(PlannedReplacement(range: tokenRange, value: ""))
                continue
            }

            let joined = slot.attribute == "srcset"
                ? renderedCandidates.joined(separator: ", ")
                : renderedCandidates[0]
            let escapedValue = escapeHTMLAttribute(joined)
            let tokenBytes = slot.token.utf8.count
            let replacementBytes = escapedValue.utf8.count
            let (afterRemove, _) = totalBytes.subtractingReportingOverflow(tokenBytes)
            let (nextTotal, overflow) = max(0, afterRemove).addingReportingOverflow(replacementBytes)
            if overflow || nextTotal > maxTotalOutputBytes {
                return .failure(.budgetExceeded)
            }
            totalBytes = nextTotal
            planned.append(PlannedReplacement(range: tokenRange, value: escapedValue))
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
