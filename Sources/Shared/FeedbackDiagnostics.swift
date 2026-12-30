import Foundation
import CoreFoundation
import Darwin

/// The only settings allowed into diagnostic history. Values are validated both
/// when recording and when exporting (including records loaded from disk).
enum DiagnosticSettings {
    static let defaults: [String: Any] = [
        "preferredAppearanceMode": "system", "uiLanguage": "system",
        "baseFontSize": 14.0, "finderPaneFontSize": 13.0,
        "codeHighlightTheme": "default", "enableMermaid": true,
        "enableKatex": true, "enableEmoji": true, "enableTypst": true,
        "contentsSide": "right", "collapseBlockquotesByDefault": false, "showLineNumbers": false, "showCopyButtons": true,
        "defaultCopyFormat": "rich-text"
    ]
    static let sliders: Set<String> = ["baseFontSize", "finderPaneFontSize"]

    static func usesDefault(_ raw: Any?, key: String) -> Bool {
        guard let raw else { return true }
        guard sliders.contains(key), let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue == 0
    }

    static func effectiveValue(_ raw: Any?, key: String) -> Any? {
        usesDefault(raw, key: key) ? defaults[key] : raw
    }

    static func value(_ raw: Any?, key: String) -> String {
        guard let raw else { return "missing" }
        switch key {
        case "preferredAppearanceMode":
            return enumValue(raw, allowed: ["system", "light", "dark"])
        case "uiLanguage":
            return enumValue(raw, allowed: ["system", "en", "de", "fr", "es", "zh", "zh-Hans", "ar"])
        case "contentsSide":
            return enumValue(raw, allowed: ["left", "right"])
        case "defaultCopyFormat":
            return enumValue(raw, allowed: ["rich-text", "markdown", "plain-text"])
        case "codeHighlightTheme":
            return enumValue(raw, allowed: ["default", "github", "monokai", "atom-one-dark"])
        case "baseFontSize":
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, ErrorIncident.baseFontSizeRange.contains(number.doubleValue) else { return "invalid" }
            return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), number.doubleValue)
        case "finderPaneFontSize":
            guard let number = raw as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, ErrorIncident.finderPaneFontSizeRange.contains(number.doubleValue) else { return "invalid" }
            return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), number.doubleValue)
        default:
            guard defaults[key] != nil, let number = raw as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return "invalid" }
            return number.boolValue ? "true" : "false"
        }
    }

    static func storedValue(_ string: String, key: String) -> String {
        if string == "missing" || string == "invalid" { return string }
        if sliders.contains(key) { return value(Double(string), key: key) }
        if defaults[key] is Bool {
            guard string == "true" || string == "false" else { return "invalid" }
            return string
        }
        return value(string, key: key)
    }

    static func sanitize(_ values: [String: Any]) -> [String: String] {
        values.reduce(into: [:]) { result, entry in
            if defaults[entry.key] != nil { result[entry.key] = value(entry.value, key: entry.key) }
        }
    }

    private static func enumValue(_ value: Any, allowed: Set<String>) -> String {
        guard let string = value as? String, allowed.contains(string) else { return "invalid" }
        return string
    }
}

enum SettingChangeSource: String, Codable {
    case settings, toolbar, migration
    case externalObserved = "external-observed"
}

struct SettingChange: Codable {
    var id = UUID()
    var session: UUID
    var date: Date
    var appVersion: String
    var key: String
    var oldValue: String
    var newValue: String
    var oldWasDefault: Bool
    var source: SettingChangeSource
}

struct DiagnosticStartup: Codable {
    var session: UUID
    var date: Date
    var environment: [String: String]
    var settings: [String: String]
}

struct SettingsHistorySnapshot: Codable {
    var schemaVersion = 1
    var events: [SettingChange] = []
    var startups: [DiagnosticStartup] = []
    var knownSettings: [String: String] = [:]
    var warning: String?
}

/// Cross-process + in-process advisory file lock for diagnostic JSON stores (`SettingsHistoryStore`, `ErrorIncidentStore`) (Q11-08).
enum DiagnosticHistoryFileLock {
    private static let tableLock = NSLock()
    private static var locksByPath: [String: NSLock] = [:]

