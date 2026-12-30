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

import CryptoKit
import XCTest
import WebKit

// MARK: - Timing helpers

struct BenchmarkRenderMeasurement {
    let roundtripMs: Double
    let jsDurationMs: Double
    let htmlLength: Int
    let mermaidCount: Int
}

struct BenchmarkTSVExpectation {
    let rowCount: Int
    let columnCount: Int
    let firstHeaderCell: String
    let lastRowContains: [String]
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
    private var activeRenderDoneArrivalNanos: UInt64?
    private var activeRenderDoneJsDurationMs: Double?
    private var activeRenderLoggedError = false
    private var activeRenderIsTsv = false
    private var activeRenderExpectedTsv: BenchmarkTSVExpectation?
    private var activeRenderTimeoutWorkItem: DispatchWorkItem?
    private var readyAttempt = UUID()
    /// Injectable JS evaluator for deterministic harness testing (defaults to `webView.evaluateJavaScript`).
    var evaluateJS: ((String, @escaping (Any?, Error?) -> Void) -> Void)?
    /// Optional monotonic nanosecond clock override for deterministic round-trip tests (R62 B-F20).
    var customNowNanos: (() -> UInt64)?

    override init() {
        super.init()
        let config = WKWebViewConfiguration()
        config.processPool = WebRendererHost.sharedProcessPool
        let ucc = WKUserContentController()
        ucc.add(self, name: "logger")
        ucc.add(self, name: "benchRenderDone")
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
        activeRenderDoneArrivalNanos = nil
        activeRenderDoneJsDurationMs = nil
        activeRenderLoggedError = false
        activeRenderIsTsv = false
        activeRenderExpectedTsv = nil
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
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "benchRenderDone")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "benchResult")
        webView.navigationDelegate = nil
    }

    private func findIndexHTML() -> URL? {
        let bundle = Bundle(for: BenchmarkWebViewHarness.self)
        return bundle.url(forResource: "index", withExtension: "html", subdirectory: "WebRenderer")
            ?? bundle.url(forResource: "index", withExtension: "html", subdirectory: "dist")
            ?? bundle.url(forResource: "index", withExtension: "html")
    }

    private var activeRenderExpectedMermaidCount: Int = 0

    /// Render markdown and return monotonic Swift-measured round-trip latency, JS-only duration,
    /// resulting HTML length, and verified Mermaid diagram count (B31-31, B31-32, B-15, R62 B-F19/B-F20).
    func renderMarkdown(
        _ content: String,
        options: [String: Any] = [:],
        expectedMermaidCount: Int = 0,
        expectedTSV: BenchmarkTSVExpectation? = nil,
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

        // B31-32 & B33-28: Arm ONE request-scoped deadline BEFORE the initial setup JS round trip
        // and route setup failure, WebContent termination, timeout, disposal, and final callback
        // through the single idempotent `finishActiveRender` completion path!
        let effectiveTimeout = (timeoutSeconds.isFinite && timeoutSeconds > 0) ? timeoutSeconds : 30.0
        let requestID = UUID().uuidString
        guard let reqIDData = try? JSONSerialization.data(withJSONObject: [requestID]),
              let reqIDArray = String(data: reqIDData, encoding: .utf8) else {
            throw NSError(domain: "Benchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Request ID encode failed"])
        }
        let safeRequestID = String(reqIDArray.dropFirst().dropLast())

        let setupJS = """
        (function() {
            if (!window.__benchWrapInstalled) {
                window.__benchWrapInstalled = true;
                window.__benchRender = async function(requestId, text, opts) {
                    const prevStatus = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                    const prevGen = (prevStatus && typeof prevStatus.generation === 'number') ? prevStatus.generation : 0;
                    const isTsv = Boolean(opts && opts.format === 'tsv');
                    const t0 = performance.now();
                    try {
                        if (typeof window.renderMarkdown !== 'function') {
                            throw new Error('window.renderMarkdown is not a function');
                        }
                        await window.renderMarkdown(text, opts);
                        const t1 = performance.now();
                        const jsDurationMs = t1 - t0;
                        // R62 B-F20: Post request-scoped render completion IMMEDIATELY after
                        // renderMarkdown finishes so Swift timestamps round-trip latency BEFORE
                        // post-render DOM validation runs!
                        window.webkit.messageHandlers.benchRenderDone.postMessage(
                            JSON.stringify({ request_id: requestId, ok: true, duration_ms: jsDurationMs })
                        );
                        if (typeof window.__benchAfterRenderHook === 'function') {
                            await window.__benchAfterRenderHook(requestId);
                        }
                        // B15 & R62 B-F19: Inspect render completion status, generation advance,
                        // error UI, and full fixture DOM (including TSV rows/cells) OUTSIDE the
                        // timed round-trip interval!
                        const afterStatus = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                        const statusStr = (afterStatus && typeof afterStatus.status === 'string') ? afterStatus.status : '';
                        const afterGen = (afterStatus && typeof afterStatus.generation === 'number') ? afterStatus.generation : 0;
                        const root = document.getElementById('markdown-preview');
                        const htmlLen = root?.innerHTML?.length ?? 0;
                        const mermaidCount = root ? root.querySelectorAll('.mermaid svg').length : 0;
                        const hasErrorUi = Boolean(root && root.querySelector('.render-error, .error-message, .mermaid-error, .vega-error, .graphviz-error, .katex-error, .math-error, .typst-error, [data-render-error="true"]'));
                        let tsvRowCount = null;
                        let tsvMinColCount = null;
                        let tsvMaxColCount = null;
                        let tsvFirstHeaderCell = null;
                        let tsvLastRowCells = null;
                        let hasExpectedContent = false;
                        if (root && !hasErrorUi) {
                            if (isTsv) {
                                const table = root.querySelector('table');
                                const tbody = table ? table.querySelector('tbody') : null;
                                const rows = tbody
                                    ? Array.from(tbody.querySelectorAll('tr'))
                                    : (table ? Array.from(table.querySelectorAll('tr')) : []);
                                const counts = rows.map(r => r.querySelectorAll('th, td').length);
                                tsvRowCount = rows.length;
                                tsvMinColCount = counts.length > 0 ? Math.min(...counts) : 0;
                                tsvMaxColCount = counts.length > 0 ? Math.max(...counts) : 0;
                                if (rows.length > 0) {
                                    const firstCells = Array.from(rows[0].querySelectorAll('th, td')).map(c => (c.textContent || '').trim());
                                    tsvFirstHeaderCell = firstCells.length > 0 ? firstCells[0] : null;
                                    tsvLastRowCells = Array.from(rows[rows.length - 1].querySelectorAll('th, td')).map(c => (c.textContent || '').trim());
                                }
                                hasExpectedContent = Boolean(table && rows.length > 0 && tsvMinColCount > 0);
                            } else {
                                hasExpectedContent = root.innerHTML.trim().length > 0 && (((root.textContent || '').trim().length > 0) || root.querySelector('svg, img, math, table, pre, code') !== null);
                            }
                        }
                        window.webkit.messageHandlers.benchResult.postMessage(
                            JSON.stringify({
                                request_id: requestId,
                                ok: true,
                                duration_ms: jsDurationMs,
                                html_length: htmlLen,
                                mermaid_count: mermaidCount,
                                render_status: statusStr,
                                generation_advanced: afterGen > prevGen,
                                error_ui_visible: hasErrorUi,
                                has_expected_content: hasExpectedContent,
                                tsv_row_count: tsvRowCount,
                                tsv_min_col_count: tsvMinColCount,
                                tsv_max_col_count: tsvMaxColCount,
                                tsv_first_header_cell: tsvFirstHeaderCell,
                                tsv_last_row_cells: tsvLastRowCells
                            })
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

        let evalJS: (String, @escaping (Any?, Error?) -> Void) -> Void = evaluateJS ?? { [weak webView] script, completion in
            guard let webView else {
                completion(nil, NSError(domain: "Benchmark", code: 9, userInfo: [NSLocalizedDescriptionKey: "WKWebView deallocated"]))
                return
            }
            webView.evaluateJavaScript(script, completionHandler: completion)
        }

        return try await withCheckedThrowingContinuation { continuation in
            renderContinuation = continuation
            activeRenderID = requestID
            activeRenderDoneArrivalNanos = nil
            activeRenderDoneJsDurationMs = nil
            activeRenderLoggedError = false
            activeRenderIsTsv = ((options["format"] as? String)?.lowercased() == "tsv")
            activeRenderExpectedTsv = expectedTSV
            activeRenderExpectedMermaidCount = expectedMermaidCount
            activeRenderStartNanos = customNowNanos?() ?? DispatchTime.now().uptimeNanoseconds

            let timeoutItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    self?.finishActiveRender(
                        requestID: requestID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "renderMarkdown exceeded \(effectiveTimeout)s timeout (request \(requestID))"]
                        ))
                    )
                }
            }
            activeRenderTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timeoutItem)

            let js = "window.__benchRender(\(safeRequestID), \(safeContent), \(optsJson)); undefined;"
            evalJS(setupJS) { [weak self] _, setupError in
                Task { @MainActor in
                    guard let self, self.activeRenderID == requestID else { return }
                    if let setupError {
                        self.finishActiveRender(requestID: requestID, result: .failure(setupError))
                        return
                    }
                    self.activeRenderStartNanos = self.customNowNanos?() ?? DispatchTime.now().uptimeNanoseconds
                    evalJS(js) { [weak self] _, invokeError in
                        if let invokeError {
                            Task { @MainActor in
                                self?.finishActiveRender(requestID: requestID, result: .failure(invokeError))
                            }
                        }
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
        let defaultArrivalNanos = DispatchTime.now().uptimeNanoseconds
        Task { @MainActor in
            let arrivalNanos = customNowNanos?() ?? defaultArrivalNanos
            let messageName = message.name
            let bodyString = message.body as? String
            if messageName == "logger", let body = bodyString {
                if body == "rendererReady" {
                    finishReady(result: .success(()))
                } else if activeRenderID != nil,
                          (body.range(of: #"^\[renderMarkdown:\d+\]\s+ERROR\b"#, options: .regularExpression) != nil
                           || body.range(of: #"\b(?:Mermaid|Vega|Graphviz|Math|Typst)\s+render\s+error\b"#, options: [.regularExpression, .caseInsensitive]) != nil) {
                    activeRenderLoggedError = true
                }
            } else if messageName == "benchRenderDone" {
                guard let body = bodyString,
                      let data = body.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let replyID = json["request_id"] as? String else {
                    finishActiveRender(
                        requestID: nil,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Malformed benchRenderDone message"]
                        ))
                    )
                    return
                }
                guard replyID == activeRenderID else {
                    return
                }
                guard (json["ok"] as? Bool) == true,
                      let jsDurationMs = json["duration_ms"] as? Double,
                      jsDurationMs.isFinite else {
                    finishActiveRender(
                        requestID: replyID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 7,
                            userInfo: [NSLocalizedDescriptionKey: "Malformed benchRenderDone fields: \(json)"]
                        ))
                    )
                    return
                }
                if activeRenderDoneArrivalNanos == nil {
                    activeRenderDoneArrivalNanos = arrivalNanos
                    activeRenderDoneJsDurationMs = jsDurationMs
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
                // B15 & R62 B-F19: Reject fulfilled renders that failed internally (error status, stale
                // generation, visible `.render-error` UI, missing expected content, or incomplete TSV rows/cells)!
                let renderStatus = (json["render_status"] as? String) ?? ""
                let generationAdvanced = (json["generation_advanced"] as? Bool) ?? false
                let errorUiVisible = (json["error_ui_visible"] as? Bool) ?? true
                let hasExpectedContent = (json["has_expected_content"] as? Bool) ?? false
                let mermaidCount = (json["mermaid_count"] as? Int) ?? 0
                let mermaidCountMatches = (activeRenderExpectedMermaidCount <= 0) || (mermaidCount == activeRenderExpectedMermaidCount)
                var tsvValid = true
                if let expectedTSV = activeRenderExpectedTsv {
                    let rowCount = (json["tsv_row_count"] as? Int) ?? 0
                    let minCols = (json["tsv_min_col_count"] as? Int) ?? 0
                    let maxCols = (json["tsv_max_col_count"] as? Int) ?? 0
                    let firstHeader = (json["tsv_first_header_cell"] as? String) ?? ""
                    let lastRow = (json["tsv_last_row_cells"] as? [String]) ?? []
                    tsvValid = (rowCount == expectedTSV.rowCount)
                        && (minCols == expectedTSV.columnCount)
                        && (maxCols == expectedTSV.columnCount)
                        && (firstHeader == expectedTSV.firstHeaderCell)
                        && expectedTSV.lastRowContains.allSatisfy { lastRow.contains($0) }
                } else if activeRenderIsTsv {
                    let rowCount = (json["tsv_row_count"] as? Int) ?? 0
                    let minCols = (json["tsv_min_col_count"] as? Int) ?? 0
                    tsvValid = (rowCount > 0 && minCols > 0)
                }
                guard !activeRenderLoggedError,
                      renderStatus == "completed",
                      generationAdvanced,
                      !errorUiVisible,
                      hasExpectedContent,
                      mermaidCountMatches,
                      tsvValid else {
                    let diagRows = (json["tsv_row_count"] as? Int) ?? -1
                    let diagFirst = (json["tsv_first_header_cell"] as? String) ?? ""
                    finishActiveRender(
                        requestID: replyID,
                        result: .failure(NSError(
                            domain: "Benchmark",
                            code: 10,
                            userInfo: [NSLocalizedDescriptionKey: "renderMarkdown fulfilled without valid completed fixture render: loggedError=\(activeRenderLoggedError) status=\(renderStatus) generationAdvanced=\(generationAdvanced) errorUiVisible=\(errorUiVisible) hasExpectedContent=\(hasExpectedContent) mermaidCount=\(mermaidCount) expectedMermaid=\(activeRenderExpectedMermaidCount) tsvValid=\(tsvValid) tsvRows=\(diagRows) tsvFirst=\(diagFirst)"]
                        ))
                    )
                    return
                }
                // R62 B-F20: Measure roundtrip through arrival of `benchRenderDone` (BEFORE post-render
                // DOM validation ran) while committing the sample ONLY now that `benchResult` validated!
                let doneNanos = activeRenderDoneArrivalNanos ?? arrivalNanos
                let effectiveJsMs = activeRenderDoneJsDurationMs ?? jsDurationMs
                let elapsedNanos = doneNanos >= activeRenderStartNanos ? (doneNanos - activeRenderStartNanos) : 0
                let roundtripMs = Double(elapsedNanos) / 1_000_000.0
                finishActiveRender(
                    requestID: replyID,
                    result: .success(BenchmarkRenderMeasurement(
                        roundtripMs: roundtripMs,
                        jsDurationMs: effectiveJsMs,
                        htmlLength: htmlLength,
                        mermaidCount: mermaidCount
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

    // Configuration (B32-31 & R54 B-01: TEST_RUNNER_BENCH_* are canonical and take precedence
    // over legacy BENCH_* keys; any present-but-malformed budget variable fails loudly instead
    // of silently falling through to another key or a default!)
    static func configuredRunCounts(env: [String: String] = ProcessInfo.processInfo.environment) throws -> (warmup: Int, iterations: Int, cold: Int) {
        func parseStrictBudget(
            canonicalKey: String,
            legacyKey: String,
            defaultValue: Int,
            minValue: Int
        ) throws -> Int {
            let chosenKey: String
            let rawValue: String
            if let canonical = env[canonicalKey] {
                chosenKey = canonicalKey
                rawValue = canonical
            } else if let legacy = env[legacyKey] {
                chosenKey = legacyKey
                rawValue = legacy
            } else {
                return defaultValue
            }
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAsciiDigits = !trimmed.isEmpty && trimmed.count <= 6 && trimmed.unicodeScalars.allSatisfy {
                $0.value >= 48 && $0.value <= 57
            }
            guard isAsciiDigits, let val = Int(trimmed), val >= minValue else {
                throw NSError(
                    domain: "Benchmark",
                    code: 12,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Invalid benchmark budget \(chosenKey)='\(rawValue)': expected integer >= \(minValue) (1-6 ASCII digits)"
                    ]
                )
            }
            return val
        }
        return (
            warmup: try parseStrictBudget(canonicalKey: "TEST_RUNNER_BENCH_WARMUP", legacyKey: "BENCH_WARMUP", defaultValue: 3, minValue: 0),
            iterations: try parseStrictBudget(canonicalKey: "TEST_RUNNER_BENCH_ITERATIONS", legacyKey: "BENCH_ITERATIONS", defaultValue: 10, minValue: 1),
            cold: try parseStrictBudget(canonicalKey: "TEST_RUNNER_BENCH_COLD_RUNS", legacyKey: "BENCH_COLD_RUNS", defaultValue: 3, minValue: 1)
        )
    }

    private var activeRunCounts: (warmup: Int, iterations: Int, cold: Int) = (3, 10, 3)
    var warmupRuns: Int { activeRunCounts.warmup }
    var benchRuns: Int { activeRunCounts.iterations }
    var coldRuns: Int { activeRunCounts.cold }    // full WebView teardown + reload between runs

    // R59 B-F23: Resolve and validate configured run counts in setUpWithError so standalone
    // selection of `testBenchmarkLocalImageCollection` honors BENCH_ITERATIONS and rejects invalid values!
    override func setUpWithError() throws {
        try super.setUpWithError()
        activeRunCounts = try Self.configuredRunCounts()
    }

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

    // MARK: - Tests (deterministic harness/writer regressions live in RenderBenchmarkHarnessTests, B20)

    func testBenchmarkAllFixtures() async throws {
        activeRunCounts = try Self.configuredRunCounts()
        let fm = FileManager.default
        guard fm.fileExists(atPath: fixturesDir.path) else {
            XCTFail("Fixtures directory not found: \(fixturesDir.path)")
            return
        }

        let fixtures = try fm.contentsOfDirectory(at: fixturesDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" || $0.pathExtension == "tsv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        // B35-18: Guard empty fixture discovery and return immediately so an empty run NEVER
        // overwrites swift-bench-latest.json with `results: []`.
        guard !fixtures.isEmpty else {
            XCTFail("No fixture files found in \(fixturesDir.path)")
            return
        }

        var allResults: [[String: Any]] = []

        for fixture in fixtures {
            let result = try await benchmarkFixture(fixture)
            allResults.append(result)
            printFixtureSummary(result)
        }

        try saveResults(allResults)
    }

    static let defaultExpectedMermaidCounts: [String: Int] = [
        "05-mermaid.md": 8,
        "07-mixed.md": 2,
    ]

    static func loadExpectedMermaidCounts(benchmarkDir: URL) -> [String: Int] {
        let expectationsURL = benchmarkDir.appendingPathComponent("fixture-expectations.json")
        guard let data = try? Data(contentsOf: expectationsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let counts = json["mermaidCounts"] as? [String: Any] else {
            return defaultExpectedMermaidCounts
        }
        var parsed: [String: Int] = [:]
        for (k, v) in counts {
            if let num = v as? NSNumber {
                parsed[k] = num.intValue
            }
        }
        return parsed.isEmpty ? defaultExpectedMermaidCounts : parsed
    }

    static func expectedMermaidCount(for fixtureName: String, benchmarkDir: URL? = nil) -> Int {
        let counts = benchmarkDir.map { loadExpectedMermaidCounts(benchmarkDir: $0) } ?? defaultExpectedMermaidCounts
        return counts[fixtureName] ?? 0
    }

    static let defaultExpectedTsvFixtures: [String: BenchmarkTSVExpectation] = [
        "09-table.tsv": BenchmarkTSVExpectation(
            rowCount: 11,
            columnCount: 7,
            firstHeaderCell: "id",
            lastRowContains: ["10", "search-index", "ap-south", "ok"]
        ),
    ]

    static func loadExpectedTsvFixtures(benchmarkDir: URL) -> [String: BenchmarkTSVExpectation] {
        let expectationsURL = benchmarkDir.appendingPathComponent("fixture-expectations.json")
        guard let data = try? Data(contentsOf: expectationsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawFixtures = json["tsvFixtures"] as? [String: Any] else {
            return defaultExpectedTsvFixtures
        }
        var parsed: [String: BenchmarkTSVExpectation] = [:]
        for (name, val) in rawFixtures {
            guard let entry = val as? [String: Any],
                  let rowCount = (entry["rowCount"] as? NSNumber)?.intValue,
                  let columnCount = (entry["columnCount"] as? NSNumber)?.intValue,
                  let firstHeaderCell = entry["firstHeaderCell"] as? String,
                  let lastRowContains = entry["lastRowContains"] as? [String] else {
                continue
            }
            parsed[name] = BenchmarkTSVExpectation(
                rowCount: rowCount,
                columnCount: columnCount,
                firstHeaderCell: firstHeaderCell,
                lastRowContains: lastRowContains
            )
        }
        return parsed.isEmpty ? defaultExpectedTsvFixtures : parsed
    }

    static func expectedTsvFixture(for fixtureName: String, benchmarkDir: URL? = nil) -> BenchmarkTSVExpectation? {
        let fixtures = benchmarkDir.map { loadExpectedTsvFixtures(benchmarkDir: $0) } ?? defaultExpectedTsvFixtures
        return fixtures[fixtureName]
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
        let benchmarkDir = fixturesDir.deletingLastPathComponent()
        let expectedMermaidCount = Self.expectedMermaidCount(
            for: fixtureName,
            benchmarkDir: benchmarkDir
        )
        let expectedTSV = Self.expectedTsvFixture(
            for: fixtureName,
            benchmarkDir: benchmarkDir
        )

        // ── COLD: new WKWebView per run (measure T5 freshly per sample, B31-31, B-15) ──
        print("     Cold runs (\(coldRuns))...")
        for i in 0..<coldRuns {
            let t5_ms = measureCollectImageData(content: content, fileURL: fixturePath)
            coldCollectSamples.append(t5_ms)

            let harness = BenchmarkWebViewHarness()
            defer { harness.dispose() }
            try await harness.loadAndWaitForReady()

            let measurement = try await harness.renderMarkdown(content, options: renderOpts, expectedMermaidCount: expectedMermaidCount, expectedTSV: expectedTSV)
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
            let m = try await warmHarness.renderMarkdown(content, options: renderOpts, expectedMermaidCount: expectedMermaidCount, expectedTSV: expectedTSV)
            print("     [warmup-\(i)] T2_rt=\(String(format: "%.1f", m.roundtripMs))ms T2_js=\(String(format: "%.1f", m.jsDurationMs))ms")
        }

        for i in 0..<benchRuns {
            let t5_ms = measureCollectImageData(content: content, fileURL: fixturePath)
            warmCollectSamples.append(t5_ms)
            let measurement = try await warmHarness.renderMarkdown(content, options: renderOpts, expectedMermaidCount: expectedMermaidCount, expectedTSV: expectedTSV)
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

    // Deterministic harness correctness tests live in Tests/MarkdownTests/RenderBenchmarkHarnessTests.swift
    // so routine `make test`, CI, and release-build jobs (which skip timing workloads in
    // MarkdownTests/RenderBenchmarkTests) always execute them (B33-41).

    func testBenchmarkLocalImageCollection() throws {
        activeRunCounts = try Self.configuredRunCounts()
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
        XCTAssertEqual(samples.count, benchRuns)
        print(String(format: "  local-images (5 SVGs, n=%d) T5 median=%.3fms p95=%.3fms", samples.count, s["median"] ?? 0, s["p95"] ?? 0))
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

    /// B20, F-12 & R54 B-05: Serialize once, write/fsync/close a hidden sibling temp file first,
    /// publish the archive under its final visible `.json` name via no-clobber hard-link
    /// (`Darwin.link`) + parent-directory `fsync`, and atomically replace `swift-bench-latest.json`
    /// via same-directory temp + fsync + rename + parent-directory `fsync` so crash/power-loss
    /// durability is preserved and sync failures preserve the previous latest report.
    static func writeBenchmarkReportAtomically(
        data: Data,
        resultsDir: URL,
        prefix: String,
        timestamp: String,
        writeToFD: ((Int32, Data) throws -> Void)? = nil,
        closeFD: ((Int32) -> Int32)? = nil,
        renamePath: ((String, String) -> Int32)? = nil,
        linkPath: ((String, String) -> Int32)? = nil,
        fsyncDir: ((String) -> Int32)? = nil,
        lstatFile: ((String, UnsafeMutablePointer<stat>) -> Int32)? = nil,
        afterRollbackOwnershipCheck: ((URL) -> Void)? = nil
    ) throws -> (archiveURL: URL, latestURL: URL) {
        let fm = FileManager.default
        try fm.createDirectory(at: resultsDir, withIntermediateDirectories: true)
        let doClose = closeFD ?? { Darwin.close($0) }
        let doRename = renamePath ?? { Darwin.rename($0, $1) }
        let doLink = linkPath ?? { Darwin.link($0, $1) }
        let doFsyncDir = fsyncDir ?? { dirPath in
            let dfd = Darwin.open(dirPath, O_RDONLY)
            if dfd < 0 { return -1 }
            let syncRC = Darwin.fsync(dfd)
            let syncErr = errno
            let closeRC = Darwin.close(dfd)
            if syncRC != 0 {
                errno = syncErr
                return -1
            }
            return closeRC
        }

        func fsyncResultsDir() throws {
            if doFsyncDir(resultsDir.path) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno == 0 ? EIO : errno))
            }
        }

        func writeAllAndFsync(fd: Int32, bytes: Data) throws {
            if let writeToFD {
                try writeToFD(fd, bytes)
                return
            }
            try bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < bytes.count {
                    let n = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    if n == 0 {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                    }
                    written += n
                }
            }
            if Darwin.fsync(fd) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }

        // B22: Scope each file descriptor strictly to write+sync+close so rename/link errors NEVER
        // close the same descriptor twice!
        func writeSyncedFileExclusively(at url: URL, bytes: Data = data) throws {
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            if fd < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            do {
                try writeAllAndFsync(fd: fd, bytes: bytes)
            } catch {
                _ = doClose(fd)
                try? fm.removeItem(at: url)
                throw error
            }
            if doClose(fd) != 0 {
                let errCode = errno
                try? fm.removeItem(at: url)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode))
            }
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let tmpArchiveURL = resultsDir.appendingPathComponent(
            ".\(prefix)-\(timestamp)-\(pid)-\(UUID().uuidString.prefix(8).lowercased()).tmp"
        )
        try writeSyncedFileExclusively(at: tmpArchiveURL)
        var archiveURL: URL?
        do {
            for _ in 0..<8 {
                let uniq = UUID().uuidString.prefix(8).lowercased()
                let candidate = resultsDir.appendingPathComponent("\(prefix)-\(timestamp)-\(pid)-\(uniq).json")
                if doLink(tmpArchiveURL.path, candidate.path) == 0 {
                    archiveURL = candidate
                    break
                }
                let errCode = errno
                if errCode == EEXIST {
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode))
            }
        } catch {
            try? fm.removeItem(at: tmpArchiveURL)
            throw error
        }
        try? fm.removeItem(at: tmpArchiveURL)
        guard let outURL = archiveURL else {
            throw NSError(domain: "Benchmark", code: 11, userInfo: [NSLocalizedDescriptionKey: "Could not allocate exclusive archive filename"])
        }
        // R54 B-05: Sync parent directory after archive hard-link BEFORE touching latest!
        try fsyncResultsDir()

        // R59 B-F21 & R60 B-F08: Serialize snapshot, latest replacement, directory sync, and
        // compensating rollback under a canonical UID-scoped flock directory INDEPENDENT of per-job
        // TMPDIR (under canonical /tmp so tracked benchmark/results/ stays clean while processes
        // with different TMPDIRs share the exact same lock!).
        let doLstat = lstatFile ?? { path, st in Darwin.lstat(path, st) }
        let canonicalDir = resultsDir.standardizedFileURL.resolvingSymlinksInPath().path
        let lockDigest = SHA256.hash(data: Data("\(canonicalDir)\0\(prefix)".utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        let baseTmp = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath()
        let lockDirURL = baseTmp.appendingPathComponent("flux-markdown-bench-locks-\(getuid())", isDirectory: true)
        try fm.createDirectory(at: lockDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var lockDirStat = stat()
        guard Darwin.lstat(lockDirURL.path, &lockDirStat) == 0,
              (lockDirStat.st_mode & S_IFMT) == S_IFDIR,
              lockDirStat.st_uid == getuid() else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(EPERM),
                userInfo: [NSLocalizedDescriptionKey: "Unsafe benchmark lock directory at \(lockDirURL.path)"]
            )
        }
        let lockURL = lockDirURL.appendingPathComponent("flux-bench-lock-\(prefix)-\(lockDigest).lock")
        let lockFD = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(lockFD) }
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(lockFD, LOCK_UN) }

        let latestURL = resultsDir.appendingPathComponent("\(prefix)-latest.json")
        // R59 B-F20: Treat ONLY confirmed ENOENT as absent; abort BEFORE replacement when the
        // incumbent cannot be inspected, is not a regular file, or cannot be fully read!
        var priorLatestBytes: Data? = nil
        var hadPriorLatest = false
        var latestStat = stat()
        if Darwin.lstat(latestURL.path, &latestStat) == 0 {
            guard (latestStat.st_mode & S_IFMT) == S_IFREG else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(EINVAL),
                    userInfo: [NSLocalizedDescriptionKey: "Existing latest benchmark report at \(latestURL.path) is not a regular file"]
                )
            }
            hadPriorLatest = true
            priorLatestBytes = try Data(contentsOf: latestURL)
        } else if errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let tmpLatestURL = resultsDir.appendingPathComponent(".\(prefix)-latest.\(pid).\(UUID().uuidString.prefix(8).lowercased()).tmp")
        try writeSyncedFileExclusively(at: tmpLatestURL)
        var placedStat = stat()
        guard Darwin.lstat(tmpLatestURL.path, &placedStat) == 0 else {
            let errCode = errno
            try? fm.removeItem(at: tmpLatestURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode))
        }
        if doRename(tmpLatestURL.path, latestURL.path) != 0 {
            let errCode = errno
            try? fm.removeItem(at: tmpLatestURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errCode))
        }
        do {
            try fsyncResultsDir()
        } catch {
            // R59 B-F21 & R60 B-F08: Fail CLOSED on ANY unreadable live stat error (not just ENOENT),
            // and quarantine + verify the displaced inode before exclusive link restore or unlink so
            // a racing writer B is NEVER overwritten or unlinked!
            var interveningPreserved = false
            var liveIdentityUnreadable = false
            var liveStat = stat()
            if doLstat(latestURL.path, &liveStat) == 0 {
                if liveStat.st_dev != placedStat.st_dev || liveStat.st_ino != placedStat.st_ino {
                    interveningPreserved = true
                }
            } else {
                let stErr = errno
                interveningPreserved = true
                if stErr != ENOENT {
                    liveIdentityUnreadable = true
                }
            }
            if interveningPreserved {
                let detail = liveIdentityUnreadable
                    ? "live report identity at \(latestURL.path) could not be verified so rollback was skipped to avoid clobbering a newer publication"
                    : "intervening writer replaced \(latestURL.path) so rollback was skipped to preserve newer publication"
                throw NSError(
                    domain: "Benchmark",
                    code: 13,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Latest report directory sync failed (\(error.localizedDescription)); \(detail)",
                        NSUnderlyingErrorKey: error,
                        "interveningWriterPreserved": true,
                        "liveIdentityUnreadable": liveIdentityUnreadable,
                    ]
                )
            }

            afterRollbackOwnershipCheck?(latestURL)

            // R56 F-02, R59 B-F22, R60 B-F08 & R61 B-F16: Quarantine live `latestURL`, verify its
            // inode matches `placedStat`, restore previous latest exclusively via `doLink` (or
            // leave absent), and preserve the synced prior backup copy + record its path/identity
            // whenever restoration or post-restore directory sync fails!
            var rollbackError: Error? = nil
            var racePreservedCompeting = false
            var preservedCompetingPath: String? = nil
            var preservedPriorBackupPath: String? = nil
            var preservedPriorBackupIdentity: [String: Any]? = nil
            do {
                var rollbackTmp: URL? = nil
                var rollbackIdentity: [String: Any]? = nil
                if hadPriorLatest, let priorBytes = priorLatestBytes {
                    let rbURL = resultsDir.appendingPathComponent(".\(prefix)-latest-rb.\(pid).\(UUID().uuidString.prefix(8).lowercased()).tmp")
                    try writeSyncedFileExclusively(at: rbURL, bytes: priorBytes)
                    rollbackTmp = rbURL
                    var rbSt = stat()
                    if Darwin.lstat(rbURL.path, &rbSt) == 0 {
                        rollbackIdentity = [
                            "dev": Int64(rbSt.st_dev),
                            "ino": UInt64(rbSt.st_ino),
                            "size": Int64(rbSt.st_size),
                        ]
                    } else {
                        rollbackIdentity = ["size": priorBytes.count]
                    }
                }
                let qURL = resultsDir.appendingPathComponent(".\(prefix)-latest-q.\(pid).\(UUID().uuidString.prefix(8).lowercased()).tmp")
                if Darwin.rename(latestURL.path, qURL.path) != 0 {
                    let qErr = errno
                    if qErr == ENOENT {
                        if let rb = rollbackTmp { try? fm.removeItem(at: rb) }
                        racePreservedCompeting = true
                    } else {
                        if let rb = rollbackTmp {
                            preservedPriorBackupPath = rb.path
                            preservedPriorBackupIdentity = rollbackIdentity
                        }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(qErr))
                    }
                }
                if !racePreservedCompeting {
                    var qStat = stat()
                    let qMatches = (Darwin.lstat(qURL.path, &qStat) == 0)
                        && (qStat.st_dev == placedStat.st_dev && qStat.st_ino == placedStat.st_ino)
                    if !qMatches {
                        if let rb = rollbackTmp { try? fm.removeItem(at: rb) }
                        if doLink(qURL.path, latestURL.path) == 0 {
                            try? fm.removeItem(at: qURL)
                            try? fsyncResultsDir()
                        } else {
                            preservedCompetingPath = qURL.path
                        }
                        racePreservedCompeting = true
                    } else if hadPriorLatest, let rb = rollbackTmp {
                        if doLink(rb.path, latestURL.path) != 0 {
                            let linkErr = errno
                            try? fm.removeItem(at: qURL)
                            if linkErr == EEXIST {
                                try? fm.removeItem(at: rb)
                                racePreservedCompeting = true
                            } else {
                                // R61 B-F16: Preserve synced `rb` on non-EEXIST restore failure!
                                preservedPriorBackupPath = rb.path
                                preservedPriorBackupIdentity = rollbackIdentity
                                throw NSError(domain: NSPOSIXErrorDomain, code: Int(linkErr))
                            }
                        } else {
                            try? fm.removeItem(at: qURL)
                            do {
                                try fsyncResultsDir()
                            } catch {
                                preservedPriorBackupPath = rb.path
                                preservedPriorBackupIdentity = rollbackIdentity
                                throw error
                            }
                            try? fm.removeItem(at: rb)
                        }
                    } else {
                        try? fm.removeItem(at: qURL)
                        try fsyncResultsDir()
                    }
                }
            } catch let rbErr {
                rollbackError = rbErr
            }
            if racePreservedCompeting {
                var info: [String: Any] = [
                    NSLocalizedDescriptionKey: "Latest report directory sync failed (\(error.localizedDescription)); competing writer raced before rollback and was preserved untouched",
                    NSUnderlyingErrorKey: error,
                    "interveningWriterPreserved": true,
                ]
                if let preservedCompetingPath {
                    info["preservedCompetingPath"] = preservedCompetingPath
                }
                throw NSError(domain: "Benchmark", code: 13, userInfo: info)
            }
            if let rollbackError {
                let artifactURL = resultsDir.appendingPathComponent(".\(prefix)-latest-rollback-unresolved.\(pid).\(UUID().uuidString.prefix(8).lowercased()).json")
                var artifactDict: [String: Any] = [
                    "status": "rollback-durability-unresolved",
                    "latestPath": latestURL.path,
                    "hadPriorLatest": hadPriorLatest,
                    "primaryError": error.localizedDescription,
                    "rollbackError": rollbackError.localizedDescription,
                ]
                if let preservedPriorBackupPath {
                    artifactDict["preservedPriorBackupPath"] = preservedPriorBackupPath
                    if let preservedPriorBackupIdentity {
                        artifactDict["preservedPriorBackupIdentity"] = preservedPriorBackupIdentity
                    }
                }
                var artifactFileWritten = false
                var artifactWriteErr: Error? = nil
                var artifactDirSyncErr: Error? = nil
                do {
                    let artifactData = try JSONSerialization.data(withJSONObject: artifactDict, options: [.prettyPrinted, .sortedKeys])
                    try writeSyncedFileExclusively(at: artifactURL, bytes: artifactData)
                    artifactFileWritten = true
                    do {
                        try fsyncResultsDir()
                    } catch {
                        artifactDirSyncErr = error
                    }
                } catch {
                    artifactWriteErr = error
                }

                var userInfo: [String: Any] = [
                    NSUnderlyingErrorKey: rollbackError,
                    "unresolvedRollbackArtifactDurabilityConfirmed": (artifactFileWritten && artifactDirSyncErr == nil),
                ]
                if let preservedPriorBackupPath {
                    userInfo["preservedPriorBackupPath"] = preservedPriorBackupPath
                    if let preservedPriorBackupIdentity {
                        userInfo["preservedPriorBackupIdentity"] = preservedPriorBackupIdentity
                    }
                }
                let detail: String
                if artifactFileWritten && artifactDirSyncErr == nil {
                    userInfo["unresolvedRollbackArtifactPath"] = artifactURL.path
                    detail = "retained unresolved rollback artifact at \(artifactURL.path)"
                } else if artifactFileWritten, let dsErr = artifactDirSyncErr {
                    userInfo["unresolvedRollbackArtifactPath"] = artifactURL.path
                    userInfo["unresolvedRollbackArtifactError"] = dsErr.localizedDescription
                    detail = "wrote unresolved rollback artifact at \(artifactURL.path) (directory sync unconfirmed: \(dsErr.localizedDescription))"
                } else {
                    let wErrDesc = artifactWriteErr?.localizedDescription ?? "unknown error"
                    userInfo["unresolvedRollbackArtifactError"] = wErrDesc
                    detail = "unresolved rollback artifact unavailable (\(wErrDesc))"
                }
                let backupDetail = preservedPriorBackupPath.map { "; preserved prior report copy at \($0)" } ?? ""
                userInfo[NSLocalizedDescriptionKey] = "Latest report directory sync failed and rollback durability sync failed (\(rollbackError.localizedDescription)); \(detail)\(backupDetail)"
                throw NSError(domain: "Benchmark", code: 12, userInfo: userInfo)
            }
            throw error
        }
        return (outURL, latestURL)
    }

    private func saveResults(_ results: [[String: Any]]) throws {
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
        let (outURL, latestURL) = try Self.writeBenchmarkReportAtomically(
            data: data,
            resultsDir: resultsDir,
            prefix: "swift-bench",
            timestamp: timestamp
        )

        print("\n  ✅ Swift benchmark results saved to:")
        print("     \(outURL.path)")
        print("     \(latestURL.path) (latest)")
    }
}
