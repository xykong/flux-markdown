# Performance: Baseline, Roadmap, and Measurements

This document tracks FluxMarkdown's performance baselines, bundle payload budgets, and reproducible benchmark measurements. Historical performance notes are archived under `docs/history/performance/`.

---

## 1. Current Baseline (2026-12-09 — Post-Architecture Audit)

### Bundle & Packaging Payload

| Metric | Before (`9d1e903`) | After (2026-12-09) | Change |
|--------|--------------------|--------------------|--------|
| Eager startup JS+CSS (`dist/index.html`) | `1,470.3 KiB` (`1,505,591 B`, eager `mermaid` 816.5 KiB) | `655.5 KiB` (dependency-free `renderer-compat`) | **-55.4%** (`-814.8 KiB`) |
| `web-renderer/dist` files / size | `173` files / `47.04 MiB` | `150` files / `46.26 MiB` (`.woff2`-only KaTeX) | `-23` legacy font files |
| `MarkdownPreview.appex` (`dist/`) | `47 MiB` (`53 MiB` total `.appex`) | `17 MiB` (`23 MiB` total `.appex`) | **-56.6%** (`-30 MiB`) |
| `FluxMarkdown.app` Release bundle | `112 MiB` | `83 MiB` | **-25.9%** (`-29 MiB`) |
| `appcast.xml` feed size | `184.3 KB` (`81` items) | `32.5 KB` (`15` items retained) | **-82.3%** |
| `git archive HEAD` (`tar.gz`) | `13.27 MiB` (`13,910,499 B`) | `2.68 MiB` (`2,812,548 B`) | **-79.8%** |

### Layer 2: Real `WKWebView` Round-Trip (`benchmark/results/swift-bench-latest.json`)

Measured on Apple Silicon macOS (`arm64`, `RenderBenchmarkTests`, `context: quicklook`):

| Fixture | Size | Cold p50 | Warm p50 | Warm p95 |
|---------|------|----------|----------|----------|
| `01-tiny.md` | 0.3 KB | 45.0 ms | 2.0 ms | 5.0 ms |
| `02-small-gfm.md` | 3.2 KB | 408.0 ms | 4.0 ms | 12.0 ms |
| `03-medium-code.md` | 17.6 KB | 88.0 ms | 25.0 ms | 27.0 ms |
| `04-large-prose.md` | 16.2 KB | 64.0 ms | 8.0 ms | 13.0 ms |
| `05-mermaid.md` | 7.1 KB | 433.0 ms | 227.0 ms | 247.0 ms |
| `06-katex.md` (MathJax 4) | 4.0 KB | 181.0 ms | 62.0 ms | 67.0 ms |
| `07-mixed.md` | 11.2 KB | 270.0 ms | 102.0 ms | 106.0 ms |
| `08-typst-math.md` (QuickLook transpile) | 0.7 KB | 113.0 ms | 25.0 ms | 28.0 ms |
| `09-table.tsv` | 0.4 KB | 30.0 ms | 1.0 ms | 1.0 ms |
| Local 5-SVG image collection (`T5`) | 5 SVGs | — | 0.333 ms | 1.742 ms |

### Real WebKit 2 MiB Progressive Load (`benchmark/quicklook-load/compare.py`)

Measured serially in fresh native WebKit processes on a 2 MiB dense Markdown corpus (`14,438` blocks):
- First observed DOM insertion (`firstDOM`, `MutationObserver` timestamp; precedes layout/paint and does not measure visible screen presentation): **124 ms** (`41` blocks committed immediately)
- Full completion (`complete`): **660–665 ms**
- Max event-loop turn gap (`maxTurnGap`): **112–113 ms**

---

## 2. Running Benchmarks

- **All layers**: `bash benchmark/run-all.sh` (pass `LOCAL_DEPLOYMENT_TARGET=12.0` on Xcode 27+; installs `benchmark/js-bench` dependencies separately)
- **Layer 1 (Playwright over local HTTP server)**: ensure `web-renderer/dist/` is built, install the separate benchmark package (`npm --prefix benchmark/js-bench ci`) with Playwright headless Chromium available (`npx --prefix benchmark/js-bench playwright install chromium` if needed), then run `node benchmark/js-bench/bench.mjs`
- **Layer 2 (Native `WKWebView` via XCTest)**: `xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -only-testing:MarkdownTests/RenderBenchmarkTests`
- **Layer 3 (Quick Look thumbnail wall-clock)**: `bash benchmark/ql-bench/ql-bench.sh`
- **2 MiB Progressive Load WebKit probe**: `python3 benchmark/quicklook-load/compare.py --renderer current web-renderer/dist --case dense --runs 5`

---

## 3. Historical Archives

- `docs/history/performance/BENCHMARK_BASELINE.md`
- `docs/history/performance/OPTIMIZATION_ROADMAP.md`
- `docs/history/performance/PERFORMANCE_OPTIMIZATION_PLAN.md`
