import AppKit
import Darwin
import Foundation

// R46 F-34: Arm an independent background-queue monotonic watchdog BEFORE the very first AppKit
// call so a stalled `recentDocumentURLs` migration or blocked main queue never holds the probe
// or its disposable preference domains until external CI cancellation.
private final class RecentDocumentProbeWatchdog {
    private let timer: DispatchSourceTimer

    init(timeoutSeconds: Double) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        t.schedule(deadline: .now() + timeoutSeconds)
        t.setEventHandler {
            let msg = "FAIL recent-document probe timed out (watchdog \(timeoutSeconds)s)\n"
            let flags = fcntl(STDERR_FILENO, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK) }
            _ = msg.withCString { ptr in Darwin.write(STDERR_FILENO, ptr, strlen(ptr)) }
            Darwin._exit(124)
        }
        t.resume()
        self.timer = t
    }

    func cancel() {
        timer.cancel()
    }
}

private func resolvedProbeTimeoutSeconds() -> Double {
    guard let raw = ProcessInfo.processInfo.environment["FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS"]?
        .trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else {
        return 15.0
    }
    guard let val = Double(raw), val.isFinite, val > 0, val <= 120.0 else {
        fputs("FAIL invalid FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS: \(raw)\n", stderr)
        Darwin._exit(2)
    }
    return val
}

private let probeWatchdog = RecentDocumentProbeWatchdog(timeoutSeconds: resolvedProbeTimeoutSeconds())

private func argValue(after flag: String) -> String? {
    let args = CommandLine.arguments
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

if CommandLine.arguments.contains("--test-block-main") {
    // Deterministic test hook proving the background watchdog terminates a blocked main thread.
    Thread.sleep(forTimeInterval: 30.0)
    Darwin._exit(0)
}

private protocol RecentDocumentControllerBackend {
    var recentDocumentURLs: [URL] { get }
    func noteNewRecentDocumentURL(_ url: URL)
    func clearRecentDocuments(_ sender: Any?)
}

/// R47 F-03: Isolated file-backed mock system recent-document controller used by default in CI.
/// Keys entries by `(bundleIdentifier, CFBundleVersion)` so bumping the bundle signing/version
/// reproduces LaunchServices' per-signing-identity history loss without ever invoking
/// `NSDocumentController.shared` or mutating `sharedfilelistd`.
private final class MockSystemRecentDocumentController: RecentDocumentControllerBackend {
    private let storeURL: URL
    private let identityKey: String

    init(storePath: String, bundleID: String, bundleVersion: String) {
        self.storeURL = URL(fileURLWithPath: storePath)
        self.identityKey = "\(bundleID)#\(bundleVersion)"
    }

    private func loadAll() -> [String: [String]] {
        guard let data = try? Data(contentsOf: storeURL),
              let dict = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func saveAll(_ dict: [String: [String]]) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    var recentDocumentURLs: [URL] {
        (loadAll()[identityKey] ?? []).map { URL(fileURLWithPath: $0) }
    }

    func noteNewRecentDocumentURL(_ url: URL) {
        var all = loadAll()
        let path = url.standardizedFileURL.path
        var list = (all[identityKey] ?? []).filter { $0 != path }
        list.insert(path, at: 0)
        all[identityKey] = list
        saveAll(all)
    }

    func clearRecentDocuments(_ sender: Any?) {
        var all = loadAll()
        all[identityKey] = []
        saveAll(all)
    }
}

private final class LiveSystemRecentDocumentController: RecentDocumentControllerBackend {
    private let controller = NSDocumentController.shared
    var recentDocumentURLs: [URL] { controller.recentDocumentURLs }
    func noteNewRecentDocumentURL(_ url: URL) { controller.noteNewRecentDocumentURL(url) }
    func clearRecentDocuments(_ sender: Any?) { controller.clearRecentDocuments(sender) }
}

let systemOnly = CommandLine.arguments.contains("--system-only")
let liveSystemRequested = CommandLine.arguments.contains("--live-system")
let mockStorePath = argValue(after: "--mock-system-store")
let addPath = argValue(after: "--add")
let shouldClear = CommandLine.arguments.contains("--clear")

private let controller: RecentDocumentControllerBackend
let waitSeconds: Double
if let mockStorePath {
    let bid = Bundle.main.bundleIdentifier ?? "com.xykong.history-test.mock"
    let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
    controller = MockSystemRecentDocumentController(storePath: mockStorePath, bundleID: bid, bundleVersion: ver)
    waitSeconds = 0.0
} else if liveSystemRequested {
    // Refuse to touch live NSDocumentController.shared unless explicitly inside a per-run
    // disposable `com.xykong.history-test.*` bundle.
    guard let probeBundleID = Bundle.main.bundleIdentifier,
          probeBundleID.hasPrefix("com.xykong.history-test.") else {
        fputs("FAIL refusing to run live NSDocumentController probe outside disposable com.xykong.history-test.* bundle\n", stderr)
        Darwin._exit(2)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    controller = LiveSystemRecentDocumentController()
    waitSeconds = 1.0
} else {
    fputs("FAIL RecentDocumentIntegration requires --mock-system-store <path> (isolated CI default) or --live-system inside a disposable com.xykong.history-test.* bundle\n", stderr)
    Darwin._exit(2)
}

let history = RecentDocumentHistory()
if !systemOnly { history.migrate(controller.recentDocumentURLs) }
if let addPath {
    let url = URL(fileURLWithPath: addPath)
    controller.noteNewRecentDocumentURL(url)
    if !systemOnly { history.record(url) }
}
if shouldClear {
    controller.clearRecentDocuments(nil)
    if !systemOnly { history.clear() }
}

if waitSeconds > 0 {
    let app = NSApplication.shared
    DispatchQueue.main.asyncAfter(deadline: .now() + waitSeconds) {
        let count = (systemOnly ? controller.recentDocumentURLs : history.urls).count
        probeWatchdog.cancel()
        print("recent-count=\(count)")
        fflush(stdout)
        exit(0)
    }
    app.run()
} else {
    let count = (systemOnly ? controller.recentDocumentURLs : history.urls).count
    probeWatchdog.cancel()
    print("recent-count=\(count)")
    fflush(stdout)
    exit(0)
}
