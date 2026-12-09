# Change: Optimize architecture, performance, cross-host parity, and engineering governance

## Why
Rapid feature expansion through v1.64 introduced startup payload bloat (Mermaid eagerly preloaded via `manualChunks`, eager KaTeX CSS, 2x duplicated 47 MiB renderer bundle with 29.76 MiB Typst WASM unused in QuickLook), main-thread I/O and AppKit thread violations, cross-host divergence across App/QuickLook/CLI, unpatched functional and i18n defects, and governance drift across OpenSpec, CI, benchmarks, and distribution artifacts.

## What Changes
- **Renderer startup & math stack**: Fix Vite `manualChunks` so Mermaid and shared `dompurify` separate cleanly (eliminating eager 816 KiB preload); migrate QuickLook Typst transpilation to MathJax 4; remove dead `@iktakahiro/markdown-it-katex`; lazy-load `.woff2`-only KaTeX CSS while retaining KaTeX for Mermaid math labels.
- **Renderer correctness, strict TS & modularity**: Fix Follow-file Mermaid control loss, Source View diff amber class, HTML export root attributes/RTL, Typst source escaping, Safari 14 CSS compatibility, i18n gaps (`es`, `zh-Hans`, CSS strings), enable `strict: true` TypeScript, and decompose `web-renderer/src/index.ts`.
- **Native performance, security & reliability**: Run PDF `NSPrintOperation` safely on the main thread; move `UsageTelemetrySession` state reads/disk locks off the main thread and block HTTP redirects on telemetry uploads; reject oversized files in `MarkdownDocument` before reading full contents; make Follow-file tail scanning incremental; upgrade `SearchLauncher` XPC verification to `auditToken`; mark logged document paths `%{private}@`; route `WelcomeView` and URL open failures through `ErrorIncident`/`ErrorFeedback`; fix `MarkdownImageDataCollector` escape regex.
- **Cross-host parity & native modularization**: Extract shared `WebRendererHost` options/configuration/preprocessing (`.mmd`, render toggles, strict navigation policy, handler cleanup), fix leaks/crashes (`PreviewViewController`, `MarkdownWebView`, `WindowAccessor`, `MarkdownApp`), add missing Spanish (`es`) in `SettingsView` and fix invalid SF Symbol, align extension localization, and split oversized Swift files.
- **Packaging, CI, benchmarks & specs**: Strip unused Typst WASM/OTF from QuickLook `.appex`; retain latest 15 items in `appcast.xml`; exclude non-build files from MacPorts archives via `.gitattributes` and untrack `output/`; disclose external Vega dataset requests in `docs/PRIVACY.md`; wire unexecuted tests into CI; modernize `benchmark/`; archive completed OpenSpec changes and synchronize documentation.

## Impact
- Affected specs: `renderer-architecture`, `native-host-parity`, `settings-ui`, `release-and-governance`
- Affected code: `web-renderer/`, `Sources/Markdown/`, `Sources/MarkdownPreview/`, `Sources/SearchLauncher/`, `Sources/Shared/`, `project.yml`, `Makefile`, `scripts/`, `benchmark/`, `.github/workflows/`, `docs/`, `openspec/`
