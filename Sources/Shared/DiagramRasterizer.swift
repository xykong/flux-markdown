import AppKit
import WebKit
import Foundation

struct DiagramExportRequest {
    let id:String
    let generation:String
    let action:String
    let svg:String
    static func decode(_ body:Any,generation:String)->Self? {
        guard let value=body as? [String:Any],Set(value.keys)==Set(["id","generation","action","svg"]),
              let id=value["id"] as? String,!id.isEmpty,id.utf8.count<=32,id.utf8.allSatisfy({(48...57).contains($0)}),UInt64(id) != nil,
              value["generation"] as? String==generation,
              let action=value["action"] as? String,["copy","png","svg"].contains(action),
              let svg=value["svg"] as? String,
              !svg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              svg.utf8.count<=8*1024*1024 else{return nil}
        return Self(id:id,generation:generation,action:action,svg:svg)
    }
}

private final class SVGExportValidator:NSObject,XMLParserDelegate {
    private static let svgNamespace = "http://www.w3.org/2000/svg"
    private static let xhtmlNamespace = "http://www.w3.org/1999/xhtml"
    private static let xlinkNamespace = "http://www.w3.org/1999/xlink"

    var valid=true
    var width:Double=0,height:Double=0
    var hasViewBox=false
    var nodes=0
    var styleText=""
    var inStyle=false
    var usesPrefixedSVG=false
    private var normalizedBuffer=""
    private var namespaceStack:[String]=[]

    var normalizedSVG:String { normalizedBuffer }

    private static func escapeXMLText(_ text:String)->String {
        var out=""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out+="&amp;"
            case "<": out+="&lt;"
            case ">": out+="&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func escapeXMLAttribute(_ text:String)->String {
        var out=""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out+="&amp;"
            case "<": out+="&lt;"
            case ">": out+="&gt;"
            case "\"": out+="&quot;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static let cssURLRegex = try! NSRegularExpression(pattern: #"url\(([^)]*)\)"#, options: [])
    private static let safeBase64Charset = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/=\r\n\t ")

