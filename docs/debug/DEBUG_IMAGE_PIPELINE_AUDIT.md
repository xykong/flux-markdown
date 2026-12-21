# First-Principles Audit: Local & Remote Image Rendering Pipeline

**Date:** 2026-12-22
**Scope:** End-to-end audit across Host App (`MarkdownWebView`), Quick Look Extension (`PreviewViewController`), CLI PDF Exporter (`CLIExporter`), HTML Export (`html-export.ts` + `MarkdownWebView.exportHTML`), `MarkdownImageDataCollector`, `LocalSchemeHandler`, and `web-renderer` (`index.ts`, `image-source.ts`, `safe-html.ts`, `index.html`).

## 1. Historical Pattern Across Past Image Issues

Past incidents share a recurring structural pattern:

| Historical Issue / Doc | Failure Mode | Layer |
|---|---|---|
| `#19` (`DEBUG_ISSUE19_CSS_BASE_URL.md`) | `<base href="file://...">` broke bundle stylesheets | Renderer / WebKit |
| `#59` | Release Quick Look lacked `$HOME` read-only entitlement | Sandbox Entitlements |
| `#63` (`DEBUG_ISSUE_63_RELATIVE_IMAGES.md`) | `ALLOWED_URI_REGEXP` had unescaped `-` (`.-:`), stripping bare relative HTML `<img src="a/b.svg">` | DOMPurify Policy |
| `DEBUG_HTML_PARENT_IMAGE_PATHS.md` | Collector missed raw HTML `<img>`; renderer skipped rewriting HTML `<img>`; CSS painted yellow box before error event | Swift/TS Split |
| `#81` (`DEBUG_ISSUE_81_ABSOLUTE_IMAGES.md`) | Host App omitted absolute local paths from per-document allowlist | Collector / Host App |
| `#85` (`4a931ee`) | Quick Look misclassified unreadable images and ran classification on main thread | Quick Look |
| `DEBUG_RELOAD_IMAGES_AND_REVEAL_IN_FINDER.md` | Manual `⌘R` / disk reload hit `onlyThemeChanged` fast path and never rebuilt `allowedFileURLs` | Host App Reload |

## 2. First-Principles Root Cause

An image reference travels through **two independent pipelines** that must agree byte-for-byte:

1. **Swift allowlist & pre-inliner** (`MarkdownImageDataCollector` -> `LocalSchemeHandler` / `options.imageData`)
2. **JavaScript parser, sanitizer, URL resolver, and DOM loader** (`markdown-it` -> `DOMPurify` -> `resolveImageSource` / `<base>` -> `WKURLSchemeHandler`)

Whenever these two halves diverge on syntax parsing, URI percent-encoding, query/fragment handling, MIME allowlists, symlink normalization, or resource budgets, valid images fail silently or with misleading `"Image not found"` placeholders.

## 3. Empirical Audit Findings (Verified Against Real WKWebView)

A 23-case real-WKWebView torture matrix plus full source review confirmed **13 concrete defects** on `master`:

1. **Unencoded `<base href>` & `baseHref` breaks folders with `#`, `?`, or `%`**:
   `web-renderer/src/index.ts` interpolated raw `options.baseUrl` into `file://${baseUrl}/` without percent-encoding `#`, `?`, or `%`. Any document inside a folder like `C# 100% notes/` broke **100%** of relative images.
2. **Query strings & GitHub theme fragments fail allowlisting**:
   `plain.png?raw=true` and `icon.svg#gh-dark-mode-only` failed in `MarkdownImageDataCollector` because `?…` / `#…` were not stripped before extension checking and path resolution.
3. **Literal `#` in filenames (`<screenshot #1.png>`) breaks `new URL(...)`**:
   `markdown-it` leaves `#` unencoded inside `<...>`, so `new URL("screenshot%20#1.png", baseHref)` truncated the path at `#`.