    private static func processLock(for path: String) -> NSLock {
        tableLock.lock()
        defer { tableLock.unlock() }
        if let existing = locksByPath[path] { return existing }
        let lock = NSLock()
        locksByPath[path] = lock
        return lock
    }

    static func withLock<T>(for fileURL: URL, _ body: () throws -> T) throws -> T {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let localLock = processLock(for: lockURL.standardizedFileURL.path)
        localLock.lock()
        defer { localLock.unlock() }

        let fd: Int32 = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}

enum DiagnosticEnvironment {
    static let keys: Set<String> = ["appVersion", "appBuild", "macOS", "macOSBuild", "architecture",
                                    "globalLanguages", "applicationLanguages", "preferredLanguages",
                                    "bundleLocalizations", "bundlePreferred", "activeLanguage", "languagePreference",
                                    "applicationLanguagesBeforeBootstrap", "preferencesState"]
    static func token(_ string: String) -> String {
        guard !string.isEmpty, string.utf8.count <= 128,
              string.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.").contains($0) }) else { return "invalid" }
        return string
    }
    static func version(_ value: String) -> String {
        sanitize(["appVersion": value])["appVersion"] ?? "invalid"
    }

    static func sanitize(_ values: [String: String]) -> [String: String] {
        values.reduce(into: [:]) { result, pair in
            guard keys.contains(pair.key) else { return }
            let tokens = pair.value.split(separator: ",", omittingEmptySubsequences: false)
            guard tokens.count <= 20 else { result[pair.key] = "invalid"; return }
            result[pair.key] = tokens.map { item in
                let text = String(item)
                let safe = token(text)
                guard safe != "invalid" else { return "invalid" }
                if ["none", "unknown", "invalid", "unavailable"].contains(text) { return text }
                let pattern: String
                switch pair.key {
                case "appVersion": pattern = #"^\d+(\.\d+){1,3}(-dev-[0-9-]+)?$"#
                case "appBuild": pattern = #"^\d+$"#
                case "macOS": pattern = #"^\d+\.\d+\.\d+$"#
                case "macOSBuild": pattern = #"^\d+[A-Z]\d+[a-z]?$"#
                case "architecture": return ["arm64", "x86_64"].contains(text) ? text : "invalid"
                case "languagePreference": return DiagnosticSettings.value(text, key: "uiLanguage")
                default:
                    if text == "Base" || text == "bundle-default" { return text }
                    pattern = #"^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$"#
                }
                return text.range(of: pattern, options: .regularExpression) != nil ? text : "invalid"
            }.joined(separator: ",")
        }
    }

    /// Injectable persistent-domain reader for deterministic testing without touching live cfprefsd.
    static var persistentDomainReaderForTesting: ((String) -> [String: Any]?)?
    /// Injectable bounded timeout for async persistent-domain refreshes.
    static var asyncRefreshTimeoutForTesting: TimeInterval?
    private static let defaultAsyncRefreshTimeout: TimeInterval = 1.5
    private static let domainCacheLock = NSLock()
    private static var cachedDomains: (applicationLanguages: String, globalLanguages: String)?
    private static let domainRefreshAdmission = BoundedProbeAdmission(maxActive: 2, maxStalledTotal: 8)
    private static let domainRefreshQueue = DispatchQueue(
        label: "com.xykong.Markdown.DiagnosticEnvironmentRefresh",
        qos: .utility,
        attributes: .concurrent
    )

    static func resetCachedDomainsForTesting() {
        domainCacheLock.lock()
        cachedDomains = nil
        domainCacheLock.unlock()
    }

    private static func readPersistentDomain(named name: String, defaults: UserDefaults) -> [String: Any]? {
        if let reader = persistentDomainReaderForTesting {
            return reader(name)
        }
        return defaults.persistentDomain(forName: name)
    }

    private static func formatLanguageList(_ strings: [String]?) -> String {
        strings?.prefix(20).joined(separator: ",") ?? "none"
    }