    private func safeCSS(_ text:String, allowEmbeddedFonts: Bool = false)->Bool {
        let css=text.lowercased()
        guard !css.contains("@import"),!css.contains("\\") else{return false}
        for match in Self.cssURLRegex.matches(in:css,range:NSRange(css.startIndex...,in:css)) {
            guard let range=Range(match.range(at:1),in:css) else{return false}
            let target=css[range].trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"\"'")))
            if target.hasPrefix("#") || target.hasPrefix("data:image/") {
                continue
            }
            // R59 Q-F05: Permit bundled KaTeX WOFF2 font data URIs inside `<style>` @font-face
            // rules emitted for Mermaid foreignObject math labels while rejecting external URLs.
            if allowEmbeddedFonts {
                let prefix: String?
                if target.hasPrefix("data:font/woff2;base64,") {
                    prefix = "data:font/woff2;base64,"
                } else if target.hasPrefix("data:application/font-woff2;base64,") {
                    prefix = "data:application/font-woff2;base64,"
                } else {
                    prefix = nil
                }
                if let prefix {
                    let payload = target.dropFirst(prefix.count)
                    if !payload.isEmpty && payload.unicodeScalars.allSatisfy({ Self.safeBase64Charset.contains($0) }) {
                        continue
                    }
                }
            }
            return false
        }
        return true
    }

    func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        nodes+=1
        if name.lowercased()=="style"{inStyle=true;styleText=""}
        if nodes==1 {
            valid=name=="svg" && namespaceURI==Self.svgNamespace
            width=Double(attributes["width"] ?? "") ?? 0;height=Double(attributes["height"] ?? "") ?? 0
            hasViewBox=attributes.contains { $0.key.caseInsensitiveCompare("viewBox") == .orderedSame && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if namespaceURI==Self.svgNamespace, let q=qualifiedName, q.contains(":") {
            usesPrefixedSVG=true
        }
        if nodes>20000 || (["script","iframe","object","embed","audio","video","set","form","input","meta","link","base"].contains(name.lowercased()) || name.lowercased().hasPrefix("animate")){valid=false}
        for (key,value) in attributes {
            let localKey=key.lowercased().split(separator:":").last.map(String.init) ?? "", lowerValue=value.lowercased()
            if localKey.hasPrefix("on") || (localKey.hasSuffix("href") && !lowerValue.hasPrefix("#") && !lowerValue.hasPrefix("data:image/") && !(name=="a" && (lowerValue.hasPrefix("https://") || lowerValue.hasPrefix("http://")))) || lowerValue.contains("javascript:"){valid=false}
            if (localKey=="style" || lowerValue.contains("url(")) && !safeCSS(lowerValue){valid=false}
            if ["src","srcset","poster","data"].contains(localKey) && !lowerValue.hasPrefix("data:image/"){valid=false}
        }
        if !valid{parser.abortParsing(); return}

        // Build namespace-normalized unprefixed XML in the same pass so prefixed SVG roots
        // like `<s:svg xmlns:s="http://www.w3.org/2000/svg"><s:rect .../></s:svg>` render
        // identically inside HTML5 embedding (Q22-29).
        let effectiveNS = namespaceURI ?? namespaceStack.last ?? ""
        let parentNS = namespaceStack.last ?? ""
        namespaceStack.append(effectiveNS)

        normalizedBuffer.append("<")
        normalizedBuffer.append(name)
        if nodes == 1 {
            normalizedBuffer.append(" xmlns=\"\(Self.svgNamespace)\"")
            if !hasViewBox && width.isFinite && height.isFinite && width > 0 && height > 0 {
                let wStr = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), width)
                let hStr = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), height)
                normalizedBuffer.append(" viewBox=\"0 0 \(wStr) \(hStr)\"")
            }
        } else if !effectiveNS.isEmpty && effectiveNS != parentNS {
            normalizedBuffer.append(" xmlns=\"\(Self.escapeXMLAttribute(effectiveNS))\"")
        }

        var emittedXlinkNS = false
        for (rawKey, rawVal) in attributes.sorted(by: { $0.key < $1.key }) {
            if rawKey == "xmlns" || rawKey.hasPrefix("xmlns:") { continue }
            var outKey = rawKey
            if rawKey.contains(":") {
                let parts = rawKey.split(separator: ":", maxSplits: 1)
                let local = String(parts[1])
                if local == "href" {
                    outKey = "xlink:href"
                    if !emittedXlinkNS {
                        normalizedBuffer.append(" xmlns:xlink=\"\(Self.xlinkNamespace)\"")
                        emittedXlinkNS = true
                    }
                } else if String(parts[0]).lowercased() == "xml" {
                    outKey = rawKey
                } else {
                    outKey = local
                }
            }
            normalizedBuffer.append(" \(outKey)=\"\(Self.escapeXMLAttribute(rawVal))\"")
        }
        normalizedBuffer.append(">")
    }

    func parser(_ parser:XMLParser,foundCharacters string:String){
        if inStyle {
            styleText += string
            normalizedBuffer.append(string)
        } else {
            normalizedBuffer.append(Self.escapeXMLText(string))
        }
    }

    func parser(_ parser:XMLParser,foundCDATA block:Data){
        let text = String(decoding:block,as:UTF8.self)
        if inStyle {
            styleText += text
            normalizedBuffer.append(text)
        } else {
            normalizedBuffer.append(Self.escapeXMLText(text))
        }
    }

    func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
        if !namespaceStack.isEmpty { namespaceStack.removeLast() }
        if name.lowercased()=="style" {
            inStyle=false
            if !safeCSS(styleText, allowEmbeddedFonts: true){valid=false}
            if !valid{parser.abortParsing(); return}
        }
        normalizedBuffer.append("</\(name)>")
    }
}

