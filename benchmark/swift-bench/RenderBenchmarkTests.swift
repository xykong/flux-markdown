/**
 * Layer 2: Swift / WKWebView Rendering Benchmark
 *
 * Measures:
 *   T2: evaluateJavaScript(renderMarkdown) round-trip (Swift → JS → Swift callback)
 *   T5: collectImageData() duration (synchronous image base64 encoding, main thread)
 *   T_webview_init: WKWebView load + rendererReady handshake
 *
 * Run via:
 *   xcodebuild test -project FluxMarkdown.xcodeproj \
 *     -scheme Markdown -destination 'platform=macOS,arch=arm64' \
 *     -only-testing MarkdownTests/RenderBenchmarkTests \
 *     2>&1 | tee benchmark/results/swift-bench-raw.log
 *
 * Results are written to benchmark/results/swift-bench-TIMESTAMP.json
 */

import XCTest
import WebKit

// MARK: - Timing helpers

struct BenchmarkRenderMeasurement {
    let roundtripMs: Double
    let jsDurationMs: Double
    let htmlLength: Int
}

private func stats(_ samples: [Double]) -> [String: Double] {
    guard !samples.isEmpty else { return [:] }
    let sorted = samples.sorted()
    let n = sorted.count
    let mean = samples.reduce(0, +) / Double(n)
    let variance = n > 1 ? samples.reduce(0) { $0 + pow($1 - mean, 2) } / Double(n - 1) : 0
    let stddev = sqrt(variance)
    func pct(_ p: Int) -> Double { sorted[min(Int(ceil(Double(p) / 100 * Double(n))) - 1, n - 1)] }
    return [
        "n": Double(n),
        "mean": mean,
        "median": pct(50),
        "p95": pct(95),
        "p99": pct(99),
        "min": sorted[0],
        "max": sorted[n - 1],
        "stddev": stddev,
        "cv": mean > 0 ? stddev / mean : 0,
    ]
}

// MARK: - BenchmarkWebViewHarness

