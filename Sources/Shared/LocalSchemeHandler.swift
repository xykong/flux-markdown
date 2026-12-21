import WebKit
import os.log

class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "LocalSchemeHandler")
    private let allowedFilesLock = NSLock()
    private var allowedFilePaths = Set<String>()
    private var activeLimits: MarkdownImageDataCollector.Limits = .default
    private let resourceQueue = DispatchQueue(label: "com.xykong.Markdown.images", qos: .userInitiated)
    private var activeTasks: [ObjectIdentifier: UUID] = [:]
    private var loadedBytes: [String: Int] = [:]
    private var resourceGeneration = 0
    var onReadFailure: (() -> Void)?
    var baseDirectory: URL?
    var limits: MarkdownImageDataCollector.Limits {
        get {
            allowedFilesLock.lock()
            defer { allowedFilesLock.unlock() }
            return activeLimits
        }
        set {
            allowedFilesLock.lock()
            activeLimits = newValue
            allowedFilesLock.unlock()
        }
    }
    var allowedFileURLs: Set<URL> {
        get {
            allowedFilesLock.lock()
            defer { allowedFilesLock.unlock() }
            return Set(allowedFilePaths.map { URL(fileURLWithPath: $0) })
        }
        set {
            allowedFilesLock.lock()
            resourceGeneration += 1
            loadedBytes.removeAll()
            allowedFilePaths = Set(newValue.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
            allowedFilesLock.unlock()
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        
        guard baseDirectory != nil else {
            os_log("🔴 Base directory not set", log: logger, type: .error)
            urlSchemeTask.didFailWithError(NSError(domain: "LocalSchemeHandler", code: -1, userInfo: [NSLocalizedDescriptionKey: "Base directory not set"]))
            return
        }

        let filePath = resolveFilePath(from: url)

        os_log("🔵 Start loading resource: %{private}@", log: logger, type: .debug, filePath)

        guard let fileUrl = resolveContainedFileURL(from: url) else {
            os_log("Local image unavailable or not in the document allowlist", log: logger, type: .error)
            onReadFailure?()
            urlSchemeTask.didFailWithError(NSError(domain: "LocalSchemeHandler", code: -3, userInfo: [NSLocalizedDescriptionKey: "Resource unavailable or not allowed"]))
            return
        }
        
        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        allowedFilesLock.lock()
        let generation = resourceGeneration
        let readLimits = activeLimits
        allowedFilesLock.unlock()
        activeTasks[key] = token
        resourceQueue.async {
            let result = Result { try BoundedFileReader.read(fileUrl, maxBytes: Int(readLimits.maxImageBytes)) }
            DispatchQueue.main.async {
                guard self.activeTasks[key] == token else { return }
                self.activeTasks.removeValue(forKey: key)
                self.allowedFilesLock.lock()
                let currentGeneration = self.resourceGeneration
                var budget = self.loadedBytes
                let currentLimits = self.activeLimits
                self.allowedFilesLock.unlock()
                guard currentGeneration == generation else {
                    urlSchemeTask.didFailWithError(CocoaError(.userCancelled))
                    return
                }
                do {
                    let data = try result.get()
                    budget[fileUrl.resolvingSymlinksInPath().standardizedFileURL.path] = data.count
                    guard budget.count <= currentLimits.maxImageCount,
                          budget.values.reduce(0, +) <= Int(currentLimits.maxTotalBytes) else {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    self.allowedFilesLock.lock()
                    if self.resourceGeneration == generation {
                        self.loadedBytes = budget
                    }
                    self.allowedFilesLock.unlock()
                    urlSchemeTask.didReceive(self.buildResponse(for: url, data: data))
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                } catch {
                    LocalResourceDiagnostics.log(error, operation: "scheme-read")
                    self.onReadFailure?()
                    urlSchemeTask.didFailWithError(error)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        activeTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }

    func resolveFilePath(from url: URL) -> String {
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            if let host = components.host, !host.isEmpty {
                return "/" + host + components.path
            }
            return components.path
        }

        if let host = url.host, !host.isEmpty {
            return "/" + host + url.path
        }
        return url.path
    }

    func resolveContainedFileURL(from url: URL) -> URL? {
        guard baseDirectory != nil else { return nil }

        let fileURL = URL(fileURLWithPath: resolveFilePath(from: url))
        guard MarkdownImageDataCollector.mimeType(for: fileURL) != nil else { return nil }
        if isExplicitlyAllowed(fileURL) {
            return fileURL
        }
        return nil
    }

    func buildResponse(for url: URL, data: Data) -> URLResponse {
        let mime = mimeType(for: url)
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache, no-store, must-revalidate"
        ]

        if let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            return httpResponse
        }

        return URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
    }
    
    private func mimeType(for url: URL) -> String {
        let fileURL = URL(fileURLWithPath: resolveFilePath(from: url))
        return MarkdownImageDataCollector.mimeType(for: fileURL) ?? "application/octet-stream"
    }

    private func isExplicitlyAllowed(_ url: URL) -> Bool {
        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        allowedFilesLock.lock()
        defer { allowedFilesLock.unlock() }
        return allowedFilePaths.contains(resolvedPath)
    }
}
