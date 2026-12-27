import AppKit
import Darwin
import WebKit

private func readBoundedUTF8RegularFile(atPath path: String, maxBytes: Int, stage: String) -> String {
    let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
    if fd < 0 {
        fputs("Probe failed during stage=\(stage): could not open '\(path)' (errno=\(errno))\n", stderr)
        exit(2)
    }
    defer { Darwin.close(fd) }
    var st = stat()
    if fstat(fd, &st) != 0 {
        fputs("Probe failed during stage=\(stage): could not stat '\(path)' (errno=\(errno))\n", stderr)
        exit(2)
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
        fputs("Probe failed during stage=\(stage): input '\(path)' is not a regular file\n", stderr)
        exit(2)
    }
    if st.st_size > Int64(maxBytes) {
        fputs("Probe failed during stage=\(stage): input '\(path)' exceeds size limit (\(maxBytes) bytes)\n", stderr)
        exit(2)
    }
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            fputs("Probe failed during stage=\(stage): read error on '\(path)' (errno=\(errno))\n", stderr)
            exit(2)
        }
        if n == 0 { break }
        if data.count + n > maxBytes {
            fputs("Probe failed during stage=\(stage): input '\(path)' exceeds size limit (\(maxBytes) bytes)\n", stderr)
            exit(2)
        }
        data.append(buf, count: n)
    }
    guard let text = String(data: data, encoding: .utf8) else {
        fputs("Probe failed during stage=\(stage): input '\(path)' is not valid UTF-8\n", stderr)
        exit(2)
    }
    return text
}

@main
struct SeparateCallProbeMain {
    static func main() {
        guard CommandLine.arguments.count >= 5 else {
            fputs("Probe failed during stage=parse-arguments: expected <url> <bundle-root> <script-path> <source-path> [timeout]\n", stderr)
            exit(2)
        }
        guard let startURL = URL(string: CommandLine.arguments[1]) else {
            fputs("Probe failed during stage=parse-arguments: invalid start URL\n", stderr)
            exit(2)
        }
        let timeout: Double
        if CommandLine.arguments.count > 5 {
            guard let parsed = Double(CommandLine.arguments[5]), parsed.isFinite, parsed > 0 else {
                fputs("Probe failed during stage=parse-arguments: Probe timeout must be a positive finite number\n", stderr)
                exit(2)
            }
            timeout = parsed
        } else {
            timeout = 45
        }
        // R42 F-22: Arm an off-main-queue monotonic watchdog IMMEDIATELY after validating arguments
        // so blocked reads or an unresponsive main queue can never defeat the deadline!
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        let maxNanosSeconds = Double(Int64.max / 1_000_000_000) - 1.0
        let clampedTimeout = min(timeout, maxNanosSeconds)
        let nanos = Int64(clampedTimeout * 1_000_000_000.0)
        watchdog.schedule(deadline: .now() + .nanoseconds(Int(min(nanos, Int64(Int.max)))))
        watchdog.setEventHandler {
            // R43 F-17: Decouple final timeout _exit(124) from blocking stderr writes so a full
            // undrained stderr pipe can never stall the watchdog exit.
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(50)) {
                Darwin._exit(124)
            }
            let flags = fcntl(STDERR_FILENO, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK)
            }
            let msg = "Probe timeout\n"
            _ = msg.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }
            Darwin._exit(124)
        }
        watchdog.resume()

        let bundleRoot = URL(fileURLWithPath: CommandLine.arguments[2])
        let scriptText = readBoundedUTF8RegularFile(atPath: CommandLine.arguments[3], maxBytes: 16 * 1024 * 1024, stage: "read-workload-script")
        let sourceText = readBoundedUTF8RegularFile(atPath: CommandLine.arguments[4], maxBytes: 64 * 1024 * 1024, stage: "read-source-fixture")
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let probe = Probe(startURL: startURL, bundleRoot: bundleRoot, script: scriptText, source: sourceText)
        probe.watchdogTimer = watchdog
        probe.start()
        withExtendedLifetime(probe) {
            app.run()
        }
    }
}

