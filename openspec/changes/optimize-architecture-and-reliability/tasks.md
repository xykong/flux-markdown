## 1. Baseline & Privacy Disclosure
- [x] 1.1 Capture BEFORE baselines and create `docs/debug/DEBUG_ARCHITECTURE_AUDIT_2026-12-09.md`
- [x] 1.2 Document Vega/external resource fetches honestly in `docs/PRIVACY.md`

## 2. Web Renderer Bundle & Math Stack
- [x] 2.1 Fix `vite.config.ts` `manualChunks` so Mermaid is truly lazy and not preloaded in `dist/index.html`
- [x] 2.2 Remove dead `@iktakahiro/markdown-it-katex`, route QuickLook Typst transpilation through MathJax 4, and lazy-load `.woff2`-only KaTeX CSS while keeping Mermaid math label support
- [x] 2.3 Avoid importing `vega-lite` for pure `vega` blocks while preserving remote Vega sample datasets

## 3. Web Renderer Reliability, Strict TS, i18n & Modularization
- [x] 3.1 Fix Follow-file Mermaid controls, Source View diff amber color, HTML export root/RTL attributes, Typst source escaping, and lifecycle cleanup bugs with TDD tests
- [x] 3.2 Fix Safari 14 CSS compatibility (`:has()` replacement, logical property fallbacks, `@media print` selectors, unified dark theme rules)
- [x] 3.3 Fix renderer i18n gaps (`es`, `zh-Hans`, CSS hardcoded strings) and centralize strings
- [x] 3.4 Enable `strict: true` + `skipLibCheck: true`, consolidate `Window` bridge types, remove `@ts-ignore`, and decompose `web-renderer/src/index.ts`

## 4. Native P0/P1 Performance, Security & Error Feedback
- [x] 4.1 Move `NSPrintOperation.run()` to the main thread in `MarkdownWebView` and `CLIExporter`, and align CLI math export readiness
- [x] 4.2 Move `UsageTelemetrySession` 1 Hz state/disk checks off the main thread with in-memory cache and add redirect blocking to `UsageTelemetry`
- [x] 4.3 Reject oversized files in `MarkdownDocument` before loading `regularFileContents` and add incremental Follow tail scanning in `PreviewFileReader`
- [x] 4.4 Fix `MarkdownImageDataCollector` escape regex, remove dead `LocalSchemeHandler.isContained`, fix scheme lock discipline, and switch logged paths to `%{private}@`
- [x] 4.5 Upgrade `SearchLauncher` XPC peer check to `auditToken` (supporting Developer ID and ad-hoc builds)
- [x] 4.6 Wire `WelcomeView` and `AppDelegate.handleURLEvent` failures through `ErrorIncident`/`ErrorFeedback`, remove crash-prone `precondition`, and update `DEBUG_ERROR_FEEDBACK.md`

## 5. Cross-Host Parity, Leaks, Localization & Swift Modularization
- [x] 5.1 Extract shared `WebRendererHost` (`WKProcessPool`, handler list, render options, `.mmd` wrapping, strict navigation policy) across App, QuickLook, and CLI
- [x] 5.2 Fix leaks/crashes/state bugs (`PreviewViewController` cleanup & weak captures & handshake race, `MarkdownWebView` dismantle & seeded file monitor & dark Source View, `WindowAccessor` weak window, `MarkdownApp` per-window `viewMode` & duplicate toasts, `SharedPreferenceStore` mtime caching)
- [x] 5.3 Fix `SettingsView` missing Spanish (`es`), invalid `"diagram"` SF Symbol, accessibility, `WelcomeView` `SettingsWindowManager`, and `MarkdownPreview` localization parity
- [x] 5.4 Modularize oversized Swift files (`PreviewViewController`, `MarkdownWebView`, `ErrorFeedback`, `MarkdownApp`, `SettingsView`, `AppearancePreference`, `WelcomeView`)

## 6. Packaging, Release & Repo Hygiene
- [x] 6.1 Strip unused Typst WASM/OTF from `MarkdownPreview.appex` and verify asset closure for both targets
- [x] 6.2 Fix `Info.plist`, `Makefile`, remove broken `Package.swift`, add `appcast.xml` retention pruning (15 items), guard `generate-appcast.sh`, add `.gitattributes` and untrack `output/`

## 7. CI, Benchmarks, OpenSpec Governance & Docs
- [x] 7.1 Expand `ci.yml` with unexecuted fast tests, improve `MarkdownTests` coverage, fix `label-merged-pr.yml` and externalize `classify-issues.yml` endpoint
- [x] 7.2 Modernize `benchmark/` harnesses and record fresh baseline results
- [x] 7.3 Archive completed/withdrawn OpenSpec changes and synchronize `README*.md`, `AGENTS.md`, `openspec/project.md`, `docs/dev/*`, `docs/user/HELP.md`, and `CHANGELOG.md`

## 8. Independent End-to-End Verification
- [ ] 8.1 Verify Jest, strict `tsc`, real WebKit integration, `MarkdownTests`, real CLI multi-page PDF export, entitlements, asset closure, MacPorts export, script tests, and `openspec validate --strict`
