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
    private var activeTasks: [ObjectIdentifier: (token: UUID, timeoutWork: DispatchWorkItem?, ticket: BundleReadAdmissionPool.Ticket?)] = [:]
    /// Self-contained bounded admission pool shared across all handler instances (including WebView
    /// rebuilds) with active/stalled quarantine and a serialized healthy reserve lane so stalled
    /// bundle volumes cannot permanently starve healthy renderer loads (R42 F-13, R53 Q-04).
    /// Kept strictly self-contained (zero cross-file Swift dependencies) so standalone probes
    /// compiling `RendererBundleSchemeHandler.swift` directly always link cleanly.
    internal final class BundleReadAdmissionPool {
        final class Ticket {
            fileprivate weak var pool: BundleReadAdmissionPool?
            fileprivate let pathKey: String?
            fileprivate let usesReserveLane: Bool
            fileprivate var timedOut = false
            fileprivate var finished = false

            fileprivate init(pool: BundleReadAdmissionPool, pathKey: String?, usesReserveLane: Bool) {
                self.pool = pool
                self.pathKey = pathKey
                self.usesReserveLane = usesReserveLane
            }

            func markTimedOut() {
                pool?.transitionTicketToStalled(self)
            }

            func finishPhysicalWork() {
                pool?.finishTicketPhysicalWork(self)
            }
        }

        struct PendingRead {
            let key: ObjectIdentifier
            let token: UUID
            let pathKey: String
            weak var handler: RendererBundleSchemeHandler?
            let work: (Ticket) -> Void
            let onExhausted: (() -> Void)?
        }
        static let shared = BundleReadAdmissionPool(maxConcurrent: 4, maxStalledTotal: 16)
        private let lock = NSLock()
        private let maxActive: Int
        private let maxStalledTotal: Int
        private let maxReserveStalled = 1
        private var activeCount = 0
        private var stalledCount = 0
        private var reserveActive = false
        private var reserveStalledCount = 0
        private var stalledByPath: [String: Int] = [:]
        private var pending: [PendingRead] = []
        private let ioQueue = DispatchQueue(
            label: "com.xykong.Markdown.RendererBundleScheme.IO",
            qos: .userInitiated,
            attributes: .concurrent
        )

        init(maxConcurrent: Int, maxStalledTotal: Int? = nil) {
            let activeCap = max(1, maxConcurrent)
            self.maxActive = activeCap
            self.maxStalledTotal = max(activeCap, maxStalledTotal ?? (activeCap * 4))
        }

        private func tryAcquireLocked(pathKey: String?) -> Ticket? {
            if let pathKey, (stalledByPath[pathKey] ?? 0) > 0 {
                return nil
            }
            if activeCount < maxActive && (activeCount + stalledCount) < maxStalledTotal {
                activeCount += 1
                return Ticket(pool: self, pathKey: pathKey, usesReserveLane: false)
            }
            // R54 Q-01: Bound reserve-lane timeouts with `maxReserveStalled` so repeated stalled
            // reserve reads cannot grow the physical worker pool past `maxStalledTotal + 1`.
            if let pathKey, !pathKey.isEmpty, (stalledByPath[pathKey] ?? 0) == 0,
               !reserveActive, reserveStalledCount < maxReserveStalled, activeCount < maxActive, stalledCount > 0 {
                reserveActive = true
                return Ticket(pool: self, pathKey: pathKey, usesReserveLane: true)
            }
            return nil
        }

        internal func tryAcquireForTesting(pathKey: String?) -> Ticket? {
            lock.lock()
            defer { lock.unlock() }
            return tryAcquireLocked(pathKey: pathKey)
        }

        /// R59 Q-F01: Serialize ticket state transitions and pool counters under one lock so a
        /// concurrent `stop` and physical read completion can never leave an orphan stalled record.
        fileprivate func transitionTicketToStalled(_ ticket: Ticket) {
            lock.lock()
            guard !ticket.timedOut, !ticket.finished, ticket.pool === self else {
                lock.unlock()
                return
            }
            ticket.timedOut = true
            if ticket.usesReserveLane {
                reserveActive = false
                reserveStalledCount += 1
            } else {
                activeCount = max(0, activeCount - 1)
            }
            stalledCount += 1
            if let pathKey = ticket.pathKey {
                stalledByPath[pathKey, default: 0] += 1
            }
            lock.unlock()
            drainPending()
        }

        fileprivate func finishTicketPhysicalWork(_ ticket: Ticket) {
            lock.lock()
            guard !ticket.finished, ticket.pool === self else {
                lock.unlock()
                return
            }
            let wasTimedOut = ticket.timedOut
            ticket.finished = true
            ticket.pool = nil
            if wasTimedOut {
                stalledCount = max(0, stalledCount - 1)
                if ticket.usesReserveLane {
                    reserveStalledCount = max(0, reserveStalledCount - 1)
                }
                if let pathKey = ticket.pathKey, let count = stalledByPath[pathKey] {
                    if count <= 1 {
                        stalledByPath.removeValue(forKey: pathKey)
                    } else {
                        stalledByPath[pathKey] = count - 1
                    }
                }
            } else if ticket.usesReserveLane {
                reserveActive = false
            } else {
                activeCount = max(0, activeCount - 1)
            }
            lock.unlock()
            drainPending()
        }

        private var isHardExhaustedLocked: Bool {
            (activeCount + stalledCount) >= maxStalledTotal
                && reserveStalledCount >= maxReserveStalled
                && activeCount == 0
                && !reserveActive
        }

        var isAdmissionExhausted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isHardExhaustedLocked
        }

        func enqueue(
            key: ObjectIdentifier,
            token: UUID,
            pathKey: String,
            handler: RendererBundleSchemeHandler,
            onExhausted: (() -> Void)? = nil,
            work: @escaping (Ticket) -> Void
        ) {
            var immediate: (Ticket, (Ticket) -> Void)?
            var exhaustedCallback: (() -> Void)?
            lock.lock()
            if let ticket = tryAcquireLocked(pathKey: pathKey) {
                immediate = (ticket, work)
            } else if isHardExhaustedLocked {
                exhaustedCallback = onExhausted
            } else {
                pending.append(PendingRead(key: key, token: token, pathKey: pathKey, handler: handler, work: work, onExhausted: onExhausted))
            }
            lock.unlock()
            if let (ticket, fn) = immediate {
                dispatchWork(ticket: ticket, work: fn)
            } else if let exhaustedCallback {
                exhaustedCallback()
            }
        }

        func markTimedOut(_ ticket: Ticket) {
            ticket.markTimedOut()
            drainPending()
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
            let a = activeCount + (reserveActive ? 1 : 0)
            let p = pending.count
            lock.unlock()
            return (a, p)
        }

        var countsForTesting: (active: Int, stalled: Int, pending: Int) {
            lock.lock()
            let a = activeCount + (reserveActive ? 1 : 0)
            let s = stalledCount
            let p = pending.count
            lock.unlock()
            return (a, s, p)
        }

        private func dispatchWork(ticket: Ticket, work: @escaping (Ticket) -> Void) {
            ioQueue.async { [weak self] in
                defer {
                    ticket.finishPhysicalWork()
                    self?.drainPending()
                }
                work(ticket)
            }
        }

        private func drainPending() {
            var toDispatch: [(Ticket, (Ticket) -> Void)] = []
            var exhaustedCallbacks: [() -> Void] = []
            lock.lock()
            var idx = 0
            while idx < pending.count {
                let candidate = pending[idx]
                guard let h = candidate.handler, h.isTaskActive(candidate.key, token: candidate.token) else {
                    pending.remove(at: idx)
                    continue
                }
                if let ticket = tryAcquireLocked(pathKey: candidate.pathKey) {
                    pending.remove(at: idx)
                    toDispatch.append((ticket, candidate.work))
                } else {
                    idx += 1
                }
            }
            if isHardExhaustedLocked && !pending.isEmpty {
                for candidate in pending {
                    if let cb = candidate.onExhausted {
                        exhaustedCallbacks.append(cb)
                    }
                }
                pending.removeAll()
            }
            lock.unlock()
            for (ticket, fn) in toDispatch {
                dispatchWork(ticket: ticket, work: fn)
            }
            for cb in exhaustedCallbacks {
                cb()
            }
        }
    }

    internal static var poolMetricsForTesting: (active: Int, pending: Int) {
        BundleReadAdmissionPool.shared.metricsForTesting
    }
    internal static var poolCountsForTesting: (active: Int, stalled: Int, pending: Int) {
        BundleReadAdmissionPool.shared.countsForTesting
    }
    /// Injectable admission pool for isolated concurrency/quarantine testing (defaults to `.shared`).
    internal var admissionPoolForTesting: BundleReadAdmissionPool = .shared
    /// Configurable logical read deadline for bundle asset reads (R53 Q-04).
    internal var readTimeoutForTesting: TimeInterval?
    private let defaultReadTimeoutSeconds: TimeInterval = 10.0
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
        return activeTasks[key]?.token == token
    }

    private func attachTicket(_ ticket: BundleReadAdmissionPool.Ticket, for key: ObjectIdentifier, token: UUID) -> Bool {
        taskLock.lock()
        defer { taskLock.unlock() }
        guard var entry = activeTasks[key], entry.token == token else { return false }
        entry.ticket = ticket
        activeTasks[key] = entry
        return true
    }

    private func claimTerminalDelivery(_ key: ObjectIdentifier, token: UUID) -> (claimed: Bool, ticket: BundleReadAdmissionPool.Ticket?) {
        taskLock.lock()
        defer { taskLock.unlock() }
        guard let entry = activeTasks[key], entry.token == token else { return (false, nil) }
        activeTasks.removeValue(forKey: key)
        entry.timeoutWork?.cancel()
        return (true, entry.ticket)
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
        let pool = admissionPoolForTesting

        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(
                domain: "RendererBundleSchemeHandler",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Renderer resource not found or outside bundle"]
            ))
            return
        }

        let pathKey = "\(rootDirectory.path)/\(normalizedResourcePath(from: url))"
        let timeoutSeconds = max(0.05, readTimeoutForTesting ?? defaultReadTimeoutSeconds)
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let outcome = self.claimTerminalDelivery(key, token: token)
            guard outcome.claimed else { return }
            pool.cancelPending(key: key, handler: self)
            if let ticket = outcome.ticket {
                pool.markTimedOut(ticket)
            }
            urlSchemeTask.didFailWithError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
        }

        taskLock.lock()
        activeTasks[key] = (token: token, timeoutWork: timeoutWork, ticket: nil)
        taskLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)

        let testReader = fileReaderForTesting
        let capturedRoot = rootDirectory
        let capturedLogger = logger
        pool.enqueue(
            key: key,
            token: token,
            pathKey: pathKey,
            handler: self,
            onExhausted: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.claimTerminalDelivery(key, token: token).claimed else { return }
                    urlSchemeTask.didFailWithError(NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN)))
                }
            }
        ) { [weak self] ticket in
            guard let self else { return }
            guard self.attachTicket(ticket, for: key, token: token) else { return }

            let checkActive: () -> Bool = { [weak self] in
                self?.isTaskActive(key, token: token) ?? false
            }
            guard checkActive() else { return }

            guard let fileURL = self.resolveContainedFileURL(from: url) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.claimTerminalDelivery(key, token: token).claimed else { return }
                    urlSchemeTask.didFailWithError(NSError(
                        domain: "RendererBundleSchemeHandler",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Renderer resource not found or outside bundle"]
                    ))
                }
                return
            }

            // Perform potentially blocking filesystem I/O without retaining `self` strongly across
            // the blocking read so torn-down handlers release immediately even on stalled volumes.
            let readResult = Self.executeBoundedReadOffMain(
                fileURL: fileURL,
                rootDirectory: capturedRoot,
                testReader: testReader,
                checkActive: checkActive
            )

            guard checkActive() else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch readResult {
                case .success(let data):
                    let response = self.buildResponse(for: url, fileURL: fileURL, data: data)
                    // Recheck task ownership around each main-queue WebKit callback so a synchronous
                    // `stop` invoked during `didReceive(response)` or `didReceive(data)` halts further delivery (Q9-14, Q22-25).
                    guard self.isTaskActive(key, token: token) else { return }
                    urlSchemeTask.didReceive(response)
                    guard self.isTaskActive(key, token: token) else { return }
                    urlSchemeTask.didReceive(data)
                    guard self.claimTerminalDelivery(key, token: token).claimed else { return }
                    urlSchemeTask.didFinish()
                case .failure(let error):
                    let nsError = error as NSError
                    if !(nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.userCancelled.rawValue) {
                        os_log("Failed to load renderer resource %{private}@ (domain=%{public}@ code=%ld)", log: capturedLogger, type: .error, fileURL.lastPathComponent, nsError.domain, nsError.code)
                    }
                    if self.claimTerminalDelivery(key, token: token).claimed {
                        urlSchemeTask.didFailWithError(error)
                    }
                }
            }
        }
    }

    private static func executeBoundedReadOffMain(
        fileURL: URL,
        rootDirectory _: URL,
        testReader: ((URL, _ isActive: @escaping () -> Bool) throws -> Data)?,
        checkActive: @escaping () -> Bool
    ) -> Result<Data, Error> {
        Result<Data, Error> {
            if let testReader {
                return try testReader(fileURL, checkActive)
            }
            return try readBoundedResource(at: fileURL, isActive: checkActive)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let pool = admissionPoolForTesting
        taskLock.lock()
        let removed = activeTasks.removeValue(forKey: key)
        taskLock.unlock()
        removed?.timeoutWork?.cancel()
        pool.cancelPending(key: key, handler: self)
        if let ticket = removed?.ticket {
            pool.markTimedOut(ticket)
        }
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
