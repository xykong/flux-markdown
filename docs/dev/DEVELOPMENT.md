# Development Guide

## Principles

See [`AGENTS.md`](../../AGENTS.md) and [`.clinerules`](../../.clinerules) for project-wide rules:

1. **TDD (Test-Driven Development)**: Write a failing test or acceptance metric before implementing fixes or features.
2. **Ecosystem & Dependencies**: Prefer vetted packages over custom parsers; keep `web-renderer/package-lock.json` locked (`npm ci`).
3. **Documentation (Doc-First)**: Record architecture and hard-problem investigations under `docs/debug/DEBUG_*.md`.
4. **Error UX**: Route every user-facing error through `ErrorIncident` / `ErrorFeedback` and record coverage in `docs/debug/DEBUG_ERROR_FEEDBACK.md`.

## Prerequisites

- macOS with Xcode (Release builds target macOS 11.0 with Xcode 16.4; on newer local Xcodes such as Xcode 27 that drop SDK deployment target 11.0, pass `LOCAL_DEPLOYMENT_TARGET=12.0` / `MACOSX_DEPLOYMENT_TARGET=12.0` temporarily on CLI without changing `project.yml`).
- `xcodegen` (`brew install xcodegen`)
- Node.js `^20.19.0 || >=22.12.0` (Vite 7 engine requirement; CI uses Node.js 24)
- `uv` (`brew install uv`) with unified Python `3.14` (pinned in `.python-version`; run `uv python install --managed-python 3.14`)

## Web Renderer (`web-renderer/`)

The renderer is a strict TypeScript + Vite 7 project (`web-renderer/src/`) compiled into code-split ES modules, CSS, fonts, and WASM assets under `web-renderer/dist/` (served at runtime via `flux-renderer://bundle/index.html`).

```bash
node -v                 # Must satisfy ^20.19.0 || >=22.12.0 (CI uses Node 24)
cd web-renderer
npm ci                  # Install locked dependencies (note: Make tracks freshness via node_modules/.dependencies-installed)
npm run typecheck       # Strict TypeScript check (tsc --noEmit)
npm test                # Jest unit test suite
npm run build           # Typecheck + production Vite build -> dist/
```

Note: `Makefile` tracks renderer dependency installation via `web-renderer/node_modules/.dependencies-installed` against `package.json` and `package-lock.json`. If you plan to run `make app` or `make generate` offline after a direct `npm ci`, either let `make build_renderer` perform the install or run `touch web-renderer/node_modules/.dependencies-installed` once `npm ci` succeeds so Make does not schedule a second `npm ci`.

Verify bundle asset closure (non-UI, works without window focus) and real macOS WebKit rendering from the repository root:

```bash
# Non-UI asset closure check (safe when interactive focus is unavailable):
python3 scripts/issue64/asset-closure.py

# Local WebKit verification (requires interactive focus on a secondary display so it does not
# interrupt the primary desktop; `ci-foreground` is reserved for CI in `.github/workflows/ci.yml`):
FLUX_TEST_WINDOW_POLICY=secondary-foreground ./scripts/test-renderer-webkit.sh
```

## Native macOS App & Quick Look Extension

`FluxMarkdown.xcodeproj` is generated from `project.yml` and is gitignored.

```bash
make generate                                         # Build web-renderer + run xcodegen
make app                                              # Build Release app for current host arch
LOCAL_DEPLOYMENT_TARGET=12.0 make app                 # Local override on Xcode 27+
LOCAL_DEPLOYMENT_TARGET=12.0 make test                # Run Jest + XCTest (excluding benchmarks)
make clean                                            # Clean Xcode build products safely
```

### Standalone & CI Verification Scripts

```bash
bash scripts/check-links.sh                           # Internal Markdown link check
node --test scripts/tests/feishu-notify.test.cjs scripts/tests/feishu-upstream-watch.test.cjs scripts/tests/workflow-security.test.cjs
node go/check.cjs
uv run --python 3.14 --no-project python scripts/tests/appcast-generation.test.py
uv run --python 3.14 --no-project python scripts/tests/release-publication.test.py
uv run --python 3.14 --no-project python scripts/tests/macports-export.test.py
uv run --python 3.14 --no-project python scripts/tests/quicklook-session.test.py
uv run --python 3.14 --no-project python scripts/tests/update-diagnostics.test.py
uv run --python 3.14 --no-project python Tests/scripts/test-vendor-installer.py
bash scripts/test-install-signing.sh
bash scripts/test-feedback-follow-up.sh
bash scripts/test-recent-document-history.sh
```

## Benchmarks

See [`docs/performance/PERFORMANCE.md`](../performance/PERFORMANCE.md) and `benchmark/`:

- Layer 1 (Playwright over local HTTP server): requires a built `web-renderer/dist/`, separate benchmark dependencies (`npm --prefix benchmark/js-bench ci`), and Playwright's headless Chromium browser (e.g. `npx --prefix benchmark/js-bench playwright install chromium` if not already present), then run `node benchmark/js-bench/bench.mjs` (note: `bash benchmark/run-all.sh` handles benchmark dependency installation separately).
- Layer 2 (Real `WKWebView` via XCTest): `xcodebuild test ... -only-testing:MarkdownTests/RenderBenchmarkTests`
- Layer 3 (Quick Look thumbnail wall-clock): `bash benchmark/ql-bench/ql-bench.sh`
- Real WebKit 2 MiB progressive-load comparison: `python3 benchmark/quicklook-load/compare.py --renderer current web-renderer/dist`
