# Debug Record: Disk Reload Image Refresh Bug & Reveal in Finder

**Date:** 2026-12-22
**Observed Version:** `FluxMarkdown 1.66.973` (Host App PID 812)

## 1. Initial Symptom & Forensic Evidence

User reported that opening `uxhappy-vnext-phase1-engineering-design.md` showed broken illustrations with errors, and asked whether the issue was in the document or in FluxMarkdown.

### Automated Log & Filesystem Evidence

1. **Filesystem timestamps (`stat`)**:
   - `uxhappy_vnext_v4_img01_landscape.png`: `btime = 2026-12-21 23:44:51`, `mtime = 23:46:25` (valid 3200×1800 PNG, 758,560 bytes)
   - `uxhappy-vnext-phase1-engineering-design.md`: `mtime = 2026-12-21 23:45:00`
   - `uxhappy_vnext_v4_img02_ownership.png`: `btime = 2026-12-21 23:45:32`, `mtime = 23:46:30` (valid 3200×1800 PNG, 846,930 bytes)
   - `uxhappy_vnext_v4_img03_prd_json.png`: `btime = 2026-12-21 23:45:34`, `mtime = 23:46:31` (valid 3200×1800 PNG, 984,249 bytes)
   - `uxhappy_vnext_v4_img04_aw_loop.png`: `btime = 2026-12-21 23:45:35`, `mtime = 23:46:33` (valid 3200×1800 PNG, 687,284 bytes)
   - Combined image size: 3,277,023 bytes (~3.13 MiB, below the 8 MiB document budget).

2. **macOS Unified Logs (`com.markdownquicklook.app`) & `error-incidents.json`**:
   - At `23:45:00.325`–`23:45:00.607`: Host App auto-reloaded the `.md` right when it was written (32–35s before `img02`–`img04` existed). `LocalResources` logged 3× `missing-file (NSCocoaErrorDomain code=260)`, `LocalSchemeHandler` rejected those 3 URLs as not in `allowedFileURLs`, and `ErrorFeedback` froze incident `179961E8-C1BC-491E-A5FC-30AB6C880E07` (`images`, `resourceUnavailable`).
   - At `00:10:09.760`, `00:10:11.009`, `00:10:11.759` (24+ minutes after all 4 PNGs were complete on disk), the user pressed Manual Reload (`⌘R`) **3 times**.
   - **Zero** `renderer started` events occurred after `23:45:00.344`, and zero `LocalSchemeHandler` requests fired at `00:10:09`–`00:10:11`.

3. **Real WKWebView Verification (`probe_doc`)**:
   - Rendering `uxhappy-vnext-phase1-engineering-design.md` fresh against both repo `web-renderer/dist` and installed `/Applications/FluxMarkdown.app/Contents/Resources/dist` (v1.66.973) loaded all 4 PNGs (`3200×1800`, `failedClass: false`) and rendered all 12 Mermaid diagrams to SVG with zero errors.
   - Note on document paths: the document references images with absolute paths (`/Users/.../*.png`). The Host App allows absolute image paths inside the document's own folder (`fileURL.deletingLastPathComponent()`), whereas the Quick Look extension intentionally restricts previews to document-relative paths.

## 2. Root Cause (Host App Reload Bug)

In `Sources/Markdown/MarkdownWebView.swift`:

- `handleReloadFile()` calls `reloadFromDisk(url: url, force: true)`.
- `reloadFromDisk(...)` reads the `.md` file from disk and calls `executeRender(...)` without passing `forceFullRender: true`.
- `executeRender(...)` computes `onlyThemeChanged` solely by comparing the Markdown text (`content == lastRenderedContent`), `fileURL`, `features`, and `.preview` mode.
- When the Markdown text itself has not changed since the last render — even though referenced local images were created, replaced, or restored on disk — `onlyThemeChanged` evaluates to `true`.
- `executeRender(...)` takes the `FAST PATH: only theme changed`, calling only `window.updateTheme(...)`, skipping:
  - `LocalSchemeHandler.allowedFileURLs` recomputation and byte-budget reset
  - inline SVG `imageData` recollection
  - `renderVersion.next()` cache-busting (`?v=N`)
  - clearing stale `IncidentNotice` overlays and calling `window.renderMarkdown(...)`
- Meanwhile `reloadFromDisk` still calls `completion?(true)`, displaying a misleading `"Document reloaded"` toast while keeping broken images on screen.

## 3. Fix Design: Explicit Full Render on Disk Reload

