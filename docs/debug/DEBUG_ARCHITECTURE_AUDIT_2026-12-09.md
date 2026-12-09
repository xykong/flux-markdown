# Architecture, Performance & Reliability Audit Remediation (2026-12-09)

Baseline commit: `9d1e903` (`v1.64.942` + boldsymbol math fix).  
Remediation head: `0e222e2` (8 focused commits on `master`).

## 1. Quantitative Comparison (Before vs. After)

| Metric | Before (`9d1e903`) | After (`0e222e2`) | Delta |
|---|---:|---:|---:|
| Eager startup payload (`dist/index.html`) | 1,505,591 B (**1,470.3 KiB**) | 676,419 B (**660.6 KiB**) | **-55.1%** (zero eager `mermaid` / `katex.min.css`) |
| `web-renderer/dist` total | 173 files / 49,328,568 B (**47.04 MiB**) | 150 files / 48,514,371 B (**46.27 MiB**) | **-23 files** (0 legacy `.ttf`/`.woff` fonts) |
| Release `MarkdownPreview.appex` total | **53 MiB** (47 MiB `dist/`) | **23 MiB** (17 MiB `dist/`) | **-56.6% (-30 MiB)** (0 host-only Typst WASM/OTF) |
| Release `FluxMarkdown.app` total | **112 MiB** | **83 MiB** | **-25.9% (-29 MiB)** (retains all 4 host Typst WASM/OTF) |
| `appcast.xml` | 184,330 B / 81 items | 32,543 B / 15 items | **-82.3%** (`1.64.942`..`1.44.761`) |
| `git archive HEAD \| gzip -9` (MacPorts proxy) | 13,910,499 B (**13.27 MiB**) | 2,821,398 B (**2.69 MiB**) | **-79.7%** |
| TypeScript strictness (`web-renderer`) | `noImplicitAny` only; 10 `@ts-ignore` | `strict: true` + `skipLibCheck: true`; **0** `@ts-ignore` (`src/` + `test/`) | Strict TS clean (`tsc --noEmit`: 0 errors) |
| `web-renderer/src/index.ts` size | 1,939 LOC | 1,185 LOC (8 extracted modules) | **-38.9%** |
| Jest suite (`web-renderer`) | 80 suites / 785 tests | **82 suites / 794 tests** | +9 regression tests, 100% pass |
| Real WebKit integration (`test-renderer-webkit.sh`) | 63 cases | **65 / 65 cases** | +2 real WebKit regressions (QuickLook Typst, Mermaid `$$` + RTL export) |
| Native XCTest (`MarkdownTests`) | 513 tests | **534 tests** (4 skipped, 0 failures) | +21 native regressions (incl. weak-ref leaks, real multi-page PDF) |
| OpenSpec governance | 30 active changes / 5 specs | **9 active changes / 25 specs** (35 archived) | **34 / 34** `openspec validate --all --strict` |

## 2. Explicit Scope Decisions & Non-Regression Guardrails

- **Vega / Vega-Lite remote sample data**: Preserved external `https:` dataset loading (e.g., Vega sample URLs) and disclosed honestly in [`docs/PRIVACY.md`](../PRIVACY.md).
- **Relative `../` local images**: Preserved explicit-reference parent-directory image resolution with symlink-escape rejection (per `DEBUG_HTML_PARENT_IMAGE_PATHS.md`), fixed the broken unescape regex (`#"\\([() ])"#`), and removed dead `LocalSchemeHandler.isContained`.
- **PDF export**: Retained `NSPrintOperation` multi-page A4 `@media print` pagination (did NOT regress to single-page `WKWebView.createPDF`), executed safely on the main queue via `NSPrintOperation.runModal(for:delegate:didRun:contextInfo:)` in shared `WebRendererHost.exportPDF`.
- **KaTeX & Mermaid math labels**: Removed dead `@iktakahiro/markdown-it-katex`, routed QuickLook Typst transpilation through MathJax 4, lazy-loaded `.woff2`-only KaTeX CSS only when Mermaid renders `$$`, and kept `katex` available for Mermaid's internal math label support.
- **XPC `auditToken` verification**: Upgraded `SearchLauncher` from `kSecGuestAttributePid` to `kSecGuestAttributeAudit` + optional Team ID match while staying compatible with both Developer ID signed builds and ad-hoc (`-`) local/CI builds.
- **macOS 11 minimum deployment target**: Preserved in `project.yml` (`macOS: "11.0"`). Local verification on Xcode 27.2 used explicit temporary `MACOSX_DEPLOYMENT_TARGET=12.0` / `LOCAL_DEPLOYMENT_TARGET=12.0` command-line overrides without modifying `project.yml`.

