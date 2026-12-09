## Context
FluxMarkdown v1.64 operates across three `WKWebView` hosts (Host App, QuickLook Extension, CLI PDF Exporter) plus an embedded XPC service (`SearchLauncher`) and a bundled Vite/TypeScript renderer (`web-renderer/`). Product minimum remains macOS 11.0 (Safari 14 WebKit).

## Goals / Non-Goals
- **Goals**:
  - Cut eager startup JS+CSS payload by >50% without reducing any rendering feature.
  - Eliminate unused Typst WASM/OTF duplication (~30 MiB) from QuickLook `.appex`.
  - Guarantee main-thread safety for PDF printing and off-main-thread I/O for telemetry and file monitoring.
  - Enforce feature parity across Host App, QuickLook, and CLI (`.mmd`, settings toggles, dark Source View, math export readiness).
  - Preserve Vega remote sample datasets with honest privacy disclosure, preserve multi-page A4 PDF pagination, and preserve Mermaid KaTeX label rendering.
- **Non-Goals**:
  - Rewriting the hybrid Swift + WKWebView architecture or adopting React/Vue.
  - Raising the product minimum deployment target above macOS 11.0.
  - Blocking legitimate `../` parent-directory local image references or remote Vega sample URLs.

## Decisions
- **Vite chunking**: Replace static `mermaid: ['mermaid']` object entry in `manualChunks` with a function that isolates Mermaid without capturing shared `dompurify`/entry helpers.
- **QuickLook bundle slimming**: Strip `typst_ts_*_bg-*.wasm` and `NewCM*.otf` in a `MarkdownPreview` post-copy build phase while keeping `FluxMarkdown.app` intact and validating asset closure for both targets.
- **PDF export**: Retain `NSPrintOperation` for multi-page A4 `@media print` fidelity and run it on the main thread rather than `DispatchQueue.global()`.
- **XPC verification**: Authenticate callers via `auditToken` (`kSecGuestAttributeAudit`) with signing verification that supports both Developer ID and ad-hoc (`-`) builds.
- **Appcast retention**: Default `scripts/write-appcast-item.py` to retain the latest 15 versions so Sparkle checks download ~80% less XML while preserving ~2 months of combined release notes.