4. **Percent-encoding mismatch causes `options.imageData` cache misses**:
   `markdown-it` percent-encodes Chinese and space filenames (`架构图.svg` -> `%E6%9E%B6%E6%9E%84%E5%9B%BE.svg`, `<my photo.png>` -> `my%20photo.png`), while `imageDataForSource` only looked up raw keys — breaking Host App SVG intrinsic sizing for non-ASCII SVGs and forcing double-work fallback in Quick Look.
5. **`file://` local image URLs fail in both Markdown and HTML**:
   `markdown-it`'s `validateLink` rejected `file://` (rendering raw text), `MarkdownImageDataCollector` rejected `file://` even inside authorized folders, and `canChooseImageFolder` did not tag `file://` images.
6. **Markdown/HTML extraction gaps & false positives in `MarkdownImageDataCollector`**:
   - Fenced code blocks, inline code spans, and HTML comments were not masked before scanning, causing false `UnreadableImageCause` notices and budget consumption.
   - `markdownPattern` failed on CommonMark balanced nested brackets in alt text (`![See [Fig 1]](plain.png)`) and parenthesized titles (`![alt](plain.png (Title))`).
   - Raw HTML `<img src="a&amp;b.png">` did not decode HTML character entities.
   - `<picture><source srcset="...">` and `<img srcset="...">` were neither extracted in Swift nor rewritten in JS (causing GitHub light/dark `<picture>` READMEs to break).
7. **Hardcoded 6-extension allowlist duplicated in 3 places**:
   WebKit natively decodes `avif`, `heic`, `heif`, `bmp`, `ico`, `tif`, `tiff`, `apng`, and `jfif`, yet `MarkdownImageDataCollector`, `LocalSchemeHandler`, and `MarkdownWebView.exportHTML` rejected all of them.
8. **Protocol-relative remote URLs (`//cdn.example.com/a.png`) resolve to `file://`**:
   Because `<base href="file://...">` is set on the document, `//cdn...` became `file://cdn...` instead of `https://cdn...`.
9. **Missing `no-referrer` policy for remote images**:
   Without `<meta name="referrer" content="no-referrer">` and `img.referrerPolicy = 'no-referrer'`, anti-hotlinking CDNs reject unknown `flux-renderer://` referrers.
10. **Host App & CLI inherit Quick Look's tiny 8 MiB / 32-image base64 ceiling**:
    Quick Look base64-inlines images into JS IPC (justifying 32 images / 8 MiB), whereas Host App and CLI stream rasters lazily via `LocalSchemeHandler`. Using `.default` in Host App silently breaks Retina documents with >8 MiB of screenshots or >32 images as `"Image not found"`.
11. **CLI PDF exporter omits `absoluteImageFolders`**:
    `CLIExporter` never passed `[inputURL.deletingLastPathComponent()]`, so `--export-pdf` failed on documents with same-folder absolute image paths that rendered fine in the Host App.
12. **Ancestor-directory symlinks & `LocalSchemeHandler.allowedFileURLs` mismatch**:
    Absolute paths traversing OS/workspace symlinks (e.g. `/tmp/...` -> `/private/tmp/...`) failed strict equality checks even when the image file itself was not a symlink; `LocalSchemeHandler.allowedFileURLs` stored uncanonicalized paths while `isExplicitlyAllowed` resolved symlinks.
13. **Async `error`-listener race, Quick Look main-thread `stat()`, and HTML export encoding**:
    - `prepareRenderedImages` attached `error` listeners after `await renderMathSources` / `await nextTask()`, missing already-failed images (`img.complete && img.naturalWidth === 0`).
    - `PreviewViewController.renderPendingMarkdown` called `referencedLocalImageURLs` synchronously on the main thread.
    - `MarkdownWebView.exportHTML` failed on unencoded spaces/Unicode and non-default image MIME types.

## 4. First-Principles Solution Architecture

