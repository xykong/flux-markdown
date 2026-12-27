# Images: Support, Behavior, and Internals

This document consolidates historical docs about image handling in FluxMarkdown.

Archived originals are kept under `docs/history/images/`.

---

## 1. What is supported

FluxMarkdown primarily supports local images by **reading image files in Swift** and converting them into **Base64 data URLs** passed to the renderer.

### Supported image sources

| Type | Example | Status | Notes |
|---|---|---:|---|
| Relative path (same folder) | `./image.png` | ✅ | Read by Swift, injected as Base64 |
| Relative path (subfolder) | `./images/logo.png` | ✅ | Read by Swift, injected as Base64 |
| Relative path (parent folder) | `../image.png` | ✅ | Read by Swift, injected as Base64 |
| Absolute filesystem path | `/Users/Shared/image.png` | ✅* | Depends on sandbox entitlements |
| `file://` URL | `file:///Users/Shared/image.png` | ✅* | Normalized and treated as a file path |
| Network image (HTTPS) | `https://example.com/img.png` | ✅ | Loaded by WebView |
| Network image (HTTP) | `http://example.com/img.png` | ⚠️ | May be blocked by WebKit security policy |
| Base64 data URL | `data:image/png;base64,...` | ✅ | Extra handling for markdown-it validation / WKWebView |
| Raw HTML image | `<img src="../assets/logo.png" width="160">` | ✅ | Preserves HTML presentation attributes and uses the same local-image pipeline |

\* Absolute paths are constrained by sandbox rules (see “Security & Entitlements”).

---

## 2. Rendering approach (high-level)

1. **Swift** extracts rendered-image references from Markdown image syntax and raw HTML `<img src>` elements.
2. **Swift** attempts to read local image files and builds a map: `originalPath -> data:image/<type>;base64,...`.
3. **Swift** authorizes each exact local image reference for the `local-md://` fallback; this allows an explicit parent-directory image without granting access to the parent directory itself.
4. **Swift** calls the renderer with Markdown text + image map.
5. **Renderer (TS)** replaces image `src` for both Markdown-generated and raw HTML images.
6. Images that exceed the inline size limits fall back to `local-md://` and must match the document's explicit file allowlist.

---

## 3. Behavior / UX when something fails

The project documents three visible outcomes:

1. ✅ Image shows normally
2. ⚠️ A “placeholder” UI appears only after a local image emits a real load error
3. 🚫 Browser broken-image icon appears for unsupported path types (or blocked loads)

Details are preserved in `docs/history/images/IMAGE_DISPLAY_BEHAVIOR.md`.

---

## 4. Base64 images: current pipeline vs. historical workarounds

### Current implementation

1. **Custom renderer URL scheme loading (`flux-renderer://`)**: All three document entry points — Host App (`Sources/Markdown/MarkdownWebView.swift`), Quick Look (`Sources/MarkdownPreview/PreviewViewController.swift`), and CLI PDF export (`Sources/Markdown/CLIExporter.swift`) — register `RendererBundleSchemeHandler` (`Sources/Shared/RendererBundleSchemeHandler.swift`) and load `RendererBundleSchemeHandler.rendererURL()` via `webView.load(URLRequest(url: ...))`.
2. **markdown-it `validateLink` allowlist (`web-renderer/src/index.ts`)**: `markdown-it`'s default `validateLink` rejects some `data:` URLs (notably `data:image/svg+xml;base64,...` containing `+`). The renderer overrides `instance.validateLink` to allow `data:` and `local-md://` URLs (alongside safe local `file:` URLs and default schemes).
3. **Direct `data:` passthrough (`web-renderer/src/image-source.ts`)**: `resolveImageSource` resolves local image paths against the Swift-injected `imageData` Base64 map or `local-md://` fallback, and returns ordinary `data:` URLs unchanged without rewriting them to `blob:` URLs.

### Historical workarounds (archived)

Earlier prototypes documented under `docs/history/images/` relied on `loadHTMLString(..., baseURL: ...)` in document views and JavaScript `data:` → `blob:` URL conversion to work around older `WKWebView` `file://` restrictions. Those mechanisms are **no longer used** by the document renderer (the only remaining `loadHTMLString` call in Swift is for offscreen diagram rasterization in `Sources/Shared/DiagramRasterizer.swift`).

---

## 5. Security & Entitlements

The Quick Look extension is sandboxed.

Example entitlement:

```xml
<key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
<array>
  <string>/</string>
</array>
```

Release builds use a portable user-home read-only exception for relative local images. It does not grant filesystem-root access or bypass macOS privacy protections. External volumes and locations outside the home directory still depend on the host's access grant; open in the main application when the host cannot supply access.

The Quick Look loader only serves supported image references extracted from the current document, rejects symlinked references, and enforces `32` images, `8 MiB` per image, and `8 MiB` combined (distinct from the Host App's `256` images, `32 MiB` per file, and `256 MiB` combined streaming limits, with inline SVG capped at `8 MiB` raw / `16 MiB` IPC). Debug acceptance must be repeated with Release entitlements. A false security-scope activation return is not a substitute for checking the actual read result.

Failures are logged by LocalResources with operation, reason, error domain and code, without document paths. Quick Look retains up to `2 MiB` (`2,097,152` bytes) for Markdown and `500 KiB` (`512,000` bytes) for TSV (each plus 1 probe byte for truncation detection); a native notice explains truncation even if the Markdown ends inside a fenced block or data URI.

---

## 6. How to test

### Manual test fixtures

- Main fixture: `Tests/fixtures/images-test.md`
- Supporting assets: `Tests/fixtures/images/`, `Tests/fixtures/test-image.png`, etc.

### Useful logs

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```