final class DiagramRasterizer:NSObject,WKNavigationDelegate {
    private var webView:WKWebView?
    private var completion:((Result<Data,Error>)->Void)?
    private var timeoutWorkItem:DispatchWorkItem?
    struct RasterizationPlan {
        let size: CGSize
        let rawWidth: Double
        let rawHeight: Double
        let hasViewBox: Bool
        let usesPrefixedSVG: Bool
        let normalizedSVG: String
    }
    static func rasterizationPlan(_ svg:String)->RasterizationPlan? {
        guard !svg.isEmpty,svg.utf8.count<=8*1024*1024,!svg.localizedCaseInsensitiveContains("<!DOCTYPE"),!svg.localizedCaseInsensitiveContains("<!ENTITY") else{return nil}
        let validator=SVGExportValidator(),parser=XMLParser(data:Data(svg.utf8))
        parser.delegate=validator
        parser.shouldResolveExternalEntities=false
        parser.shouldProcessNamespaces=true
        parser.shouldReportNamespacePrefixes=true
        guard parser.parse(),validator.valid,validator.width.isFinite,validator.height.isFinite,
              validator.width>0,validator.height>0,validator.width<=1_000_000,validator.height<=1_000_000 else{return nil}
        let scale=min(2,2048/max(validator.width,validator.height))
        let size=CGSize(width:max(1,(validator.width*scale).rounded()),height:max(1,(validator.height*scale).rounded()))
        return RasterizationPlan(
            size:size,
            rawWidth:validator.width,
            rawHeight:validator.height,
            hasViewBox:validator.hasViewBox,
            usesPrefixedSVG:validator.usesPrefixedSVG,
            normalizedSVG:validator.normalizedSVG
        )
    }
    static func dimensions(_ svg:String)->CGSize? {
        rasterizationPlan(svg)?.size
    }
    /// Ensures wide viewBox-less SVGs scale their full coordinate system cleanly into the capped raster viewport (S5-23),
    /// normalizes namespace-prefixed SVG roots into inline HTML5 `<svg>` (Q22-29), and preserves any author-provided viewBox verbatim.
    static func prepareSVGForRasterization(_ svg:String,plan:RasterizationPlan)->String {
        if plan.usesPrefixedSVG {
            return plan.normalizedSVG
        }
        guard !plan.hasViewBox else { return svg }
        // Locate the root `<svg` start tag (skipping optional XML declaration / comments / whitespace).
        var idx = svg.startIndex
        while idx < svg.endIndex {
            guard let lt = svg[idx...].firstIndex(of: "<") else { return svg }
            let rest = svg[lt...]
            if rest.hasPrefix("<!--") {
                if let end = rest.range(of: "-->") { idx = end.upperBound; continue }
                return svg
            }
            if rest.hasPrefix("<?") {
                if let end = rest.range(of: "?>") { idx = end.upperBound; continue }
                return svg
            }
            if rest.hasPrefix("<svg") {
                let afterTag = svg.index(lt, offsetBy: 4)
                if afterTag == svg.endIndex || svg[afterTag].isWhitespace || svg[afterTag] == ">" || svg[afterTag] == "/" {
                    let wStr = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), plan.rawWidth)
                    let hStr = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), plan.rawHeight)
                    var updated = svg
                    updated.insert(contentsOf: " viewBox=\"0 0 \(wStr) \(hStr)\"", at: afterTag)
                    return updated
                }
            }
            return svg
        }
        return svg
    }
    static func rasterizationHTML(for svg:String,plan existingPlan:RasterizationPlan? = nil)->(html:String,size:CGSize)? {
        guard let plan = existingPlan ?? rasterizationPlan(svg) else { return nil }
        let preparedSVG=prepareSVGForRasterization(svg,plan:plan)
        let html="<html><head><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:\"></head><body style='margin:0;overflow:hidden'><div id='flux-raster-root' style='width:100vw;height:100vh'>\(preparedSVG)</div><style>#flux-raster-root > svg{width:100vw!important;height:100vh!important;display:block}</style></body></html>"
        return (html, plan.size)
    }
    func render(_ svg:String,plan:RasterizationPlan? = nil,completion:@escaping(Result<Data,Error>)->Void) {
        guard let prepared=Self.rasterizationHTML(for:svg,plan:plan) else{completion(.failure(NSError(domain:"DiagramExport",code:1)));return}
        self.completion=completion
        let config=WKWebViewConfiguration();config.defaultWebpagePreferences.allowsContentJavaScript=false
        let view=WKWebView(frame:CGRect(origin:.zero,size:prepared.size),configuration:config);webView=view;view.navigationDelegate=self
        view.loadHTMLString(prepared.html,baseURL:nil)
        let timeout=DispatchWorkItem{[weak self] in self?.finish(.failure(NSError(domain:"DiagramExport",code:2)))}
        timeoutWorkItem=timeout
        DispatchQueue.main.asyncAfter(deadline:.now()+15,execute:timeout)
    }
    func cancel() {
        finish(.failure(CocoaError(.userCancelled)))
    }
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {
        let configuration=WKSnapshotConfiguration();configuration.afterScreenUpdates=true
        webView.takeSnapshot(with:configuration){[weak self] image,error in
            guard let image,let tiff=image.tiffRepresentation,let bitmap=NSBitmapImageRep(data:tiff),let data=bitmap.representation(using:.png,properties:[:]) else{self?.finish(.failure(error ?? NSError(domain:"DiagramExport",code:3)));return}
            self?.finish(.success(data))
        }
    }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){finish(.failure(error))}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){finish(.failure(error))}
    private func finish(_ result:Result<Data,Error>){
        timeoutWorkItem?.cancel();timeoutWorkItem=nil
        webView?.stopLoading();webView?.navigationDelegate=nil;webView=nil
        guard let completion else{return};self.completion=nil
        completion(result)
    }
}