1. **Single Media-Type Source of Truth**: Centralize all 14 WebKit-native image extensions/MIME types in `MarkdownImageDataCollector.mimeType(for:)` and consume it from `LocalSchemeHandler` and `MarkdownWebView.exportHTML`.
2. **Unified URI Canonicalization Contract**:
   - TypeScript `web-renderer/src/image-source.ts` owns `filePathToBaseHref`, `splitLocalImageSuffix` (distinguishing `?query`/`#fragment` after an image extension from literal `#`/`?` inside filenames), `imageDataForSource` (matching raw + decoded + suffix-stripped aliases), `resolveImageSource` (including `//` -> `https://` and `file://`), and `rewriteSrcset`.
   - Swift `MarkdownImageDataCollector` implements the identical suffix-splitting rule, masks code fences/inline code/HTML comments before scanning, parses balanced-bracket Markdown images + parenthesized titles + HTML entities + `srcset`, supports `file://` under `absoluteImageFolders`, and resolves ancestor symlinks while preserving file-symlink escape rejection via `lstat`.
3. **Context-Appropriate Budgets**:
   - Keep `Limits.default` (32 images / 8 MiB per image / 8 MiB total) for Quick Look's sandboxed base64 IPC and existing boundary contracts.
   - Add `Limits.hostApp` (256 images / 32 MiB per image / 256 MiB total) for Host App (`MarkdownWebView`) and CLI (`CLIExporter`) on-demand streaming through `LocalSchemeHandler`.
4. **DOM & Export Hardening**:
   - Add `<meta name="referrer" content="no-referrer">` and `img.referrerPolicy = 'no-referrer'` for remote images.
   - Detect already-failed images (`img.complete && img.naturalWidth === 0`) when `prepareRenderedImages` runs after async phases.
   - Move Quick Look `referencedLocalImageURLs` into its existing background `Task.detached`.
   - Align `CLIExporter` (`absoluteImageFolders` + `.hostApp` limits) and `MarkdownWebView.exportHTML` (decoded local-md/file paths, `srcset`, unified MIME map).

## 5. Security & Product Boundaries Preserved

- File-level symlinks pointing outside allowed roots remain strictly rejected (`lstat` check on the target file).
- Unreferenced files remain inaccessible through `LocalSchemeHandler` explicit allowlisting.
- `DOMPurify` `ALLOWED_URI_REGEXP` continues rejecting `javascript:`, `vbscript:`, and arbitrary custom schemes.
- Quick Look retains its deliberate document-relative image policy and `UnreadableImageCause` guidance (PR #85).

## 6. Independent Verification Results

- **Unit & Renderer Suites (`make test LOCAL_DEPLOYMENT_TARGET=12.0`)**:
  - `web-renderer`: `tsc --noEmit` passed; Jest **84/84 suites, 810/810 tests passed** (including new `test/image-pipeline.test.ts`).
  - `MarkdownTests`: **600 tests executed, 0 failures** (4 skipped).
- **Asset Closure**: `python3 scripts/issue64/asset-closure.py` passed (143 manifest entries).
- **Real WKWebView Integration (`scripts/test-renderer-webkit.sh`)**:
  - `image pipeline special paths, query/fragment, picture srcset, and file URLs`: **PASS**
  - `production image count boundaries`, `production image alias and invalid decode partitions`, `local image`, `absolute app PNG and folder recovery`: **all PASS**
  - 23-case real-WKWebView torture matrix: all **21/21** targeted cases flipped to **PASS**; the remaining 2 cases confirm the preserved security boundaries (file-level symlink escape rejection and Quick Look document-relative policy).
- **Real Release CLI End-to-End PDF Proof** (on `uxhappy-vnext-phase1-engineering-design.md`, 1,507 lines, 4 absolute-path Retina PNGs + 12 Mermaid diagrams):
  - Before (`v1.66.973` installed binary): exited `1` (`Error: export rendering failed`).
  - After (newly built `Release` binary): exited `0`, produced a 4.3 MB PDF (`4,490,612` bytes) containing all **4 `/Subtype /Image` XObjects**.
- **Remaining Limits**:
  - Local build/test used `LOCAL_DEPLOYMENT_TARGET=12.0` on Xcode 27 (macOS 11 product target remains unchanged in `project.yml` for release CI on Xcode 16.4).
  - Real Finder Quick Look sandbox end-to-end verification requires installing a signed build; installed `/Applications/FluxMarkdown.app` (`v1.66.973`) was left untouched.