## 3. Completed Workstreams & Commit History

- [x] **Epic 1** (`7d15251`): Quantitative BEFORE baselines, honest Vega/external image disclosure in `docs/PRIVACY.md`, and OpenSpec proposal (`openspec/changes/optimize-architecture-and-reliability/`).
- [x] **Epic 2** (`17aaa75`): Fixed `vite.config.ts` `manualChunks` to stop eager `mermaid` preload, stripped legacy `.ttf`/`.woff` KaTeX fonts, lazy-loaded `.woff2`-only KaTeX CSS, migrated QuickLook Typst to MathJax 4, and decoupled `vega-lite` from pure `vega`.
- [x] **Epic 3** (`0518a5f`): Fixed Follow-file Mermaid controls, Source View diff pulse, RTL/theme/O(R) HTML export, Typst escaping, stale `#flux-math-styles`, sticky `currentContext`, Safari 14 `:has()` CSS, Spanish/zh-Hans i18n, hot-path progressive commit perf, enabled `strict: true` TS, and extracted 8 modules from `index.ts`.
- [x] **Epic 4** (`f4d0c35`): Added `WebRendererHost`, `PrivateFileWriter.writeAtomic` (`O_NOFOLLOW`, `0o600`/`0o700`), incremental `PreviewFileReader.readTail(..., previous:)`, `TelemetryRedirectBlocker` + stat-fingerprinted `UsageTelemetry`, `SharedPreferenceStore` nanosecond `stat()` cache, `SearchLauncher` `auditToken` + Team ID check, `MarkdownDocument` pre-read size guard, `MarkdownImageDataCollector` escape regex, `LocalSchemeHandler` lock & `%{private}@` logs, and `ErrorFeedback` routing for `WelcomeView`/`AppDelegate`.
- [x] **Epic 5** (`3d07af2`): Unified `PreviewViewController` on `WebRendererHost`, fixed `WindowAccessor` & `PreviewViewController` leaks/races/IUO crash, fixed per-window `viewMode` & duplicate toolbar toasts, fixed `SettingsView` Spanish/SF Symbol/accessibility/relaunch, fixed `AppUpdaterController` KVO & `LocalizationManager` thread safety, synced all 12 `Localizable.strings`, and modularized oversized Swift files.
- [x] **Epic 6** (`6487d36`): Stripped host-only Typst WASM/OTF from `MarkdownPreview.appex` (-30 MiB), fixed `Info.plist`/`Makefile`, deleted broken `Package.swift`, pruned `appcast.xml` to 15 items with `--max-items`, guarded `generate-appcast.sh`, fixed `update-homebrew-cask.sh` `--cask`, added `.gitattributes` `export-ignore`, and untracked `output/`.
- [x] **Epic 7** (`1cab34b`): Expanded `.github/workflows/ci.yml` with all 9 previously unexecuted fast test scripts + `asset-closure.py`, fixed `label-merged-pr.yml` (`pending-release`) and `classify-issues.yml` (externalized Azure endpoint), modernized `benchmark/` and captured fresh Layer 2 WKWebView benchmarks, archived 22 completed/withdrawn OpenSpec changes, and synchronized all project/user docs and `CHANGELOG.md`.
- [x] **Epic 8** (`0e222e2` + this record): Independent end-to-end verification caught and fixed the `WKPrintingView` synchronous `NSPrintOperation.run()` main-thread spin bug (switched to shared `WebRendererHost.exportPDF` using `runModal(for:delegate:didRun:contextInfo:)` + non-empty file verification + real `PDFKit` regression test) and removed the last stale `// @ts-ignore` in `web-renderer/test/outline.test.ts`.