final class DiagramExportService {
    private struct ActiveJob {
        let key: String
        let isCopy: Bool
        let cancel: () -> Void
    }
    private struct QueuedJob {
        let key: String
        let isCopy: Bool
        let svg: String
        let plan: DiagramRasterizer.RasterizationPlan
        let completion: (Result<Data, Error>) -> Void
    }

    /// Maximum simultaneous live WebView rasterizations for confirmed exports (Q22-30).
    var maxConcurrentRasterizations: Int = 2
    private var activeJobs: [String: ActiveJob] = [:]
    private var queuedJobs: [QueuedJob] = []
    /// Test hook allowing deterministic async rasterization ordering tests without launching WebKit.
    var rasterizeOverride:((String,@escaping(Result<Data,Error>)->Void)->(()->Void)?)?

    /// Testing inspection hook for bounded physical rasterization concurrency (Q22-30).
    var activeRasterizationCountForTesting: Int { activeJobs.count }

    static func write(_ data:Data,to url:URL)throws {
        _ = try writeWithExpectation(data, to: url, expectation: .allowOverwrite, selfPublishedRevision: nil)
    }

    @discardableResult
    static func writeWithExpectation(
        _ data: Data,
        to url: URL,
        expectation: DestinationExpectation,
        selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot? = nil
    ) throws -> BoundedFileReader.FileRevisionSnapshot? {
        try PrivateFileWriter.writeAtomicWithExpectation(
            data,
            to: url,
            directoryPermissions: 0o755,
            filePermissions: 0o644,
            expectation: expectation,
            selfPublishedRevision: selfPublishedRevision,
            verifyWrittenBytes: true
        )
    }

    static func writeToPasteboard(_ data:Data,pasteboard:NSPasteboard,expectedChangeCount:Int?=nil)throws->Bool {
        if let expectedChangeCount,pasteboard.changeCount != expectedChangeCount {
            return false
        }
        pasteboard.clearContents()
        guard pasteboard.setData(data,forType:.png),pasteboard.data(forType:.png)==data else {
            throw NSError(domain:"DiagramExport",code:5)
        }
        return true
    }

    private final class PendingValidationJob {
        let key: String
        let isCopy: Bool
        let completion: (Result<Data, Error>) -> Void
        private let stateLock = NSLock()
        private var pendingSVG: String?
        private var cancelledFlag = false

        init(key: String, isCopy: Bool, svg: String, completion: @escaping (Result<Data, Error>) -> Void) {
            self.key = key
            self.isCopy = isCopy
            self.pendingSVG = svg
            self.completion = completion
        }

        /// R62 Q-F10: Immediately releases the queued SVG payload (up to 8 MiB) on cancellation
        /// and marks the job retired so `validationQueue` skips XML parsing entirely.
        func cancelAndReleasePayload() {
            stateLock.lock()
            cancelledFlag = true
            pendingSVG = nil
            stateLock.unlock()
        }

        /// Atomically claims and releases the queued SVG payload when validation actually begins.
        func claimSVGForValidation() -> String? {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard !cancelledFlag, let svg = pendingSVG else { return nil }
            pendingSVG = nil
            return svg
        }

