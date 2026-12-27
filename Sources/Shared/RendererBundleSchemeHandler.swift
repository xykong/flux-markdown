import Darwin
import WebKit
import os.log

final class RendererBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "flux-renderer"
    /// Hard upper bound for a single bundled renderer asset (32 MiB) so a corrupt/unexpected file
    /// cannot exhaust extension memory (Q22-25).
    static let maxResourceBytes = 32 * 1024 * 1024

    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "RendererBundleSchemeHandler")
    private let rootDirectory: URL
    private let taskLock = NSLock()
    private var activeTasks: [ObjectIdentifier: UUID] = [:]
    /// Shared bounded admission pool across all handler instances (including WebView rebuilds)
    /// so stopped tasks are cancelled and released BEFORE occupying a physical worker thread and
    /// concurrent physical bundle reads remain capped at 4 globally (R42 F-13).
    private final class BundleReadAdmissionPool {
        struct PendingRead {
            let key: ObjectIdentifier
            let token: UUID
            weak var handler: RendererBundleSchemeHandler?
            let work: () -> Void
        }
        static let shared = BundleReadAdmissionPool(maxConcurrent: 4)
        private let lock = NSLock()
        private let maxConcurrent: Int
        private var activeCount: Int = 0
        private var pending: [PendingRead] = []
        private let ioQueue = DispatchQueue(
            label: "com.xykong.Markdown.RendererBundleScheme.IO",
            qos: .userInitiated,
            attributes: .concurrent
        )

        init(maxConcurrent: Int) {
            self.maxConcurrent = max(1, maxConcurrent)
        }

        func enqueue(key: ObjectIdentifier, token: UUID, handler: RendererBundleSchemeHandler, work: @escaping () -> Void) {
            var toRun: (() -> Void)?
            lock.lock()
            if activeCount < maxConcurrent {
                activeCount += 1
                toRun = work
            } else {
                pending.append(PendingRead(key: key, token: token, handler: handler, work: work))
            }
            lock.unlock()
            if let toRun {
                dispatchWork(toRun)
            }
        }

        func cancelPending(key: ObjectIdentifier, handler: RendererBundleSchemeHandler) {
            lock.lock()
            pending.removeAll { item in
                item.handler == nil || (item.handler === handler && item.key == key)
            }
            lock.unlock()
        }

        var metricsForTesting: (active: Int, pending: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (activeCount, pending.count)
        }

        private func dispatchWork(_ work: @escaping () -> Void) {
            ioQueue.async { [weak self] in
                work()
                self?.finishOneAndDrain()
            }
        }

        private func finishOneAndDrain() {
            var nextWork: (() -> Void)?
            lock.lock()
            while !pending.isEmpty {
                let candidate = pending.removeFirst()
                if let h = candidate.handler, h.isTaskActive(candidate.key, token: candidate.token) {
                    nextWork = candidate.work
                    break
                }
            }
            if nextWork == nil {
                activeCount = max(0, activeCount - 1)
            }
            lock.unlock()
            if let nextWork {
                dispatchWork(nextWork)
            }
        }
    }

    internal static var poolMetricsForTesting: (active: Int, pending: Int) {
        BundleReadAdmissionPool.shared.metricsForTesting
    }
    /// Optional testing seam replacing disk file reading to verify non-blocking main-queue delivery
    /// and cancellation between chunks (Q22-25).
    var fileReaderForTesting: ((URL, _ isActive: @escaping () -> Bool) throws -> Data)?

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        super.init()
    }

    convenience init?(bundle: Bundle) {
        guard let indexURL = Self.findIndexHtml(in: bundle) else {
            return nil
        }
        self.init(rootDirectory: indexURL.deletingLastPathComponent())
    }

    private func isTaskActive(_ key: ObjectIdentifier, token: UUID) -> Bool {
        taskLock.lock()
        defer { taskLock.unlock() }
        return activeTasks[key] == token
    }

    private func claimTerminalDelivery(_ key: ObjectIdentifier, token: UUID) -> Bool {
        taskLock.lock()
        defer { taskLock.unlock() }
        guard activeTasks[key] == token else { return false }
        activeTasks.removeValue(forKey: key)
        return true
    }

    private static func readBoundedResource(at fileURL: URL, isActive: () -> Bool) throws -> Data {
        guard isActive() else { throw CocoaError(.userCancelled) }
        let fd: Int32 = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        guard st.st_size >= 0 && UInt64(st.st_size) <= UInt64(maxResourceBytes) else {
            throw CocoaError(.fileReadTooLarge)
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), 256 * 1024))
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            guard isActive() else { throw CocoaError(.userCancelled) }
            let remaining = (maxResourceBytes + 1) - data.count
            if remaining <= 0 { throw CocoaError(.fileReadTooLarge) }
            let toRead = min(chunkSize, remaining)
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, toRead)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if bytesRead == 0 { break }
            data.append(buffer, count: bytesRead)
            if data.count > maxResourceBytes {
                throw CocoaError(.fileReadTooLarge)
            }
        }
        return data
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        taskLock.lock()
        activeTasks[key] = token
        taskLock.unlock()

        guard let url = urlSchemeTask.request.url else {
            if claimTerminalDelivery(key, token: token) {
                urlSchemeTask.didFailWithError(NSError(
                    domain: "RendererBundleSchemeHandler",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Renderer resource not found or outside bundle"]
                ))
            }
            return
        }

        let testReader = fileReaderForTesting
        BundleReadAdmissionPool.shared.enqueue(key: key, token: token, handler: self) { [weak self] in
            guard let self else { return }

            let checkActive: () -> Bool = { [weak self] in
                self?.isTaskActive(key, token: token) ?? false
            }
            guard checkActive() else { return }

            guard let fileURL = self.resolveContainedFileURL(from: url) else {
                DispatchQueue.main.async {
                    if self.claimTerminalDelivery(key, token: token) {
                        urlSchemeTask.didFailWithError(NSError(
                            domain: "RendererBundleSchemeHandler",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Renderer resource not found or outside bundle"]
                        ))
                    }
                }
                return
            }

            let readResult = Result<Data, Error> {
                if let testReader {
                    return try testReader(fileURL, checkActive)
                }
                return try Self.readBoundedResource(at: fileURL, isActive: checkActive)
            }

            guard checkActive() else { return }

            DispatchQueue.main.async {
                switch readResult {
                case .success(let data):
                    let response = self.buildResponse(for: url, fileURL: fileURL, data: data)
                    // Recheck task ownership around each main-queue WebKit callback so a synchronous
                    // `stop` invoked during `didReceive(response)` or `didReceive(data)` halts further delivery (Q9-14, Q22-25).
                    guard self.isTaskActive(key, token: token) else { return }
                    urlSchemeTask.didReceive(response)
                    guard self.isTaskActive(key, token: token) else { return }
                    urlSchemeTask.didReceive(data)
                    guard self.claimTerminalDelivery(key, token: token) else { return }
                    urlSchemeTask.didFinish()
                case .failure(let error):
                    let nsError = error as NSError
                    if !(nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.userCancelled.rawValue) {
                        os_log("Failed to load renderer resource %{private}@ (domain=%{public}@ code=%ld)", log: self.logger, type: .error, fileURL.lastPathComponent, nsError.domain, nsError.code)
                    }
                    if self.claimTerminalDelivery(key, token: token) {
                        urlSchemeTask.didFailWithError(error)
                    }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        taskLock.lock()
        activeTasks.removeValue(forKey: key)
        taskLock.unlock()
        BundleReadAdmissionPool.shared.cancelPending(key: key, handler: self)
        os_log("Stopped renderer resource load: %{private}@", log: logger, type: .debug, urlSchemeTask.request.url?.path ?? "unknown")
    }

    func resolveContainedFileURL(from url: URL) -> URL? {
        let resourcePath = normalizedResourcePath(from: url)
        let candidate = rootDirectory
            .appendingPathComponent(resourcePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()

        return isContained(candidate, in: rootDirectory) ? candidate : nil
    }

    func buildResponse(for url: URL, fileURL: URL, data: Data) -> URLResponse {
        let mime = mimeType(for: fileURL)
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache, no-store, must-revalidate"
        ]

        if let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            return response
        }

        return URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
    }

    static func rendererURL(for relativePath: String = "index.html") -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "bundle"
        components.path = "/" + relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return components.url!
    }

    static func findIndexHtml(in bundle: Bundle) -> URL? {
        if let url = bundle.url(forResource: "index", withExtension: "html", subdirectory: "WebRenderer") {
            return url
        }
        if let url = bundle.url(forResource: "index", withExtension: "html", subdirectory: "dist") {
            return url
        }
        return bundle.url(forResource: "index", withExtension: "html")
    }

    private func normalizedResourcePath(from url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil

        let path = components?.percentEncodedPath.removingPercentEncoding ?? url.path
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "index.html" : trimmed
    }

    private func mimeType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        default: return "application/octet-stream"
        }
    }

    private func isContained(_ url: URL, in baseDirectory: URL) -> Bool {
        let basePath = baseDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let filePath = url.resolvingSymlinksInPath().standardizedFileURL.path
        if filePath == basePath { return true }
        return filePath.hasPrefix(basePath.hasSuffix("/") ? basePath : "\(basePath)/")
    }
}