## 4. Real Defects Caught by Independent Verification (That Unit Tests Alone Missed)

1. **`WKPrintingView` main-thread `NSPrintOperation.run()` infinite spin (7.7 GB RAM)**: Calling synchronous `printOperation.run()` on the main thread compiled and passed unit tests, but the independent real Release CLI `--export-pdf` run hung and ballooned to 7.7 GB RAM (confirmed via `/usr/bin/sample`). Switching to `NSPrintOperation.runModal(for:delegate:didRun:contextInfo:)` reduced export time to < 2s (18 A4 pages, 69 KB, 16,995 vector chars) while also catching `NSPrintOperation`'s quirk of reporting `success=true` on unwritable target directories.
2. **XcodeGen folder copy path (`dist/assets` vs `WebRenderer/assets`)**: Checking the actual built Release `.appex` revealed XcodeGen copies `path: web-renderer/dist, name: WebRenderer, type: folder` to `Contents/Resources/dist/`, not `WebRenderer/`. Adding a fail-loud guard in `project.yml` confirmed the real 30 MiB `.appex` reduction.
3. **Real WebKit `Progressive commit` & `compact feedback hover collision`**: Real WebKit probes caught both a 201ms (>200ms) progressive commit regression (fixed by offset=0 short-circuit + deferred `buildHeadingTree`) and a sticky `currentContext = 'finder'` leak across renders.
4. **Objective-C `NSDocumentController` singleton substitution**: Full-suite ordering exposed `-[NSDocumentController init]` returning `.shared` after `FeedbackFollowUpTests`; decoupled cleanly via `DocumentOpening` in `Sources/Shared/ReadingJourney.swift`.
5. **MacPorts `git archive` + `xcodegen` coupling**: Testing `xcodegen generate` on a real `git archive HEAD` extract proved `Tests/MarkdownTests/` and `benchmark/swift-bench/` must remain in the source archive while docs/artwork/fixtures are excluded via `.gitattributes`.
6. **Stale `// @ts-ignore` in `web-renderer/test/outline.test.ts`**: An independent regex scan across `src/` and `test/` caught 1 remaining directive in tests; removing it verified zero `@ts-ignore` across the entire TypeScript codebase.

## 5. Independent End-to-End Verification Log (2026-12-09)

All checks executed on final code (`0e222e2`):

- **TypeScript strict typecheck + Jest + Vite build + asset closure**:
  - `cd web-renderer && npm run typecheck && npm test -- --runInBand && npm run build && cd .. && python3 scripts/issue64/asset-closure.py`
  - Result: `tsc --noEmit` 0 errors, `82/82` suites (`794/794` tests), `0` `@ts-ignore`, `143` manifest entries verified, `0` legacy `.ttf`/`.woff` fonts.
- **Real WebKit integration**:
  - `FLUX_TEST_WINDOW_POLICY=ci-foreground ./scripts/test-renderer-webkit.sh`
  - Result: **PASS all 65 real WebKit cases** (including QuickLook Typst path, Mermaid `$$` lazy KaTeX + RTL HTML export, TSV 20,000 cells in 170ms, Follow 2 MiB streaming, zoom geometry).
- **Native XCTest suite**:
  - `xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug MACOSX_DEPLOYMENT_TARGET=12.0 -skip-testing:MarkdownTests/RenderBenchmarkTests`
  - Result: **534 executed, 4 skipped, 0 failures** (`** TEST SUCCEEDED **`), including `testWebRendererHostExportPDFProducesMultiPagePDFAndDetectsUnwritablePath` (0.85s) and weak-ref deallocation tests for `WindowAccessor` & `PreviewViewController`.
