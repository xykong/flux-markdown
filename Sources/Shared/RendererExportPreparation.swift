import Foundation

enum RendererExportFailure: Error {
    case mathematics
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
    case renderFailed

    private static let allowedSlotAttributes: Set<String> = ["src", "srcset", "href", "xlink:href"]

    static func decode(_ value: Any) -> Self? {
        guard let body = value as? [String: Any], let status = body["status"] as? String else { return nil }
        if status == "mathematics" {
            return Set(body.keys) == ["status"] ? .mathematics : nil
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

    /// Finds the single valid occurrence of `token` as a complete quoted attribute value (`="TOKEN"` or `='TOKEN'`).
    /// Returns nil if absent, duplicated, or appearing outside a quoted attribute boundary.
    private static func uniqueAttributeTokenRange(in html: String, token: String) -> Range<String.Index>? {
        guard let first = html.range(of: token) else { return nil }
        // Reject duplicate occurrences so prose/code collisions can never be corrupted or amplify memory.
        if html.range(of: token, range: first.upperBound..<html.endIndex) != nil {
            return nil
        }
        guard first.lowerBound > html.startIndex, first.upperBound < html.endIndex else {
            return nil
        }
        let openQuoteIndex = html.index(before: first.lowerBound)
        let openQuote = html[openQuoteIndex]
        let closeQuote = html[first.upperBound]
        guard (openQuote == "\"" || openQuote == "'"), closeQuote == openQuote else {
            return nil
        }
        // Require `=` immediately before the opening quote (allowing optional ASCII whitespace).
        var eqIdx = openQuoteIndex
        while eqIdx > html.startIndex {
            let prev = html.index(before: eqIdx)
            let ch = html[prev]
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                eqIdx = prev
                continue
            }
            if ch == "=" {
                return first
            }
            return nil
        }
        return nil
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
            guard let tokenRange = uniqueAttributeTokenRange(in: package.html, token: slot.token) else {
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