/// Minimal WKWebView harness that replicates the real rendering pipeline
/// (both QuickLook and MainApp paths share the same JS bridge and collectImageData logic).
@MainActor
class BenchmarkWebViewHarness: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

    private(set) var webView: WKWebView!
    private var rendererReadyContinuation: CheckedContinuation<Void, Error>?
    private var renderContinuation: CheckedContinuation<BenchmarkRenderMeasurement, Error>?
    private var activeRenderID: String?
    private var activeRenderStartNanos: UInt64 = 0
    private var activeRenderTimeoutWorkItem: DispatchWorkItem?
    private var readyAttempt = UUID()

    override init() {
        super.init()
        let config = WKWebViewConfiguration()
        config.processPool = WebRendererHost.sharedProcessPool
        let ucc = WKUserContentController()
        ucc.add(self, name: "logger")
        ucc.add(self, name: "benchResult")
        config.userContentController = ucc
        if let root = findIndexHTML()?.deletingLastPathComponent() {
            config.setURLSchemeHandler(RendererBundleSchemeHandler(rootDirectory: root),
                                       forURLScheme: RendererBundleSchemeHandler.scheme)
        }
        if #available(macOS 11.0, *) {
            let prefs = WKWebpagePreferences()
            prefs.allowsContentJavaScript = true
            config.defaultWebpagePreferences = prefs
        }
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        webView.navigationDelegate = self
    }

    private func finishReady(result: Result<Void, Error>) {
        guard let pending = rendererReadyContinuation else { return }
        rendererReadyContinuation = nil
        switch result {
        case .success:
            pending.resume(returning: ())
        case .failure(let error):
            pending.resume(throwing: error)
        }
    }

    private func finishActiveRender(requestID: String?, result: Result<BenchmarkRenderMeasurement, Error>) {
        if let requestID, requestID != activeRenderID {
            return
        }
        activeRenderTimeoutWorkItem?.cancel()
        activeRenderTimeoutWorkItem = nil
        activeRenderID = nil
        guard let pending = renderContinuation else { return }
        renderContinuation = nil
        switch result {
        case .success(let measurement):
            pending.resume(returning: measurement)
        case .failure(let error):
            pending.resume(throwing: error)
        }
    }

    /// Use the same scheme as production so split JS/CSS/WASM assets can load.
    func loadAndWaitForReady() async throws {
        guard findIndexHTML() != nil else {
            throw NSError(domain: "Benchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: "index.html not found"])
        }
        return try await withCheckedThrowingContinuation { continuation in
            rendererReadyContinuation = continuation
            readyAttempt = UUID()
            let attempt = readyAttempt
            webView.load(URLRequest(url: RendererBundleSchemeHandler.rendererURL()))
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.readyAttempt == attempt else { return }
                self.finishReady(result: .failure(NSError(
                    domain: "Benchmark",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Renderer handshake exceeded 15 seconds"]
                )))
            }
        }
    }

    func dispose() {
        let disposedError = NSError(
            domain: "Benchmark",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "Benchmark harness disposed while operation was in flight"]
        )
        finishReady(result: .failure(disposedError))
        finishActiveRender(requestID: nil, result: .failure(disposedError))
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "logger")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "benchResult")
        webView.navigationDelegate = nil
    }

    private func findIndexHTML() -> URL? {
        let bundle = Bundle(for: BenchmarkWebViewHarness.self)
        return bundle.url(forResource: "index", withExtension: "html", subdirectory: "WebRenderer")
            ?? bundle.url(forResource: "index", withExtension: "html", subdirectory: "dist")
            ?? bundle.url(forResource: "index", withExtension: "html")
    }

    /// Render markdown and return monotonic Swift-measured round-trip latency, JS-only duration,
    /// and resulting HTML length (B31-31 & B31-32).
    func renderMarkdown(
        _ content: String,
        options: [String: Any] = [:],
        timeoutSeconds: TimeInterval = 30.0
    ) async throws -> BenchmarkRenderMeasurement {
        guard renderContinuation == nil else {
            throw NSError(domain: "Benchmark", code: 5, userInfo: [NSLocalizedDescriptionKey: "Concurrent renderMarkdown request already in flight"])
        }
        guard let contentData = try? JSONSerialization.data(withJSONObject: [content]),
              let contentJsonArray = String(data: contentData, encoding: .utf8) else {
            throw NSError(domain: "Benchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "JSON encode failed"])
        }
        let safeContent = String(contentJsonArray.dropFirst().dropLast())

        var opts = options
        opts["theme"] = "light"
        guard let optsData = try? JSONSerialization.data(withJSONObject: opts),
              let optsJson = String(data: optsData, encoding: .utf8) else {
            throw NSError(domain: "Benchmark", code: 3, userInfo: [NSLocalizedDescriptionKey: "Options encode failed"])
        }

        // B31-32: Wrap renderMarkdown with per-request ID and structured promise-rejection reporting
        // so async renderer failures settle immediately instead of hanging until test timeout!
        let setupJS = """
        (function() {
            if (!window.__benchWrapInstalled) {
                window.__benchWrapInstalled = true;
                window.__benchRender = async function(requestId, text, opts) {
                    const t0 = performance.now();
                    try {
                        if (typeof window.renderMarkdown !== 'function') {
                            throw new Error('window.renderMarkdown is not a function');
                        }
                        await window.renderMarkdown(text, opts);
                        const t1 = performance.now();
                        const htmlLen = document.getElementById('markdown-preview')?.innerHTML?.length ?? 0;
                        window.webkit.messageHandlers.benchResult.postMessage(
                            JSON.stringify({ request_id: requestId, ok: true, duration_ms: t1 - t0, html_length: htmlLen })
                        );
                    } catch (err) {
                        const base = err && err.message ? String(err.message) : String(err);
                        const msg = err && err.stack && !String(err.stack).includes(base)
                            ? base + '\\n' + String(err.stack)
                            : (err && err.stack ? String(err.stack) : base);
                        window.webkit.messageHandlers.benchResult.postMessage(
                            JSON.stringify({ request_id: requestId, ok: false, error: msg })
                        );
                    }
                };
            }
        })();
        """
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(setupJS) { _, error in
                if let error = error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }

        let requestID = UUID().uuidString
        guard let reqIDData = try? JSONSerialization.data(withJSONObject: [requestID]),
              let reqIDArray = String(data: reqIDData, encoding: .utf8) else {
            throw NSError(domain: "Benchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Request ID encode failed"])
        }
        let safeRequestID = String(reqIDArray.dropFirst().dropLast())

        return try await withCheckedThrowingContinuation { continuation in
            renderContinuation = continuation
            activeRenderID = requestID
            activeRenderStartNanos = DispatchTime.now().uptimeNanoseconds

            let timeoutItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    self?.finishActiveRender(
                        requestID: requestID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "renderMarkdown exceeded \(timeoutSeconds)s timeout (request \(requestID))"]
                        ))
                    )
                }
            }
            activeRenderTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

            let js = "window.__benchRender(\(safeRequestID), \(safeContent), \(optsJson)); undefined;"
            webView.evaluateJavaScript(js) { [weak self] _, error in
                if let error = error {
                    Task { @MainActor in
                        self?.finishActiveRender(requestID: requestID, result: .failure(error))
                    }
                }
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let arrivalNanos = DispatchTime.now().uptimeNanoseconds
        Task { @MainActor in
            let messageName = message.name
            let bodyString = message.body as? String
            if messageName == "logger", let body = bodyString {
                if body == "rendererReady" {
                    finishReady(result: .success(()))
                }
            } else if messageName == "benchResult" {
                guard let body = bodyString,
                      let data = body.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    finishActiveRender(
                        requestID: nil,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Malformed non-JSON benchResult message"]
                        ))
                    )
                    return
                }
                guard let replyID = json["request_id"] as? String else {
                    finishActiveRender(
                        requestID: nil,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Malformed benchResult message missing request_id"]
                        ))
                    )
                    return
                }
                guard replyID == activeRenderID else {
                    // Late reply from an already-timed-out or completed request: ignore safely.
                    return
                }
                if (json["ok"] as? Bool) == false {
                    let errMsg = (json["error"] as? String) ?? "Unknown asynchronous renderMarkdown rejection"
                    finishActiveRender(
                        requestID: replyID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 8,
                            userInfo: [NSLocalizedDescriptionKey: "renderMarkdown rejected: \(errMsg)"]
                        ))
                    )
                    return
                }
                guard (json["ok"] as? Bool) == true,
                      let jsDurationMs = json["duration_ms"] as? Double,
                      jsDurationMs.isFinite,
                      let htmlLength = json["html_length"] as? Int else {
                    finishActiveRender(
                        requestID: replyID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Malformed benchResult fields: \(json)"]
                        ))
                    )
                    return
                }
                let elapsedNanos = arrivalNanos >= activeRenderStartNanos ? (arrivalNanos - activeRenderStartNanos) : 0
                let roundtripMs = Double(elapsedNanos) / 1_000_000.0
                finishActiveRender(
                    requestID: replyID,
                    result: .success(BenchmarkRenderMeasurement(
                        roundtripMs: roundtripMs,
                        jsDurationMs: jsDurationMs,
                        htmlLength: htmlLength
                    ))
                )
            }
        }
    }

    // MARK: - WKNavigationDelegate failure reporting

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            finishReady(result: .failure(error))
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            finishReady(result: .failure(error))
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            let crashError = NSError(
                domain: "Benchmark",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "WKWebView WebContent process terminated during benchmark"]
            )
            finishReady(result: .failure(crashError))
            finishActiveRender(requestID: nil, result: .failure(crashError))
        }
    }
}

