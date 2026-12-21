import Foundation

enum QuickLookDiagnosticContext: String { case compact, quicklook, unknown }

enum QuickLookDiagnosticStage: String, CaseIterable {
    case prepared, fileRead, fileReadFailed, handshake, handshakeTimeout
    case renderStarted, rendered, rendererFailed, renderUnverified, sourceMode
}

enum QuickLookProbeEvidence {
    static func diagnosticMarker(token: String, version: String, build: String,
                                 stage: QuickLookDiagnosticStage, attempt: UUID, context: QuickLookDiagnosticContext, error: Error? = nil) -> String? {
        guard UUID(uuidString: token)?.uuidString == token,
              version.range(of: "^[0-9]{1,8}\\.[0-9]{1,8}\\.[0-9]{1,12}$", options: .regularExpression) != nil,
              build.range(of: "^[0-9]{1,12}$", options: .regularExpression) != nil else { return nil }
        let safeDomains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain, "WKErrorDomain"]
        let native = error.map { $0 as NSError }
        let domain = native.map { safeDomains.contains($0.domain) ? $0.domain : "other" } ?? "none"
        let code = native.flatMap { Int32(exactly: $0.code) } ?? 0
        return "FluxQuickLookStage schema=2 token=\(token) version=\(version) build=\(build) attempt=\(attempt.uuidString) context=\(context.rawValue) stage=\(stage.rawValue) error=\(domain) code=\(code)"
    }

    static let heading = "FluxMarkdown Quick Look Test"
    static let boldText = "Rendered Markdown"
    static let fixture = "# \(heading)\n\n**\(boldText)** confirms the extension was selected.\n\nThis temporary document contains no personal data.\n"
    static let prefix = "flux-quicklook-probe-"
    static func token(for url: URL) -> String? {
        guard url.pathExtension == "md" else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return nil }
        return id.uuidString
    }
    static func marker(token: String, version: String, build: String, stage: String) -> String {
        "FluxQuickLookProbe token=\(token) version=\(version) build=\(build) stage=\(stage)"
    }
    private static func parseLogTimestamp(_ raw: String) -> Date? {
        let formatterWithFrac = DateFormatter()
        formatterWithFrac.locale = Locale(identifier: "en_US_POSIX")
        formatterWithFrac.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        if let date = formatterWithFrac.date(from: raw) { return date }
        let formatterBasic = DateFormatter()
        formatterBasic.locale = Locale(identifier: "en_US_POSIX")
        formatterBasic.dateFormat = "yyyy-MM-dd HH:mm:ssZ"
        if let date = formatterBasic.date(from: raw) { return date }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        return ISO8601DateFormatter().date(from: raw)
    }

    static func rendered(in json: String, token: String, version: String, build: String, executableURL: URL, notBefore: Date? = nil) -> Bool {
        guard executableURL.isFileURL, executableURL.path.hasPrefix("/"),
              !version.isEmpty, version != "unknown", !build.isEmpty, build != "unknown",
              let data = json.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
        let expected = marker(token: token, version: version, build: build, stage: "rendered")
        let expectedPath = executableURL.resolvingSymlinksInPath().standardizedFileURL.path
        return entries.contains { entry in
            guard let path = entry["processImagePath"] as? String, path.hasPrefix("/") else { return false }
            guard entry["eventMessage"] as? String == expected,
                  entry["subsystem"] as? String == "com.markdownquicklook.app",
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == expectedPath else {
                return false
            }
            if let notBefore {
                guard let tsRaw = entry["timestamp"] as? String,
                      let ts = parseLogTimestamp(tsRaw) else { return false }
                // Allow tiny clock jitter while strictly rejecting entries from earlier runs.
                guard ts.timeIntervalSince(notBefore) >= -1.0 else { return false }
            }
            return true
        }
    }
}
