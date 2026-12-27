import AppKit
import Darwin
import WebKit
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
final class ProbeSchemeHandler: NSObject, WKURLSchemeHandler {
    let base: RendererBundleSchemeHandler
    init(root: URL) { base = RendererBundleSchemeHandler(rootDirectory: root) }
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_TRACE_RESOURCES"] == "1",
           let name = task.request.url?.lastPathComponent {
            fputs("RESOURCE_REQUEST \(name)\n", stderr)
        }
        if task.request.url?.lastPathComponent == "issue64-forbidden-math-glyph.svg" {
            fputs("FORBIDDEN_MATH_RESOURCE_REQUEST\n", stderr)
        }
        base.webView(webView, start: task)
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { base.webView(webView, stop: task) }
}
final class Probe: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var view: WKWebView!
    var hostWindow: NSWindow?
    var watchdogTimer: DispatchSourceTimer?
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
    func armIndependentWatchdog() {
        // B33-27: Install an independent non-main-queue GCD watchdog BEFORE constructing WKWebView
        // so startup stalls or a blocked main queue cannot defeat the probe timeout!
        let timeout: Double
        if CommandLine.arguments.count > 5 {
            guard let parsed = Double(CommandLine.arguments[5]), parsed.isFinite, parsed > 0 else {
                fputs("Probe timeout must be a positive finite number\n", stderr)
                exit(2)
            }
            timeout = parsed
        } else {
            timeout = 45
        }
        let timer = DispatchSource.makeTimerSource(flags: [], queue: DispatchQueue.global(qos: .userInitiated))
        let maxNanosSeconds = Double(Int64.max / 1_000_000_000) - 1.0
        let clampedTimeout = min(timeout, maxNanosSeconds)
        let nanos = Int64(clampedTimeout * 1_000_000_000.0)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(nanos, Int64(Int.max)))))
        timer.setEventHandler {
            let msg = "Probe timeout\n"
            _ = msg.withCString { ptr in
                Darwin.write(STDERR_FILENO, ptr, strlen(ptr))
            }
            Darwin._exit(2)
        }
        watchdogTimer = timer
        timer.resume()
    }
    func start() {
        armIndependentWatchdog()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "trace")
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_MISSING_APIS"] == "1" {
            config.userContentController.addUserScript(WKUserScript(source: """
                const targets=[[Object,'hasOwn','Object.hasOwn'],[Array.prototype,'at','Array.at'],[String.prototype,'at','String.at'],[Object.getPrototypeOf(Uint8Array.prototype),'at','TypedArray.at']];
                for(const [owner,key,name] of targets) {
                    if(!Reflect.deleteProperty(owner,key) || typeof owner[key]!=='undefined')throw new Error('Could not remove '+name);
                }
                window.__issue64EarlyMissingAPIs=targets.map(entry=>entry[2]);
                window.webkit.messageHandlers.trace.postMessage('COMPAT_APIS_REMOVED_AT_DOCUMENT_START');
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_FEEDBACK_RECORDING"] == "1" {
            config.userContentController.add(self, name: "errorFeedback")
        }
        config.userContentController.addUserScript(WKUserScript(source: "window.addEventListener('error',e=>window.webkit.messageHandlers.trace.postMessage(String(e.message)));window.addEventListener('securitypolicyviolation',e=>window.webkit.messageHandlers.trace.postMessage('CSP '+e.blockedURI+' '+e.violatedDirective));window.addEventListener('unhandledrejection',e=>window.webkit.messageHandlers.trace.postMessage(String(e.reason)));console.warn=console.error=(...x)=>window.webkit.messageHandlers.trace.postMessage(x.map(String).join(' '));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.setURLSchemeHandler(ProbeSchemeHandler(root: bundleRoot), forURLScheme: "flux-renderer")
        let width = Double(ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_WIDTH"] ?? "960") ?? 0
        guard width.isFinite, (240...1920).contains(width) else {
            fputs("Probe width must be between 240 and 1920 points\n", stderr)
            exit(2)
        }
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 900), configuration: config)
        let zoom = Double(ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_ZOOM"] ?? "1") ?? 0
        guard zoom.isFinite, (0.5...3).contains(zoom) else {
            fputs("Probe zoom must be between 0.5 and 3\n", stderr)
            exit(2)
        }
        view.pageZoom = zoom
        let theme = ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_THEME"] ?? "system"
        guard ["system", "light", "dark"].contains(theme) else { exit(2) }
        if theme != "system" { view.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua) }
        view.navigationDelegate = self
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_WINDOW"] == "1" {
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            guard let policy = TestWindowPolicy(environment: ProcessInfo.processInfo.environment),
                  let frame = policy.frame(size: window.frame.size, screens: NSScreen.screens.map({ $0.visibleFrame })) else {
                fputs("Probe required test display is unavailable or too small\n", stderr); exit(2)
            }
            window.setFrame(frame, display: false)
            window.title = "FluxMarkdown mathematical memory probe"
            window.contentView = view
            if policy.allowsFocus {
                app.setActivationPolicy(.regular)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(view)
                app.activate(ignoringOtherApps: true)
            } else {
                window.orderBack(nil)
            }
            hostWindow = window
        }
        view.load(URLRequest(url: startURL))
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "errorFeedback" {
            // Test-only recorder: never execute recovery, open a browser or send a report.
            guard let body = message.body as? [String: String],
                  Set(body.keys) == Set(["action", "kind", "generation", "id", "reason"]),
                  let data = try? JSONSerialization.data(withJSONObject: body),
                  let json = String(data: data, encoding: .utf8) else { exit(3) }
            view.evaluateJavaScript("window.__issue64FeedbackMessages.push(\(json))")
            return
        }
        fputs("JS: \(message.body)\n",stderr)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_REPORT_PROCESS"] == "1" {
            // Test-only WebKit SPI. Never guess another application's process if unavailable.
            guard webView.responds(to: NSSelectorFromString("_webProcessIdentifier")),
                  let pid = webView.value(forKey: "_webProcessIdentifier") as? NSNumber,
                  pid.int32Value > 0 else {
                fputs("Owned WebContent identity is unavailable\n", stderr); exit(2)
            }
            fputs("PROBE_WEB_CONTENT_PID \(pid.int32Value)\n", stderr)
        }
        fputs("Page loaded\n",stderr)
        webView.callAsyncJavaScript(script, arguments: ["source":source, "probeZoom":webView.pageZoom,
            "probeTheme":ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_THEME"] ?? "system"], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) { print(String(data: data, encoding: .utf8)!) }
                else { print(String(describing:value)) }
                if ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_CLOSE_WAIT"] == "1" {
                    self.view.configuration.userContentController.removeScriptMessageHandler(forName: "trace")
                    self.view.navigationDelegate = nil
                    self.hostWindow?.contentView = nil
                    self.hostWindow?.orderOut(nil)
                    self.hostWindow = nil
                    self.view = nil
                    fputs("JS: MEMPHASE webview-released\n", stderr)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
                } else if let path = ProcessInfo.processInfo.environment["FLUX_MATH_PROBE_SNAPSHOT"] {
                    webView.takeSnapshot(with: nil) { image, error in
                        guard error == nil, let tiff = image?.tiffRepresentation,
                              let bitmap = NSBitmapImageRep(data: tiff),
                              let png = bitmap.representation(using: .png, properties: [:]) else {
                            fputs("Probe snapshot failed\n", stderr); exit(1)
                        }
                        do { try png.write(to: URL(fileURLWithPath: path)); exit(0) }
                        catch { fputs("Probe snapshot could not be saved\n", stderr); exit(1) }
                    }
                } else { exit(0) }
            case .failure(let error): fputs("\(error)\n",stderr); exit(1)
            }
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fputs("\(error)\n",stderr); exit(1) }
}
guard CommandLine.arguments.count >= 5 else {
    fputs("Probe failed during stage=parse-arguments: expected <url> <bundle-root> <script-path> <source-path> [timeout]\n", stderr)
    exit(2)
}
guard let probeStartURL = URL(string: CommandLine.arguments[1]) else {
    fputs("Probe failed during stage=parse-arguments: invalid start URL\n", stderr)
    exit(2)
}
let probeBundleRoot = URL(fileURLWithPath: CommandLine.arguments[2])
let probeScript: String
do {
    probeScript = try String(contentsOfFile: CommandLine.arguments[3], encoding: .utf8)
} catch {
    fputs("Probe failed during stage=read-workload-script: \(error)\n", stderr)
    exit(2)
}
let probeSource: String
do {
    probeSource = try String(contentsOfFile: CommandLine.arguments[4], encoding: .utf8)
} catch {
    fputs("Probe failed during stage=read-source-fixture: \(error)\n", stderr)
    exit(2)
}
let probe = Probe(startURL: probeStartURL, bundleRoot: probeBundleRoot, script: probeScript, source: probeSource)
probe.start()
app.run()