- Extract the render-mode decision into `RenderExecutionPolicy.shouldUseThemeOnlyFastPath(...)` in `Sources/Shared/RenderFeatureConfiguration.swift` with an explicit `forceFullRender: Bool` parameter.
- `MarkdownWebView.Coordinator.executeRender(...)` accepts `forceFullRender: Bool = false`:
  - SwiftUI `updateNSView` -> `render(...)` keeps `forceFullRender: false` so theme toggles and unrelated SwiftUI state updates still use the fast path without DOM teardown.
  - `reloadFromDisk(...)` (manual `⌘R` / Reload button / File → Reload File / diagram reload / file-monitor write or rename) passes `forceFullRender: true` (and queues in `pendingRender` if `!isWebViewLoaded`), ensuring `LocalSchemeHandler.allowedFileURLs`, SVG `imageData`, `renderVersion`, and the rendered DOM always refresh from disk.
  - When `content == lastRenderedContent`, `options["prevContent"]` remains omitted so manual reload does not produce spurious diff animations.

## 4. Feature Design: Reveal in Finder

Add native "Reveal in Finder" (`在 Finder 中显示`) support across Host App entry points:

1. **Shared Helper (`Sources/Shared/DocumentFinderReveal.swift`)**:
   - Validates `url.isFileURL`.
   - Performs filesystem presence checks off the main thread (`lstat` for the target entry so existing files and symlinks are selectable; `stat` for the parent directory if the file was moved/deleted).
   - Reveals existing targets via `NSWorkspace.shared.activateFileViewerSelecting([url])` on the main thread (works for files inside hidden dot-directories such as `.gemini`).
   - On failure (file missing or unreadable), captures `FailureKind.link` (`reason: .resourceUnavailable` or `.operationFailed`) via shared `ErrorFeedback` without leaking document paths in diagnostics:
     - Missing file with existing parent folder -> primary recovery `"Open Containing Folder"` (opens parent directory in Finder, falling back to copying the path if Finder launch fails).
     - Missing file without existing parent folder or unreadable path -> primary recovery `"Copy Document Path"`.
2. **Entry Points (Host App)**:
   - **File Menu** (`Sources/Markdown/DocumentPathCommands.swift`): `Reveal in Finder` with shortcut `⌥⌘R`, disabled when no saved document window is focused (tracked via `DocumentPathSelection.shared`).
   - **Floating Toolbar** (`Sources/Markdown/MarkdownApp.swift`): `folder` circular toolbar button (`Reveal in Finder (⌥⌘R)`) shown when `file.fileURL?.isFileURL == true`, receiving explicit `preference.currentMode.nsAppearance`.
   - **WebView Context Menu** (`Sources/Markdown/MarkdownWebView.swift` `ResizableWKWebView`): `Reveal in Finder` item right below `Find...` when the WebView has a saved file URL.
3. **Localization**:
   - Reuse existing 6-language `"Reveal in Finder"` translations.
   - Add 6-language translations (`en`, `zh-Hans`, `de`, `fr`, `es`, `ar`) in `Sources/Markdown/*.lproj/Localizable.strings` for `"Reveal in Finder (⌥⌘R)"` and `"Open Containing Folder"`.

## 5. Verification Results

- **TDD Red → Green**:
  - Added failing tests first (`ThemeSwitchRenderModeTests`, `DocumentFinderRevealTests`, `ToolbarButtonHitAreaTests`) and confirmed Red failure before implementation.
  - After implementation:
    - Full `make test LOCAL_DEPLOYMENT_TARGET=12.0`: `web-renderer` strict TypeScript + Jest passed; `MarkdownTests` **593 tests executed, 0 failures** (4 skipped).
    - Targeted re-verification after removing trailing-closure warning in `DocumentFinderReveal.swift`: **64 tests executed, 0 failures** (`DocumentFinderRevealTests` 9/9, `ThemeSwitchRenderModeTests` 12/12, `ToolbarButtonHitAreaTests` 12/12, `DocumentPathClipboardTests` 2/2, `ErrorIncidentTests` 29/29) with zero compiler warnings in touched files.
    - Release build (`make app CONFIGURATION=Release LOCAL_DEPLOYMENT_TARGET=12.0`) succeeded cleanly.
- **Remaining limits**:
  - Local verification used `LOCAL_DEPLOYMENT_TARGET=12.0` on Xcode 27 (macOS 11 product target remains unchanged in `project.yml` for release CI on Xcode 16.4).
  - Installed `/Applications/FluxMarkdown.app` (`v1.66.973`) was intentionally left untouched during verification so the user's running release app was not overwritten by an ad-hoc development build.