    private static func kernelOSBuild() -> String {
        var buildSize = 0
        sysctlbyname("kern.osversion", nil, &buildSize, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, buildSize))
        let readBuild = sysctlbyname("kern.osversion", &bytes, &buildSize, nil, 0) == 0
        return readBuild ? String(cString: bytes) : "unknown"
    }

    static func applicationLanguages(defaults: UserDefaults = .standard, bundle: Bundle = .main) -> String {
        let domain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) }
        return formatLanguageList(domain?["AppleLanguages"] as? [String])
    }

    /// Injectable fallback language provider used only when a caller does not explicitly pass
    /// `languagePreference`. Uses a non-migrating read-only snapshot by default so CLI/diagnostic
    /// paths never create Application Support directories or mutate preferences (B5-35, B7-33).
    static var defaultLanguageProvider: () -> String = { AppearancePreference.readOnlyUILanguage() }

    /// Pure in-memory environment snapshot with ZERO disk preference reads so CLI timeout
    /// reporting can never stall on a blocked shared-preferences file (H8-09).
    static func fastInMemorySnapshot(languagePreference: String = "unknown", bundle: Bundle = .main) -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": "unknown",
            "architecture": architecture,
            "languagePreference": languagePreference,
            "activeLanguage": LocalizationManager.activeLanguage ?? "unknown",
        ])
    }

    /// Non-blocking main-actor-safe snapshot using only process-local/kernel fields plus any
    /// previously cached persistent-domain values, performing ZERO synchronous `UserDefaults`
    /// persistent-domain reads (R51 Host F-01).
    static func cachedOrFastSnapshot(
        languagePreference: String? = nil,
        bundle: Bundle = .main,
        unavailableFallback: Bool = false
    ) -> [String: String] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        domainCacheLock.lock()
        let cached = cachedDomains
        domainCacheLock.unlock()
        let fallbackValue = unavailableFallback ? "unavailable" : "unknown"
        let resolvedLang = languagePreference ?? "unknown"
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": kernelOSBuild(),
            "architecture": architecture,
            "globalLanguages": cached?.globalLanguages ?? fallbackValue,
            "applicationLanguages": cached?.applicationLanguages ?? fallbackValue,
            "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
            "bundleLocalizations": formatLanguageList(bundle.localizations),
            "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
            "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
            "languagePreference": resolvedLang
        ])
    }

    /// Refreshes persistent-domain environment fields off the main thread under a bounded deadline,
    /// caching the result and delivering explicit `"unavailable"` domain markers if `cfprefsd` or
    /// preference storage stalls past `timeout` (R51 Host F-01).
    static func refreshAsync(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        languagePreference: String? = nil,
        timeout: TimeInterval? = nil,
        completion: @escaping ([String: String]) -> Void
    ) {
        let resolvedLang = languagePreference ?? "unknown"
        let effectiveTimeout = max(0.02, timeout ?? asyncRefreshTimeoutForTesting ?? defaultAsyncRefreshTimeout)
        guard let ticket = domainRefreshAdmission.tryAcquire() else {
            let fallback = cachedOrFastSnapshot(
                languagePreference: resolvedLang,
                bundle: bundle,
                unavailableFallback: true
            )
            DispatchQueue.main.async { completion(fallback) }
            return
        }
        let settleLock = NSLock()
        var settled = false
        var timeoutItem: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = timeoutItem
            timeoutItem = nil
            item?.cancel()
            return true
        }
        let work = DispatchWorkItem {
            guard claim() else { return }
            ticket.markTimedOut()
            let fallback = cachedOrFastSnapshot(
                languagePreference: resolvedLang,
                bundle: bundle,
                unavailableFallback: true
            )
            DispatchQueue.main.async { completion(fallback) }
        }
        settleLock.lock()
        timeoutItem = work
        settleLock.unlock()
        domainRefreshQueue.asyncAfter(deadline: .now() + effectiveTimeout, execute: work)

        domainRefreshQueue.async {
            defer { ticket.finishPhysicalWork() }
            let appDomain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) } ?? [:]
            let globalDomain = readPersistentDomain(named: UserDefaults.globalDomain, defaults: defaults) ?? [:]
            let appLanguages = formatLanguageList(appDomain["AppleLanguages"] as? [String])
            let globalLanguages = formatLanguageList(globalDomain["AppleLanguages"] as? [String])
            domainCacheLock.lock()
            cachedDomains = (applicationLanguages: appLanguages, globalLanguages: globalLanguages)
            domainCacheLock.unlock()
            guard claim() else { return }
            let os = ProcessInfo.processInfo.operatingSystemVersion
            #if arch(arm64)
            let architecture = "arm64"
            #else
            let architecture = "x86_64"
            #endif
            let env = sanitize([
                "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
                "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                "macOSBuild": kernelOSBuild(),
                "architecture": architecture,
                "globalLanguages": globalLanguages,
                "applicationLanguages": appLanguages,
                "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
                "bundleLocalizations": formatLanguageList(bundle.localizations),
                "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
                "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
                "languagePreference": resolvedLang
            ])
            DispatchQueue.main.async { completion(env) }
        }
    }

    static func current(defaults: UserDefaults = .standard, bundle: Bundle = .main, languagePreference: String? = nil) -> [String: String] {
        let appDomain = bundle.bundleIdentifier.flatMap { readPersistentDomain(named: $0, defaults: defaults) } ?? [:]
        let globalDomain = readPersistentDomain(named: UserDefaults.globalDomain, defaults: defaults) ?? [:]
        let appLanguages = formatLanguageList(appDomain["AppleLanguages"] as? [String])
        let globalLanguages = formatLanguageList(globalDomain["AppleLanguages"] as? [String])
        domainCacheLock.lock()
        cachedDomains = (applicationLanguages: appLanguages, globalLanguages: globalLanguages)
        domainCacheLock.unlock()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let resolvedLang = languagePreference ?? defaultLanguageProvider()
        return sanitize([
            "appVersion": DisplayVersion.text(in: bundle) ?? "unknown",
            "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "macOSBuild": kernelOSBuild(),
            "architecture": architecture,
            "globalLanguages": globalLanguages,
            "applicationLanguages": appLanguages,
            "preferredLanguages": formatLanguageList(Locale.preferredLanguages),
            "bundleLocalizations": formatLanguageList(bundle.localizations), "bundlePreferred": formatLanguageList(bundle.preferredLocalizations),
            "activeLanguage": LocalizationManager.activeLanguage ?? "bundle-default",
            "languagePreference": resolvedLang
        ])
    }
}

