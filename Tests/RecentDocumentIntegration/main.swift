import AppKit
import Darwin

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

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let systemOnly = CommandLine.arguments.contains("--system-only")
let history = RecentDocumentHistory()
let controller = NSDocumentController.shared
if !systemOnly { history.migrate(controller.recentDocumentURLs) }
if CommandLine.arguments.contains("--add") {
    let url = URL(fileURLWithPath: CommandLine.arguments.last!)
    controller.noteNewRecentDocumentURL(url)
    if !systemOnly { history.record(url) }
}
if CommandLine.arguments.contains("--clear") { controller.clearRecentDocuments(nil); if !systemOnly { history.clear() } }
if CommandLine.arguments.contains("--test-block-main") {
    // Deterministic test hook proving the background watchdog terminates a blocked main thread.
    Thread.sleep(forTimeInterval: 30.0)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
    let count = (systemOnly ? controller.recentDocumentURLs : history.urls).count
    probeWatchdog.cancel()
    print("recent-count=\(count)")
    fflush(stdout)
    exit(0)
}
app.run()