- **Real Release build, bundle inspection, signing & entitlements**:
  - `LOCAL_DEPLOYMENT_TARGET=12.0 make app CONFIGURATION=Release`
  - `du -sh`: `FluxMarkdown.app` `83M` (`dist/` `47M`, 4 host Typst WASM/OTF retained), `MarkdownPreview.appex` `23M` (`dist/` `17M`, 0 host-only Typst assets).
  - `codesign --verify --strict --deep "$APP_PATH"`: valid on disk, satisfies Designated Requirement.
  - `./scripts/verify-release-entitlements.sh "$APP_PATH"`: PASSED (sandbox & restricted entitlements preserved).
- **Independent real CLI multi-page PDF export (`PDFKit`)**:
  - `"$APP_PATH/Contents/MacOS/FluxMarkdown" --export-pdf "$TMP/input.md" "$TMP/output.pdf"` (LaTeX `$\boldsymbol{\alpha}$`, display integral, Mermaid flowchart, 69 sections)
  - Result: exit `0`, `69K`, **18 A4 pages** (`594x842`), `16,995` extracted vector text characters, title + Section 69 + Mermaid SVG text verified via `PDFKit.PDFDocument`.
- **All CI / standalone script suites, lint, MacPorts dry-run & OpenSpec**:
  - `bash scripts/check-links.sh`: OK
  - `node --test scripts/tests/*.test.cjs`: 15/15 passed
  - `node go/check.cjs`: PASS
  - Python test suites (`appcast-generation`, `release-publication`, `macports-export`, `quicklook-session`, `update-diagnostics`, `test-vendor-installer`): 39/39 passed
  - Bash test suites (`test-install-signing.sh`, `test-feedback-follow-up.sh`, `test-recent-document-history.sh`): all passed
  - `plutil -lint` on 2 `Info.plist` + 12 `Localizable.strings`: 14/14 OK
  - `git archive HEAD` + `mkdir -p web-renderer/dist` + `xcodegen generate`: OK
  - `openspec validate --all --strict --no-interactive`: **34 passed, 0 failed**
- **Fresh Layer 2 WKWebView benchmarks (`benchmark/results/swift-bench-latest.json`)**:
  - Warm `T2` medians: `01-tiny.md` `2ms`, `02-small-gfm.md` `4ms`, `03-medium-code.md` `25ms`, `06-katex.md` `62ms`, `07-mixed.md` `102ms`, `08-typst-math.md` `25ms`, `09-table.tsv` `1ms`.
- **Environment caveat (documented honestly)**:
  - Verified on macOS arm64 with Xcode 27.2 (`MACOSX_DEPLOYMENT_TARGET=12.0` override); `project.yml` remains untouched at `deploymentTarget.macOS: "11.0"` for Xcode 16.4 universal release builds, and Intel (`x86_64`) runtime verification remains to be executed on the Intel device per the repository architecture verification policy.

## 6. Post-Optimization Adversarial Regression Audit & Full GitHub Issues Review (2026-12-10)

Following completion of Epics 1–8 and removal of OpenSpec (`a368aed`), a zero-trust three-track hostile regression audit reviewed the complete diff (`9d1e903..a368aed`), all **54 GitHub Issues** (8 open, 46 closed) and **22 merged PRs**, real `arm64-apple-macos11.0` Swift SDK availability checks, CoreGlyphs SF Symbols availability, live `WKWebView` / `NSXPCConnection` probes, and Node/CSS specificity reproductions.

### Defects Caught & Remediated