enum FeedbackReport {
    static func markdown(settings: [String: Any], environment: [String: String], history: SettingsHistorySnapshot,
                         date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        func section(_ title: String, _ values: [String: String]) -> [String] {
            ["", "## \(title)"] + values.keys.sorted().map { "- \($0): \(values[$0]!)" }
        }
        var lines = ["# FluxMarkdown diagnostics", "Schema: 1", "Generated: \(formatter.string(from: date))"]
        lines += section("Environment", DiagnosticEnvironment.sanitize(environment))
        lines += section("Current settings", DiagnosticSettings.sanitize(settings))
        if history.warning != nil { lines += ["", "History unavailable or incomplete."] }
        lines += ["", "## Settings changes (newest first)", "Source external-observed means the writer and actual write time are unknown."]
        for event in history.events.suffix(200).reversed() where DiagnosticSettings.defaults[event.key] != nil {
            let old = DiagnosticSettings.storedValue(event.oldValue, key: event.key)
            let new = DiagnosticSettings.storedValue(event.newValue, key: event.key)
            lines.append("- \(formatter.string(from: event.date)) | \(event.key): \(old) → \(new) | \(event.source.rawValue) | old-default=\(event.oldWasDefault) | app=\(DiagnosticEnvironment.version(event.appVersion)) | session=\(event.session.uuidString)")
        }
        if history.events.isEmpty { lines.append("No recorded setting changes. History starts with this version; earlier actions cannot be recovered.") }
        lines += ["", "## Recent startups (newest first)"]
        for startup in history.startups.suffix(20).reversed() {
            let env = DiagnosticEnvironment.sanitize(startup.environment)
            let safeSettings = startup.settings.filter { DiagnosticSettings.defaults[$0.key] != nil }
            let detail = env.keys.sorted().map { "\($0)=\(env[$0]!)" }.joined(separator: "; ")
            let preferences = safeSettings.keys.sorted().map { "\($0)=\(DiagnosticSettings.storedValue(safeSettings[$0]!, key: $0))" }.joined(separator: "; ")
            lines.append("- \(formatter.string(from: startup.date)) | \(detail) | \(preferences)")
        }
        return lines.joined(separator: "\n")
    }
}