final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var view: WKWebView!
    var hostWindow: NSWindow?
    var watchdogTimer: DispatchSourceTimer?
    var invocation = 0
    var didStart = false
    var invocationResults: [[String: Any]] = []
    let startURL: URL
    let bundleRoot: URL
    let script: String
    let source: String
    init(startURL: URL, bundleRoot: URL, script: String, source: String) {
        self.startURL = startURL
        self.bundleRoot = bundleRoot
        self.script = script
        self.source = source
        super.init()
    }
    func start() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "trace")
        config.userContentController.addUserScript(WKUserScript(source: "window.addEventListener('error',e=>window.webkit.messageHandlers.trace.postMessage(String(e.message)));window.addEventListener('securitypolicyviolation',e=>window.webkit.messageHandlers.trace.postMessage('CSP '+e.blockedURI+' '+e.violatedDirective));window.addEventListener('unhandledrejection',e=>window.webkit.messageHandlers.trace.postMessage(String(e.reason)));console.warn=console.error=(...x)=>window.webkit.messageHandlers.trace.postMessage(x.map(String).join(' '));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.setURLSchemeHandler(RendererBundleSchemeHandler(rootDirectory: bundleRoot), forURLScheme: "flux-renderer")
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 900), configuration: config)
        view.navigationDelegate = self
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_WINDOW"] == "1" {
            // B12-43: Enforce shared TestWindowPolicy display & focus rules (identical to main.swift).
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            guard let policy = TestWindowPolicy(environment: ProcessInfo.processInfo.environment),
                  let frame = policy.frame(size: window.frame.size, screens: NSScreen.screens.map({ $0.visibleFrame })) else {
                fputs("Probe required test display is unavailable or too small\n", stderr); exit(2)
            }
            window.setFrame(frame, display: false)
            window.title = "FluxMarkdown mathematical memory probe"
            window.contentView = view
            if policy.allowsFocus {
                NSApplication.shared.setActivationPolicy(.regular)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                NSApplication.shared.activate(ignoringOtherApps: true)
            } else {
                window.orderBack(nil)
            }
            hostWindow = window
        }
        view.load(URLRequest(url: startURL))
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_BLOCK_MAIN_FOR_TEST"] == "1" {
            Thread.sleep(forTimeInterval: 30)
        }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // B25-48 & B29-23: Encode line terminators so arbitrary multiline JS diagnostics stay on ONE
        // physical `JS: ...` line and can NEVER spoof a bare column-0 `PROBE_WEB_CONTENT_PID` line!
        let escapedBody = String(describing: message.body)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        fputs("JS: \(escapedBody)\n",stderr)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !didStart else { return }
        didStart = true
        // B29-23: Emit native WebContent process identity matching main.swift BEFORE the first
        // workload invocation so monitor-memory.py can sample RSS for separate-call runs!
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_REPORT_PROCESS"] == "1" {
            guard webView.responds(to: NSSelectorFromString("_webProcessIdentifier")),
                  let pid = webView.value(forKey: "_webProcessIdentifier") as? NSNumber,
                  pid.int32Value > 0 else {
                fputs("Owned WebContent identity is unavailable\n", stderr); exit(2)
            }
            fputs("PROBE_WEB_CONTENT_PID \(pid.int32Value)\n", stderr)
            fflush(stderr)
        }
        nextInvocation()
    }
    func nextInvocation() {
        let webView = view!
        webView.callAsyncJavaScript(script, arguments: ["source":source, "invocation":invocation], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                guard let dict = value as? [String: Any] else {
                    fputs("Invocation \(self.invocation) did not return a JSON object: \(String(describing: value))\n", stderr)
                    exit(1)
                }
                let expectsPlain = (self.invocation == 0 || self.invocation >= 31)
                if expectsPlain {
                    let heading = dict["heading"] as? String ?? ""
                    let math = (dict["math"] as? NSNumber)?.intValue ?? -1
                    let stages = (dict["stages"] as? NSNumber)?.intValue ?? -1
                    guard heading == "Plain", math == 0, stages == 0 else {
                        fputs("Plain render assertion failed at invocation \(self.invocation): heading=\(heading) math=\(math) stages=\(stages)\n", stderr)
                        exit(1)
                    }
                } else {
                    let count = (dict["count"] as? NSNumber)?.intValue ?? -1
                    guard count == 1000 else {
                        fputs("Math render assertion failed at invocation \(self.invocation): count=\(count)\n", stderr)
                        exit(1)
                    }
                }
                self.invocationResults.append(dict)
                if self.invocation < 33 {
                    fputs("JS: MEMPHASE native-completed-\(self.invocation)\n", stderr)
                    self.invocation += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + (self.invocation == 32 ? 10 : 0.1)) { self.nextInvocation() }
                    return
                }
                let summary: [String: Any] = ["final": dict, "invocations": self.invocationResults]
                if JSONSerialization.isValidJSONObject(summary), let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) { print(String(data: data, encoding: .utf8)!) }
                else { print(String(describing: summary)) }
                if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_CLOSE_WAIT"] == "1" {
                    self.view.configuration.userContentController.removeScriptMessageHandler(forName: "trace")
                    self.view.navigationDelegate = nil
                    self.hostWindow?.contentView = nil
                    self.hostWindow?.orderOut(nil)
                    self.hostWindow = nil
                    self.view = nil
                    fputs("JS: MEMPHASE webview-released\n", stderr)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
                } else { exit(0) }
            case .failure(let error): fputs("\(error)\n",stderr); exit(1)
            }
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fputs("\(error)\n",stderr); exit(1) }
}