| Severity | Issue / Area | Finding | Fix & Verification |
|---|---|---|---|
| **P0** | `#7`, `#18`, `#45`, CI/Release macOS 11.0 | `MarkdownApp.swift:498` used `.focusedSceneValue` (`@available(macOS 12.0, *)`), masked locally by Xcode 27 `MACOSX_DEPLOYMENT_TARGET=12.0` override; fails compilation on CI/Release Xcode 16.4 (`11.0`). | Replaced with macOS 11-compatible key-window `DocumentViewModeSelection` + `DocumentViewModeContext` (`Sources/Shared/DocumentPathSelection.swift`, `MarkdownApp.swift`). Verified via `xcrun swiftc -target arm64-apple-macos11.0 -typecheck` across all 3 targets (`Markdown`, `MarkdownPreview`, `SearchLauncher`) with **0 errors** + unit test `testDocumentViewModeSelectionTracksPerWindowModeIndependently`. |
| **P1** | QuickLook scroll restore | `PreviewViewController.viewWillDisappear` guarded async `scrollY` JS evaluation with `[weak self]`; now that `cleanupWebView()` breaks retain cycles cleanly, `self` could deallocate before IPC reply, silently dropping `setScrollPosition`. | Live WebKit probe confirmed `evaluateJavaScript` still returns `scrollY` after immediate `stopLoading()`/`removeFromSuperview()`; removed `[weak self]` guard and captured `let logger = self.logger` so scroll position persists unconditionally. Also fixed line 392 capture warning and line 1637 IUO unwrap. |
| **P1** | `PR #74`, `PR #76` Follow tail window | `PreviewFileReader.readTail` hardcoded `wasBlank: false` on checkpoint resume (diverging from cold scan when a blank line terminates at exact `offset == cut`) and could match empty `Data()` samples after read error. | Recorded `lastLineWasBlank` in `TailScanCheckpoint`, rejected empty samples, and verified with `testIncrementalTailScanMatchesColdScanWhenBlankLineEndsAtExactCut`. |
| **P1** | Standalone HTML export & Dark GUI PDF | Exported HTML emitted `data-theme="dark"/"default"` while embedded `github-markdown.css` switched `.markdown-body` via `@media (prefers-color-scheme)`, causing cross-theme contrast splits and white-on-white invisible native Typst SVGs; `typst.css` lacked `@media print` filter reset. | Added explicit `[data-theme="dark"] .markdown-body` and `[data-theme="default"] .markdown-body` variable locks in `html-export.ts`, added `@media print` filter reset in `typst.css`, and added light token reset in `print.css`. |
| **P2** | `#36` QuickLook Typst | Migrating QuickLook Typst from KaTeX to MathJax 4 broke `:=` (`\coloneq`), `=:` (`\eqcolon`), `::=` (`\Coloneq`), and `cancel(x)` (`\cancel{x}`). | Enabled MathJax 4 `cancel` package and lightweight `flux-colon-relations` `CommandMap` in `math-identity.ts` (avoiding `mathtools`'s `TagFormat` leak); verified all 4 expressions render SVG in Jest (`audit-epic3-regressions.test.ts`) and CLI PDF. |
| **P2** | Mermaid / Typst error boxes | `.mermaid-error-message` / `.mermaid-error-source` / `.typst-error-source` (`0,1,0`) lost CSS specificity to `.markdown-body pre` (`0,1,1`) in Light Mode. | Scoped rules to `.markdown-body .mermaid-error-*` / `.mermaid-error pre.mermaid-error-*` (and `.typst-error pre.typst-error-*`) in `callouts.css` and `typst.css`. |
| **P2** | `#82`, `#19` Welcome launch race | Removing `WelcomeView`'s 0.25s timer exposed an async race where a document becomes main/key before `WelcomeWindowAccessor` assigns `self.window`, leaving Welcome open behind the document. | Re-check `closeIfAnyDocumentIsOpen()` immediately after `self.window = window` and in `.onAppear`. |
| **P2** | `#54` Dev XPC signing & KVC safety | `scripts/install.sh` re-signed `.appex` ad-hoc without re-signing `FluxMarkdownSearchLauncher.xpc` (breaking Team ID match on Apple Development builds); `auditToken` KVC lacked `responds(to:)` guard and used deprecated `getValue(_:)`. | Re-sign `FluxMarkdownSearchLauncher.xpc` in `scripts/install.sh` before `.appex`; added `responds(to:)` guard and `getValue(&token, size:)` in `Sources/SearchLauncher/main.swift`. |
| **P2** | `#10`, `#18` PDF concurrency & overwrite safety | Concurrent `Cmd+Shift+P` could overlap `runModal` on the same window; direct overwrite of `jobSavingURL` risked truncating an existing PDF on failure. | Added `isExportingPDF` re-entrancy guard in `MarkdownWebView.Coordinator` and sibling `.flux-pdf-*.tmp` atomic staging/replacement in `WebRendererHost.exportPDF`. |
| **Low** | Settings relaunch, cache hygiene, appcast, Makefile, docs | `relaunchApp()` blamed `.renderer`; deleted preference plist kept stale cache; `UsageTelemetry` lacked `meta.exists` check / `deinit`; `appcast.xml` had 67 trailing whitespace lines; `Makefile test:` skipped `check_toolchain`; `TROUBLESHOOTING.md:157` still stated `LSHandlerRank=Owner`. | Added `FailureKind.relaunch` + 6-language localizations across all 12 `.strings` files; cleared cache on missing plist (`testSharedPreferenceStoreClearsCacheWhenFileDeleted`); fixed `UsageTelemetry`, `write-appcast-item.py`/`appcast.xml`, `Makefile`, and `TROUBLESHOOTING.md`. |

### Post-Fix Full Independent Verification (2026-12-10)

- **`arm64-apple-macos11.0` Swift SDK typecheck**: `Markdown`, `MarkdownPreview`, `SearchLauncher` → **0 errors**
- **Web Renderer**: `tsc --noEmit` (0 errors, 0 `@ts-ignore`), Jest **82/82 suites (796/796 tests)**, Vite build + `asset-closure.py` (143 entries OK)
- **Real WebKit integration (`test-renderer-webkit.sh`)**: **65/65 cases PASSED**
- **Native XCTest (`MarkdownTests`)**: **537 executed, 4 skipped, 0 failures**
- **Release build + signing + entitlements + atomic CLI PDF**: `FluxMarkdown.app` (`83M`), `MarkdownPreview.appex` (`23M`), `codesign --verify --strict --deep` & `verify-release-entitlements.sh` PASSED; real CLI `--export-pdf` atomically overwrote a pre-existing file into a 9-page vector PDF (`4,156` chars, `0` leftover `.tmp` files, containing `\boldsymbol{\alpha} \coloneq \cancel{x}` and Mermaid text)
- **All CI scripts & lint**: `check-links.sh`, `test-install-signing.sh`, 15/15 Node tests, `go/check.cjs`, 39/39 Python tests, `test-feedback-follow-up.sh`, `test-recent-document-history.sh`, 14/14 `plutil -lint` PASSED.
- **Remaining manual smoke items before cutting a release**: live installed signed Finder QuickLook → Search handoff (`#54`), interactive GUI `Cmd+Shift+P` across two windows (`#10`/`#18`), clean-machine `.md` QuickLook/default-editor smoke (`#49`/`#58`), and Intel (`x86_64`) verification on Intel hardware.

## 7. Pre-Release 4-Item Live Acceptance & Xcode 16.4 / Intel `x86_64` Verification (`619249b`, 2026-12-10)

All 4 remaining pre-release verification items were executed end-to-end; running Xcode 16.4 CI also caught and fixed a real production PDF bug (`-30872 kPMNoDefaultPrinter`) on printer-less Macs (`619249b`):

1. **Sandboxed Finder QuickLook → `SearchLauncher.xpc` `auditToken` handoff (`#54`) — PASS (ad-hoc shipping signing)**:
   - Real Finder QuickLook preview spawned sandboxed `MarkdownPreview.appex` (`bb73478`, ad-hoc — matching the repository's `release-build.yml` signing mode).
   - Pressing `在 FluxMarkdown 中搜索` in Finder QuickLook launched sandboxed `FluxMarkdownSearchLauncher.xpc`, accepted the peer via `kSecGuestAttributeAudit` (`auditToken`) in 1 ms (`01:22:55.123 → 01:22:55.124`), launched the sibling `FluxMarkdown.app`, opened the document, and exposed the live search input (`在页面中查找`). Unified logs also confirmed `%{private}@` path redaction (`File monitoring started: <private>`).
   - Local unnotarized Apple Development re-signing without removing Gatekeeper provenance was blocked by macOS 27 `syspolicyd` (`Code=-67018`), which is expected for unnotarized non-ad-hoc bundles; shipping builds remain ad-hoc signed.
2. **Interactive Multi-Window GUI `Cmd+Shift+M` & `Cmd+Shift+P` PDF Export (`#7`, `#10`, `#18`) — PASS**:
   - Launched isolated Release `FluxMarkdown.app` (`open -n -g`, leaving user PID `49524` untouched) with multiple document windows open.
   - Verified per-window `DocumentViewModeSelection`: switching `window-beta.md` to Source (`显示预览`, `enabled=true`) kept the second window independently in Preview (`显示源码`, `enabled=true`); invoking `View → Cmd+Shift+M` flipped only the key window.
   - Triggering `File → Export as PDF…` (`Cmd+Shift+P`) opened **exactly 1** Save Panel (`id='save-panel'`, `#18`), preserved the font-size accessory (`24 px`), and atomically exported a **9-page A4 vector PDF** (`594×842`, `42,711 B`, `4,504` extracted chars, title + Section 45 + Mermaid label `RunModalPDF`, `0` leftover `.flux-pdf-*` temp files).
3. **GitHub Repository Variable `AZURE_OPENAI_ENDPOINT` (`#25`) — DONE**:
   - Configured `AZURE_OPENAI_ENDPOINT` via `gh variable set` (`https://animal-east-us2-resource.services.ai.azure.com/api/projects/animal-east-us2/openai/v1/responses`) alongside existing `AZURE_OPENAI_API_KEY` secret and read back via `gh variable list`.
4. **Xcode 16.4 CI, Universal Release Build & Intel `x86_64` Verification (`619249b`) — PASS**:
   - **Real defect caught by Xcode 16.4 CI (`48359354364`)**: `AuditEpic4Tests.testWebRendererHostExportPDFProducesMultiPagePDFAndDetectsUnwritablePath` hit `NSInternalInconsistencyException: PMSessionBeginCGDocumentNoDialog() returned -30872 (kPMNoDefaultPrinter)` on the printer-less GitHub `macos-15` runner. Fixed in `619249b` by attaching an in-memory CorePrinting generic printer (`PMCreateGenericPrinter` + `PMSessionSetCurrentPMPrinter` + `PMSessionSetDestination(..., kPMDestinationFile, kPMDocumentFormatPDF, ...)`) and pre-validating parent directory writability in `WebRendererHost.exportPDF`.
   - **Xcode 16.4 `CI` ([48362511763](https://github.com/xykong/flux-markdown/actions/runs/48362511763))**: **SUCCESS** (`Docs links + renderer tests` + `macOS build + XCTest` on `macos-15` Xcode 16.4, `macOS 11.0`, zero printers).
   - **Xcode 16.4 Universal `Release build` ([48362515852](https://github.com/xykong/flux-markdown/actions/runs/48362515852))**: **SUCCESS** (`FluxMarkdown.app.zip` `30M`, SHA256 `bccfb0a02b4e082ee39b069ba23ce6b80274996af8e795b709ced1694e696ba1`). Verified extracted `FluxMarkdown.app` (`84M`), slimmed `MarkdownPreview.appex` (`23M`, `dist/` `17M`, `0` host-only Typst WASM/OTF), `arm64 + x86_64` with `minos 11.0` on all 3 binaries (`FluxMarkdown`, `MarkdownPreview`, `FluxMarkdownSearchLauncher`), strict deep `codesign`, and `verify-release-entitlements.sh`.
   - **Intel `he-macpro` (`x86_64`, macOS 26.7.3)**: Verified matching SHA256, strict deep `codesign`, native `x86_64` CLI `--export-pdf` atomic overwrite (**5-page A4 PDF**, `38K`, `5,325` vector chars, `0` `.tmp` leftovers, containing headings, Section 1–45, and Mermaid `Universal619249b`), and native `x86_64` `WKWebView` probe directly loading the slimmed `MarkdownPreview.appex/Contents/Resources/dist/` (`typstOk: 1`, `mermaidOk: 1`, `mathOk: 1`, `exportDarkLocked: 1`). Cleaned all remote & local staging directories.
