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

struct ExportImageSlot: Equatable {
    let token: String
    let target: String
    let required: Bool
    let context: String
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
                      let target = raw["target"] as? String, !target.isEmpty,
                      let required = raw["required"] as? Bool,
                      let context = raw["context"] as? String else { return nil }
                slots.append(ExportImageSlot(token: token, target: target, required: required, context: context))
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
        const pkg = window.exportHTMLPackage();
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
/// Replaces ONLY structured image slots produced by `window.exportHTMLPackage()` using a frozen
/// snapshot of descriptor-bound authorized resources, never running a whole-HTML regex over body text or links.
enum HTMLExportAssembler {
    static let defaultMaxTotalOutputBytes: Int = 64 * 1024 * 1024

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
        var replacements: [(token: String, value: String, context: String)] = []
        replacements.reserveCapacity(package.slots.count)

        for slot in package.slots {
            if shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            guard let resource = snapshot.resolve(rawTarget: slot.target) else {
                if slot.required {
                    return .failure(.missingResource)
                }
                replacements.append((slot.token, "", slot.context))
                continue
            }

            let dataURI: String
            if let cached = encodedCache[resource.canonicalPath] {
                dataURI = cached
            } else {
                do {
                    let bytes = try resource.readBounded(
                        maxBytes: perImageLimit,
                        verifyRevision: true,
                        shouldCancel: shouldCancel
                    )
                    let encoded = "data:\(resource.mimeType);base64,\(bytes.base64EncodedString())"
                    encodedCache[resource.canonicalPath] = encoded
                    dataURI = encoded
                } catch let error as CocoaError where error.code == .userCancelled {
                    return .failure(.documentChanged)
                } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                    if slot.required { return .failure(.resourceModified) }
                    replacements.append((slot.token, "", slot.context))
                    continue
                } catch let error as CocoaError where error.code == .fileReadTooLarge {
                    return .failure(.budgetExceeded)
                } catch {
                    if slot.required { return .failure(.missingResource) }
                    replacements.append((slot.token, "", slot.context))
                    continue
                }
            }

            let tokenBytes = slot.token.utf8.count
            let replacementBytes = dataURI.utf8.count
            let delta = max(0, replacementBytes - tokenBytes)
            let (nextTotal, overflow) = totalBytes.addingReportingOverflow(delta)
            if overflow || nextTotal > maxTotalOutputBytes {
                return .failure(.budgetExceeded)
            }
            totalBytes = nextTotal
            replacements.append((slot.token, dataURI, slot.context))
        }

        var html = package.html
        for item in replacements {
            if shouldCancel?() == true {
                return .failure(.documentChanged)
            }
            if item.value.isEmpty && item.context == "srcset" {
                // Cleanly drop unavailable optional srcset candidate (with optional descriptor and comma separator).
                let escaped = NSRegularExpression.escapedPattern(for: item.token)
                let candidatePattern = "(?:,\\s*)?\(escaped)(?:\\s+[^,\"']+)?(?:\\s*,\\s*)?"
                if let regex = try? NSRegularExpression(pattern: candidatePattern) {
                    let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
                    html = regex.stringByReplacingMatches(in: html, options: [], range: nsRange, withTemplate: "")
                } else {
                    html = html.replacingOccurrences(of: item.token, with: "")
                }
            } else {
                html = html.replacingOccurrences(of: item.token, with: item.value)
            }
        }

        guard html.utf8.count <= maxTotalOutputBytes else {
            return .failure(.budgetExceeded)
        }
        return .success(html)
    }
}