// MARK: - RenderBenchmarkTests

@MainActor
final class RenderBenchmarkTests: XCTestCase {

    // Configuration (B32-31: honor validated BENCH_WARMUP / BENCH_ITERATIONS / BENCH_COLD_RUNS
    // forwarded from benchmark/run-all.sh via TEST_RUNNER_* environment variables!)
    static func configuredRunCounts(env: [String: String] = ProcessInfo.processInfo.environment) -> (warmup: Int, iterations: Int, cold: Int) {
        func parseCount(_ keys: [String], defaultValue: Int, minValue: Int) -> Int {
            for k in keys {
                guard let raw = env[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
                if let val = Int(raw), val >= minValue {
                    return val
                }
            }
            return defaultValue
        }
        return (
            warmup: parseCount(["BENCH_WARMUP", "TEST_RUNNER_BENCH_WARMUP"], defaultValue: 3, minValue: 0),
            iterations: parseCount(["BENCH_ITERATIONS", "TEST_RUNNER_BENCH_ITERATIONS"], defaultValue: 10, minValue: 1),
            cold: parseCount(["BENCH_COLD_RUNS", "TEST_RUNNER_BENCH_COLD_RUNS"], defaultValue: 3, minValue: 1)
        )
    }

    var warmupRuns: Int { Self.configuredRunCounts().warmup }
    var benchRuns: Int { Self.configuredRunCounts().iterations }
    var coldRuns: Int { Self.configuredRunCounts().cold }    // full WebView teardown + reload between runs

    var fixturesDir: URL {
        let env = ProcessInfo.processInfo.environment
        if let srcRoot = env["TEST_RUNNER_SRCROOT"] ?? env["SRCROOT"] {
            let candidate = URL(fileURLWithPath: srcRoot).appendingPathComponent("benchmark/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        var url = URL(fileURLWithPath: #file)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return url.appendingPathComponent("fixtures")
    }

    var resultsDir: URL {
        fixturesDir.deletingLastPathComponent().appendingPathComponent("results")
    }

    // MARK: - Tests

    func testBenchmarkAllFixtures() async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fixturesDir.path) else {
            XCTFail("Fixtures directory not found: \(fixturesDir.path)")
            return
        }

        let fixtures = try fm.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" || $0.pathExtension == "tsv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertFalse(fixtures.isEmpty, "No fixture files found in \(fixturesDir.path)")

        var allResults: [[String: Any]] = []

        for fixture in fixtures {
            let result = try await benchmarkFixture(fixture)
            allResults.append(result)
            printFixtureSummary(result)
        }

        try saveResults(allResults)
    }

    // MARK: - Benchmark a single fixture

    private func benchmarkFixture(_ fixturePath: URL) async throws -> [String: Any] {
        let fixtureName = fixturePath.lastPathComponent
        let content = try String(contentsOf: fixturePath, encoding: .utf8)
        let contentLengthKB = Double(content.utf8.count) / 1024.0

        print("\n  📄 \(fixtureName) (\(String(format: "%.1f", contentLengthKB)) KB)")

        var coldRoundtripSamples: [Double] = []
        var coldJsSamples: [Double] = []
        var warmRoundtripSamples: [Double] = []
        var warmJsSamples: [Double] = []
        var coldCollectSamples: [Double] = []
        var warmCollectSamples: [Double] = []

        let renderOpts: [String: Any] = fixturePath.pathExtension.lowercased() == "tsv"
            ? ["format": "tsv", "context": "quicklook"]
            : ["context": "quicklook"]

        // ── COLD: new WKWebView per run (measure T5 freshly per sample, B31-31) ──
        print("     Cold runs (\(coldRuns))...")
        for i in 0..<coldRuns {
            let t5_ms = measureCollectImageData(content: content, fileURL: fixturePath)
            coldCollectSamples.append(t5_ms)

            let harness = BenchmarkWebViewHarness()
            defer { harness.dispose() }
            try await harness.loadAndWaitForReady()

            let measurement = try await harness.renderMarkdown(content, options: renderOpts)
            coldRoundtripSamples.append(measurement.roundtripMs)
            coldJsSamples.append(measurement.jsDurationMs)
            print("     [cold-\(i)] T2_rt=\(String(format: "%.1f", measurement.roundtripMs))ms T2_js=\(String(format: "%.1f", measurement.jsDurationMs))ms T5=\(String(format: "%.3f", t5_ms))ms")
        }

        // ── WARM: same WKWebView, multiple renders ──────────────────────────
        print("     Warm runs (\(warmupRuns) warmup + \(benchRuns) measured)...")
        let warmHarness = BenchmarkWebViewHarness()
        defer { warmHarness.dispose() }
        try await warmHarness.loadAndWaitForReady()

        for i in 0..<warmupRuns {
            let m = try await warmHarness.renderMarkdown(content, options: renderOpts)
            print("     [warmup-\(i)] T2_rt=\(String(format: "%.1f", m.roundtripMs))ms T2_js=\(String(format: "%.1f", m.jsDurationMs))ms")
        }

        for i in 0..<benchRuns {
            let t5_ms = measureCollectImageData(content: content, fileURL: fixturePath)
            warmCollectSamples.append(t5_ms)
            let measurement = try await warmHarness.renderMarkdown(content, options: renderOpts)
            warmRoundtripSamples.append(measurement.roundtripMs)
            warmJsSamples.append(measurement.jsDurationMs)
            print("     [warm-\(i)] T2_rt=\(String(format: "%.1f", measurement.roundtripMs))ms T2_js=\(String(format: "%.1f", measurement.jsDurationMs))ms html=\(measurement.htmlLength/1024)KB")
        }

        return [
            "fixture": fixtureName,
            "content_length_kb": contentLengthKB,
            "cold": [
                "t2_roundtrip": stats(coldRoundtripSamples),
                "t2_js_render": stats(coldJsSamples),
                "t5_collect_image": stats(coldCollectSamples),
            ],
            "warm": [
                "t2_roundtrip": stats(warmRoundtripSamples),
                "t2_js_render": stats(warmJsSamples),
                "t5_collect_image": stats(warmCollectSamples),
            ],
        ]
    }

    // MARK: - T5: collectImageData measurement (calls production collector with monotonic clock)

    private func measureCollectImageData(content: String, fileURL: URL) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        _ = MarkdownImageDataCollector.collectImageData(from: fileURL, content: content)
        let end = DispatchTime.now().uptimeNanoseconds
        return Double(end >= start ? (end - start) : 0) / 1_000_000.0
    }

