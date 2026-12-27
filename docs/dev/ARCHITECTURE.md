# FluxMarkdown Architecture & Design

## 1. Overview

**FluxMarkdown** is a macOS native Markdown viewer and Finder Quick Look extension built on a hybrid **Swift (AppKit + SwiftUI) + TypeScript (`WKWebView`)** architecture. It runs offline with bundled renderer assets across macOS 11+ (`arm64` + `x86_64` Universal binaries).

## 2. Process & Target Topology

| Target | Bundle / Product | Sandbox | Responsibility |
|--------|------------------|---------|----------------|
| **Markdown** | `FluxMarkdown.app` | Unsandboxed host app | Document viewer (`DocumentGroup`), Welcome window, Settings, Sparkle auto-updater (`2.9.3`), HTML/PDF export, CLI `--export-pdf`, native Typst WASM rendering, feedback & attachment upload UI |
| **MarkdownPreview** | `MarkdownPreview.appex` | App Sandbox (`user-selected.read-only`, home-relative read for local images, Telemetry dir read-write) | Finder Spacebar & Column-View Quick Look preview (`QLPreviewingController`), Follow Changes tail streaming, Selection Copy, compact/expanded adaptive chrome |
| **SearchLauncher** | `FluxMarkdownSearchLauncher.xpc` | App Sandbox + restricted entitlements | Audit-token (`kSecGuestAttributeAudit` + Team ID) authenticated XPC broker for Quick Look → Host App handoffs (Cmd+F search, Open in FluxMarkdown, feedback transfer, GitHub star handoff, telemetry flush) |

```mermaid
graph TD
    Finder[macOS Finder / Quick Look] --> QL[MarkdownPreview.appex]
    QL -->|XPC auditToken| XPC[FluxMarkdownSearchLauncher.xpc]
    XPC -->|URL scheme / NSWorkspace| App[FluxMarkdown.app]

    subgraph "Shared Native Core (Sources/Shared)"
      WRH[WebRendererHost]
      RBS[RendererBundleSchemeHandler flux-renderer://]
      LSH[LocalSchemeHandler local-md://]
      BFR[BoundedFileReader & PrivateFileWriter]
      SPS[SharedPreferenceStore]
      EF[ErrorFeedback / ErrorIncident]
    end

    App --> WRH
    QL --> WRH
    App --> WK1[WKWebView - Host App]
    QL --> WK2[WKWebView - Quick Look]

    subgraph "Web Renderer (web-renderer/src -> dist/)"
      Core[index.ts + markdown-it + highlight.js]
      Math[math-engine.ts - MathJax 4 SVG]
      Mermaid[diagram-engines.ts - Lazy Mermaid + KaTeX woff2]
      Vega[diagram-engines.ts - Lazy Vega / Vega-Lite / Graphviz]
      Typst[typst-renderer.ts -> typst-native.ts WASM in App / MathJax transpile in QL]
    end

    WK1 -->|flux-renderer://| Core
    WK2 -->|flux-renderer://| Core
    Core -.dynamic import.-> Math
    Core -.dynamic import.-> Mermaid
    Core -.dynamic import.-> Vega
    Core -.dynamic import.-> Typst
```

## 3. Core Architectural Invariants

1. **Custom Scheme Asset Isolation**:
   - Bundled renderer HTML/JS/CSS/WASM/fonts are served via `RendererBundleSchemeHandler` (`flux-renderer://bundle/index.html`) with strict path containment.
   - Local document images are served via `LocalSchemeHandler` (`local-md://`) using an explicit per-document allowlist (`MarkdownImageDataCollector.referencedLocalImageURLs`), rejecting symlinks and enforcing separate byte budgets: **Quick Look** (`32` images, `8 MiB` per file, `8 MiB` total) and **Host App** (`256` images, `32 MiB` per file, `256 MiB` total; inline SVG capped at `8 MiB` raw / `16 MiB` IPC).
   - Non-link main-frame navigations are restricted via `WebRendererHost.allowsNonLinkNavigation` to `flux-renderer://` and `about:blank`.

2. **Code-Split Lazy Web Renderer (`web-renderer/`)**:
   - Strict TypeScript (`"strict": true`) built with Vite 7 into ES module chunks.
   - Eager startup payload contains only `index.html`, `main.js`, `main.css`, and a dependency-free `renderer-compat` helper (~656 KiB total).
   - Heavy engines load strictly on demand: **MathJax 4** (TeX & MathML → SVG), **Mermaid 11** (plus `.woff2`-only KaTeX CSS only when a diagram contains `$$`), **Vega** / **Vega-Lite** (loaded separately), **Graphviz** (`@viz-js/viz`), and **Typst** (`typst-native.ts` WASM in Host App; MathJax 4 SVG transpilation in Quick Look).
   - A `MarkdownPreview` post-build script strips the ~30 MiB host-only Typst WASM binaries and `NewCM*.otf` fonts from `MarkdownPreview.appex`, keeping the full Typst toolchain in `FluxMarkdown.app`.

3. **Cross-Host Parity (`WebRendererHost`)**:
   - `Sources/Shared/WebRendererHost.swift` centralizes `WKProcessPool` sharing, script message handler registration/teardown (`appMessageHandlers` / `quickLookMessageHandlers`), rendering preference serialization, `.mmd` wrapping, appearance resolution, and navigation policy across Host App, Quick Look Extension, and CLI PDF Exporter.

4. **Bounded I/O, Incremental Follow, and Atomic Private Writes**:
   - `BoundedFileReader` and `PreviewFileReader` cap retained reads (`32 MiB` Host App / `2 MiB` (`2,097,152` bytes) Quick Look Markdown / `500 KiB` (`512,000` bytes) Quick Look TSV, each plus 1 probe byte for truncation detection) and support `O(delta)` incremental tail checkpointing (`TailScanCheckpoint`) during Quick Look Follow Changes polling.
   - `SharedPreferenceStore` uses nanosecond `stat()` fingerprinting (`dev`, `ino`, `size`, `mtime`, `ctime`) instead of unconditional plist reparsing.
   - `PrivateFileWriter.writeAtomic` writes telemetry, diagnostics, incident history, and attachment jobs atomically with `O_NOFOLLOW` and `0o600` permissions inside `0o700` directories.

5. **Contextual Error Guidance & Privacy**:
   - All app-owned errors route through `ErrorIncident` / `ErrorFeedback` (`Sources/Shared/ErrorFeedback.swift`, `IncidentNoticeView.swift`, `IncidentReportWindow.swift`) and the renderer's validated `errorFeedback` bridge.
   - Privacy disclosures — including pseudonymous usage telemetry, private-by-default feedback attachments, and document-initiated HTTPS requests for external images and Vega sample datasets — live in [`docs/PRIVACY.md`](../PRIVACY.md).

## 4. Build & Distribution

- **Xcode Project**: Generated ephemerally from `project.yml` via `xcodegen` (`make generate`). Never edit or commit `FluxMarkdown.xcodeproj`.
- **Distribution Tracks**: Ad-hoc signed DMG + Sparkle (`appcast.xml`, retaining the latest 15 releases; see the version-specific release record such as [`docs/release/RELEASE_1.66.973.md`](../release/RELEASE_1.66.973.md) for current signing and notarization evidence), Homebrew tap cask (`xykong/tap/flux-markdown`), official Homebrew cask draft, and Sparkle-free MacPorts source tarballs (`.gitattributes` excludes research/debug/media/CI assets from `git archive`).