        var isCancelled: Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return cancelledFlag
        }
    }

    private static let validationQueue = DispatchQueue(
        label: "com.xykong.Markdown.DiagramExport.Validation",
        qos: .userInitiated
    )
    private var pendingValidations: [String: PendingValidationJob] = [:]
    /// Optional test seam observing whether SVG validation ran off the main thread (R59 Q-F18).
    internal var onValidationThreadForTesting: ((Bool) -> Void)?

    func cancelAll() {
        let pendingVal = Array(pendingValidations.values)
        pendingValidations.removeAll()
        for v in pendingVal {
            v.cancelAndReleasePayload()
            v.completion(.failure(CocoaError(.userCancelled)))
        }
        let pending = Array(activeJobs.values)
        activeJobs.removeAll()
        let queued = queuedJobs
        queuedJobs.removeAll()
        for job in pending { job.cancel() }
        for job in queued { job.completion(.failure(CocoaError(.userCancelled))) }
    }

    /// Cancels all in-flight and queued copy rasterizations without touching confirmed file saves (Q22-30, R59 Q-F18).
    func cancelPendingCopies() {
        let valCopyKeys = pendingValidations.values.filter(\.isCopy).map(\.key)
        var cancelledValidations: [PendingValidationJob] = []
        for k in valCopyKeys {
            if let v = pendingValidations.removeValue(forKey: k) {
                v.cancelAndReleasePayload()
                cancelledValidations.append(v)
            }
        }
        let copyKeys = activeJobs.values.filter(\.isCopy).map(\.key)
        var toCancel: [ActiveJob] = []
        for k in copyKeys {
            if let job = activeJobs.removeValue(forKey: k) {
                toCancel.append(job)
            }
        }
        var cancelledQueued: [QueuedJob] = []
        queuedJobs.removeAll { job in
            if job.isCopy {
                cancelledQueued.append(job)
                return true
            }
            return false
        }
        for v in cancelledValidations { v.completion(.failure(CocoaError(.userCancelled))) }
        for job in toCancel { job.cancel() }
        for job in cancelledQueued { job.completion(.failure(CocoaError(.userCancelled))) }
        drainQueuedRasterizations()
    }

    private func drainQueuedRasterizations() {
        let limit = max(1, maxConcurrentRasterizations)
        while activeJobs.count < limit, !queuedJobs.isEmpty {
            let next = queuedJobs.removeFirst()
            startRasterization(next)
        }
    }

    private func startRasterization(_ job: QueuedJob) {
        let key = job.key
        var settled = false
        let finishOnce: (Result<Data, Error>) -> Void = { [weak self] result in
            guard !settled else { return }
            settled = true
            self?.activeJobs.removeValue(forKey: key)
            job.completion(result)
            self?.drainQueuedRasterizations()
        }

        if let override = rasterizeOverride {
            var cancelClosure: (() -> Void)?
            var completedSynchronously = false
            let cancel = override(job.svg) { result in
                completedSynchronously = true
                finishOnce(result)
            }
            cancelClosure = cancel
            if !completedSynchronously && !settled {
                activeJobs[key] = ActiveJob(key: key, isCopy: job.isCopy) {
                    cancelClosure?()
                    finishOnce(.failure(CocoaError(.userCancelled)))
                }
            }
            return
        }

        let rasterizer = DiagramRasterizer()
        activeJobs[key] = ActiveJob(key: key, isCopy: job.isCopy) {
            rasterizer.cancel()
        }
        rasterizer.render(job.svg, plan: job.plan) { result in
            finishOnce(result)
        }
    }

    /// Produces the final export bytes (raw SVG or rasterized PNG) using a single validated
    /// `RasterizationPlan` computed off the main thread, cancelling superseded copies and bounding
    /// live WebView concurrency (Q22-29, Q22-30, R59 Q-F18).
    func prepareData(_ request:DiagramExportRequest,completion:@escaping(Result<Data,Error>)->Void) {
        let isCopy = (request.action == "copy")
        if isCopy {
            // Cancel any superseded in-flight/queued copy validations and rasterizations immediately
            // so rapid clicks never block the UI thread or spawn unbounded simultaneous WebViews (Q22-30, R59 Q-F18).
            cancelPendingCopies()
        }
        let key = request.generation + ":" + request.id + ":" + UUID().uuidString
        let pendingVal = PendingValidationJob(key: key, isCopy: isCopy, svg: request.svg, completion: completion)
        pendingValidations[key] = pendingVal
        let action = request.action
        let validationObserver = onValidationThreadForTesting

        Self.validationQueue.async { [weak self, weak pendingVal] in
            // R62 Q-F10: Skip validation completely if this queued job was superseded or cancelled
            // before reaching the front of `validationQueue` (and never retain its SVG string).
            guard let pendingVal, let svg = pendingVal.claimSVGForValidation() else {
                return
            }
            validationObserver?(Thread.isMainThread)
            let plan = DiagramRasterizer.rasterizationPlan(svg)
            DispatchQueue.main.async {
                guard let self,
                      let entry = self.pendingValidations.removeValue(forKey: key),
                      entry === pendingVal,
                      !entry.isCancelled else {
                    return
                }
                guard let plan else {
                    entry.completion(.failure(NSError(domain: "DiagramExport", code: 1)))
                    return
                }
                if action == "svg" {
                    entry.completion(.success(Data(svg.utf8)))
                    return
                }
                let job = QueuedJob(key: key, isCopy: isCopy, svg: svg, plan: plan, completion: entry.completion)
                if self.activeJobs.count < max(1, self.maxConcurrentRasterizations) {
                    self.startRasterization(job)
                } else {
                    self.queuedJobs.append(job)
                }
            }
        }
    }

    func perform(_ request:DiagramExportRequest,destination:URL?=nil,pasteboard:NSPasteboard = .general,completion:@escaping(Result<String,Error>)->Void) {
        prepareData(request) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                do {
                    if request.action=="copy" {
                        _ = try Self.writeToPasteboard(data,pasteboard:pasteboard)
                        completion(.success("copied"))
                    } else if let destination {
                        try Self.write(data,to:destination)
                        completion(.success("saved"))
                    } else {
                        completion(.success("cancelled"))
                    }
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }
}