    func testBenchmarkHarnessMeasuresSwiftRoundtripAndRejectsAsyncErrorsWithoutHanging() async throws {
        // B31-31 & B31-32: Verify Swift callback delay is reflected in roundtripMs (separate from
        // jsDurationMs), and verify async promise rejections & malformed benchResult payloads settle
        // quickly with structured errors instead of hanging!
        let harness = BenchmarkWebViewHarness()
        defer { harness.dispose() }
        try await harness.loadAndWaitForReady()

        // 1. Normal render measures Swift roundtrip >= JS duration (positive finite values).
        let ok = try await harness.renderMarkdown("# Hello\n\nWorld", timeoutSeconds: 10.0)
        XCTAssertGreaterThan(ok.roundtripMs, 0)
        XCTAssertGreaterThanOrEqual(ok.jsDurationMs, 0)
        XCTAssertGreaterThan(ok.htmlLength, 0)

        // 2. Async rejection settles promptly with structured error (does NOT hang).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            harness.webView.evaluateJavaScript("window.renderMarkdown = () => Promise.reject(new Error('synthetic-bench-reject')); undefined;") { _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        let rejectStart = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Reject", timeoutSeconds: 5.0)
            XCTFail("Expected async renderMarkdown rejection to throw")
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - rejectStart) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 3000.0, "Async rejection must settle promptly without waiting for timeout")
            XCTAssertTrue(error.localizedDescription.contains("synthetic-bench-reject"), "Unexpected error: \(error)")
        }

        // 3. Malformed benchResult payload settles promptly with structured error (does NOT hang).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            harness.webView.evaluateJavaScript(
                "window.__benchRender = function() { window.webkit.messageHandlers.benchResult.postMessage('not-json'); }; undefined;"
            ) { _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        let malStart = DispatchTime.now().uptimeNanoseconds
        do {
            _ = try await harness.renderMarkdown("# Malformed", timeoutSeconds: 5.0)
            XCTFail("Expected malformed benchResult to throw")
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - malStart) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 3000.0, "Malformed benchResult must settle promptly without hanging")
            XCTAssertTrue(error.localizedDescription.contains("Malformed"), "Unexpected error: \(error)")
        }
    }

    func testConfiguredRunCountsHonorsValidatedOverrides() {
        // B32-31: Verify custom WARMUP / ITERATIONS / COLD_RUNS overrides are parsed and invalid values fall back safely.
        let defaults = Self.configuredRunCounts(env: [:])
        XCTAssertEqual(defaults.warmup, 3)
        XCTAssertEqual(defaults.iterations, 10)
        XCTAssertEqual(defaults.cold, 3)

        let overridden = Self.configuredRunCounts(env: [
            "TEST_RUNNER_BENCH_WARMUP": "1",
            "TEST_RUNNER_BENCH_ITERATIONS": "2",
            "TEST_RUNNER_BENCH_COLD_RUNS": "4",
        ])
        XCTAssertEqual(overridden.warmup, 1)
        XCTAssertEqual(overridden.iterations, 2)
        XCTAssertEqual(overridden.cold, 4)

        let zeroWarmup = Self.configuredRunCounts(env: [
            "BENCH_WARMUP": "0",
            "BENCH_ITERATIONS": "1",
            "BENCH_COLD_RUNS": "1",
        ])
        XCTAssertEqual(zeroWarmup.warmup, 0)
        XCTAssertEqual(zeroWarmup.iterations, 1)
        XCTAssertEqual(zeroWarmup.cold, 1)

        let invalid = Self.configuredRunCounts(env: [
            "BENCH_WARMUP": "-1",
            "BENCH_ITERATIONS": "0",
            "BENCH_COLD_RUNS": "abc",
        ])
        XCTAssertEqual(invalid.warmup, 3)
        XCTAssertEqual(invalid.iterations, 10)
        XCTAssertEqual(invalid.cold, 3)
    }

    func testBenchmarkLocalImageCollection() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bench-imgs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let svg = Data("<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64'><rect width='64' height='64' fill='#0969da'/></svg>".utf8)
        var md = "# Image Collection Benchmark\n\n"
        for i in 0..<5 {
            let name = "diagram-\(i).svg"
            try svg.write(to: dir.appendingPathComponent(name))
            md += "![diagram \(i)](\(name))\n\n"
        }
        let docURL = dir.appendingPathComponent("images.md")
        var samples: [Double] = []
        for _ in 0..<benchRuns {
            let t0 = CFAbsoluteTimeGetCurrent()
            let collected = MarkdownImageDataCollector.collectImageData(from: docURL, content: md)
            let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            XCTAssertGreaterThanOrEqual(collected.count, 5)
            XCTAssertNotNil(collected["diagram-0.svg"])
            samples.append(dt)
        }
        let s = stats(samples)
        print(String(format: "  local-images (5 SVGs) T5 median=%.3fms p95=%.3fms", s["median"] ?? 0, s["p95"] ?? 0))
    }

    // MARK: - Output helpers

    private func printFixtureSummary(_ result: [String: Any]) {
        guard let fixture = result["fixture"] as? String,
              let cold = result["cold"] as? [String: Any],
              let warm = result["warm"] as? [String: Any],
              let coldT2 = cold["t2_roundtrip"] as? [String: Double],
              let warmT2 = warm["t2_roundtrip"] as? [String: Double] else { return }

        print(String(format: "  %@ cold p50=%.1fms p95=%.1fms  warm p50=%.1fms p95=%.1fms",
                     fixture as NSString,
                     coldT2["median"] ?? 0,
                     coldT2["p95"] ?? 0,
                     warmT2["median"] ?? 0,
                     warmT2["p95"] ?? 0))
    }

    private func saveResults(_ results: [[String: Any]]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: resultsDir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = formatter.string(from: Date())

        let report: [String: Any] = [
            "meta": [
                "layer": "swift",
                "timestamp": ISO8601DateFormatter().string(from: Date()),
                "warmup_runs": warmupRuns,
                "bench_runs": benchRuns,
                "cold_runs": coldRuns,
                "os_version": ProcessInfo.processInfo.operatingSystemVersionString,
                "process_count": ProcessInfo.processInfo.processorCount,
            ],
            "results": results,
        ]

        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])

        let outURL = resultsDir.appendingPathComponent("swift-bench-\(timestamp).json")
        try data.write(to: outURL)

        let latestURL = resultsDir.appendingPathComponent("swift-bench-latest.json")
        try data.write(to: latestURL)

        print("\n  ✅ Swift benchmark results saved to:")
        print("     \(outURL.path)")
        print("     \(latestURL.path) (latest)")
    }
}