struct FeedbackIssueLink {
    let url: URL
    let omitted: Bool
    static let feature = URL(string: "https://github.com/xykong/flux-markdown/issues/new?template=feature_request.yml")!

    private static func splitIncidentHeader(_ description: String) -> (header: String?, rest: String) {
        let lines = description.components(separatedBy: "\n")
        guard let first = lines.first,
              first.hasPrefix("Incident: "),
              UUID(uuidString: String(first.dropFirst("Incident: ".count)).trimmingCharacters(in: .whitespaces)) != nil else {
            return (nil, description)
        }
        return (first, lines.dropFirst().joined(separator: "\n"))
    }

    static func bug(version: String, report: String?, description: String = "") -> FeedbackIssueLink {
        let budget = 6000
        func url(description desc: String, diagnostics: String?) -> URL {
            var components = URLComponents(string: "https://github.com/xykong/flux-markdown/issues/new")!
            var queryItems = [URLQueryItem(name: "template", value: "bug_report.yml"),
                              URLQueryItem(name: "app-version", value: DiagnosticEnvironment.version(version))]
            if !desc.isEmpty { queryItems.append(URLQueryItem(name: "description", value: desc)) }
            if let diagnostics { queryItems.append(URLQueryItem(name: "diagnostics", value: diagnostics)) }
            ErrorIncident.applyFormQueryItems(queryItems, to: &components)
            return components.url!
        }

        if url(description: description, diagnostics: nil).absoluteString.utf8.count > budget {
            // Preserve the immutable Incident header line and shorten only the user description within budget.
            let (header, rest) = splitIncidentHeader(description)
            let prefix = (header.map { $0 + "\n" } ?? "")
                + "[Description truncated; full report available via Copy or Save.]\n"
            let chars = Array(rest)
            var lower = 0
            var upper = chars.count
            var best: URL?
            while lower <= upper {
                let count = (lower + upper) / 2
                let candidateDesc = prefix + String(chars.prefix(count))
                let candidate = url(description: candidateDesc, diagnostics: nil)
                if candidate.absoluteString.utf8.count <= budget {
                    best = candidate
                    lower = count + 1
                } else {
                    upper = count - 1
                }
            }
            if let best { return FeedbackIssueLink(url: best, omitted: true) }
            if let header {
                let headerOnly = url(description: header, diagnostics: nil)
                if headerOnly.absoluteString.utf8.count <= budget {
                    return FeedbackIssueLink(url: headerOnly, omitted: true)
                }
            }
            return FeedbackIssueLink(url: url(description: "", diagnostics: nil), omitted: true)
        }

        guard let report else { return FeedbackIssueLink(url: url(description: description, diagnostics: nil), omitted: false) }
        if url(description: description, diagnostics: report).absoluteString.utf8.count <= budget {
            return FeedbackIssueLink(url: url(description: description, diagnostics: report), omitted: false)
        }
        let lines = report.components(separatedBy: "\n")
        var lower = 0
        var upper = lines.count
        var best: URL?
        while lower <= upper {
            let count = (lower + upper) / 2
            let short = lines.prefix(count).joined(separator: "\n") + "\n[Diagnostic lines omitted: \(lines.count - count). Full report available via Copy or Save.]"
            let candidate = url(description: description, diagnostics: short)
            if candidate.absoluteString.utf8.count <= budget {
                best = candidate
                lower = count + 1
            } else {
                upper = count - 1
            }
        }
        if let best { return FeedbackIssueLink(url: best, omitted: true) }
        return FeedbackIssueLink(url: url(description: description, diagnostics: nil), omitted: true)
    }
}
