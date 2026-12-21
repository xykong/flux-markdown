# Codex Astra Max 6.3 Full-Codebase Review & Remediation Tracker (2026-12-22)

**Baseline commit:** `6a39c4fa865885fe0ed4d8acc0c2fd0f31edbbff` (`master`)
**Reviewer model:** OpenAI Codex `gpt-6.3-astra` (`effort=max`), 4 independent read-only slices covering 100% of tracked repository code.

## Round 1 Findings Summary

| Slice | Scope | P0 | P1 | P2 | P3 | Total |
|---|---|---:|---:|---:|---:|---:|
| Slice 1 | Host App (`Sources/Markdown/**`), CLI Exporter, Shared App Core | 0 | 7 | 36 | 8 | 51 |
| Slice 2 | Quick Look (`Sources/MarkdownPreview/**`), `SearchLauncher`, `ShortcutProbe`, Shared Security/Image/Feedback/Telemetry | 0 | 10 | 25 | 4 | 39 |
| Slice 3 | Web Renderer (`web-renderer/src/**`, `index.html`, `vite.config.ts`, `styles/*.css`) | 0 | 6 | 34 | 7 (+1 local) | 47 (+1) |
| Slice 4 | Build Config, Packaging/Release Scripts, CI Workflows, Test Architecture, Recent 4 Commits | 0 | 12 | 23 | 8 | 43 |
| **Raw Total** | (includes cross-slice corroborations) | **0** | **35** | **118** | **27 (+1)** | **180 (+1)** |

## Cross-Slice Deduplication & Wave Plan

Every verified finding across all 4 slices is mapped to a self-contained remediation wave with TDD coverage and a Conventional Commit.

### Wave 1 — Shared File Security, Image Collector, Local Scheme Handler & Bounded File Reader
- **S2-I1 / S1-E05 (P1/P2)**: Descriptor-safe `openat`/`O_NOFOLLOW` + `fstat` + file identity (`st_dev`/`st_ino`) validation across `BoundedFileReader`, `MarkdownImageDataCollector`, `LocalSchemeHandler`, and `FeedbackReproduction`.
- **S2-I2 / S4-T01 (P1)**: Linear-time single-pass image scanner with bracket stack, block-aware code/comment state, candidate length guard, cached parse result, and cancellation checks.
- **S2-I3 / S4-T02 (P1)**: Separate streaming, inline, and serialized IPC byte budgets; deduplicated payload storage with alias mapping; enforce remaining aggregate budget during reads and check actual bytes read.
- **S2-I4 / S4-T04 (P2)**: Pre-validated immutable resource map in `LocalSchemeHandler`; move filesystem checks and accounting off main thread; cancel/skip stale queued reads; immediate generation bump & revocation on document switch.
- **S2-I5 / S2-I6 / S4-T06 (P2)**: Block-boundary inline code masking, blockquote-terminated fences, lexical comment/fence ordering, indented code block recognition; exact HTML attribute tokenization (`src` vs `data-src`, quoted `>`); single-pass standards-compatible entity decoding in both Markdown and HTML paths.
- **S2-I7 / S4-T07 (P2)**: WHATWG HTML `srcset` parsing algorithm in Swift (commas inside URLs, descriptorless `data:` followed by local candidates, ASCII whitespace).
- **S2-I8 (P3)**: Consistent mixed-percent normalization before single percent-decoding.
- **S2-Q5, Q6, Q7, Q8, Q10 (P2/P3)**: `BoundedFileReader` checkpoint validation (invalidate same-size edits / validate full skipped prefix), UTF-16/UTF-32 exact line-boundary & real line count, legacy tail encoding propagation & boundary recovery, UTF-8 fast-path binary NUL guard + lead-specific partial-UTF-8 validation, raw `.mmd` in snapshot (preview-only wrapping).

### Wave 2 — Web Renderer: Core Lifecycle, Security, Export & Image Pipeline
- **S3-W01 (P1)**: Prevent `<picture>` > `<source>` failure reload loop by keeping `<img>` attached to `<picture>` and placing feedback controls outside `<picture>` and anchors.
- **S3-W02 / S1-E02 (P1)**: Clean static source-view HTML/print export from current generation's raw text; remove deleted diff rows after animation completion and immediately under `prefers-reduced-motion`.
- **S3-W03 (P1)**: Structured image export slots/descriptors so standalone HTML never exposes machine paths or rewrites non-image text/links.
- **S3-W04 / S1-E06 (P1)**: Explicit per-generation render state (`pending` / `completed` / `failed` / `invalidated`); `export-readiness` requires committed success and connected root.
- **S3-W05 / S2-B1 (P1)**: Strip raw hrefs and parser excerpts from renderer JS logs.
- **S3-W06 (P1)**: Separate pending vs committed generation for error-feedback attribution; invalidate old controls immediately on new render.
- **S3-W07 (P2)**: Handle empty/whitespace/comment-only progressive rendering without throwing.
- **S3-W08 (P2)**: Safe own-property/Map lookup for Highlight.js language aliases (`constructor`, etc.) inside fallback `try/catch`.
- **S3-W09 / S4-T07 (P2)**: WHATWG `srcset` parsing + DOMPurify-safe per-candidate URL/descriptor validation supporting `data:`-first lists.
- **S3-W10 / S4-T08 (P2)**: Run early failure check and folder-recovery provenance on `srcset`-only and `<picture>` images.
- **S3-W11 (P2)**: Keep image feedback/recovery controls outside `<a>` and exempt from document link-click capture.
- **S3-W12 (P2)**: Validate `file:` URL authority (`""` or `localhost` only) before converting to `local-md:`.
- **S3-W13 (P2)**: Promote `loading="lazy"` images to `eager` during export readiness preparation and restore afterward.
- **S3-W14 (P2)**: Inline bundled KaTeX WOFF2 font faces for standalone HTML exports containing Mermaid math.
- **S3-W15 (P2)**: Emit `no-referrer` and static-document CSP `<meta>` tags in standalone HTML export.
- **S3-W33 (P2)**: Preserve SVG `#view` fragment identifiers across cache-busting, normalization, and export.
- **S3-W34 (P2)**: Separate SVG export capability from zoom readiness; disable/guide unavailable copy/save instead of sending empty SVG.

### Wave 3 — Web Renderer: Compatibility, State, Search, Accessibility & Styling
- **S3-W16 (P2)**: Supply `structuredClone` fallback before dynamic imports for Safari 14–15.3; isolate plain Vega from Vega-Lite loading.
- **S3-W17 (P2)**: Follow incremental append detects cross-block unresolved openers (`$$`, typography) and falls back to full parse when prefix context changes.
- **S3-W18 (P2)**: Follow incremental updates track image/SVG resource revisions and refresh changed/recovered assets.
- **S3-W19 (P2)**: Freeze paused Follow anchor across in-flight commit and ignore synthetic post-replacement scroll until restored.
- **S3-W20 (P2)**: Synchronize `currentZoomLevel` and pinch base on zoom restore and history navigation.
- **S3-W21 (P2)**: Generation checks in all Vega/Graphviz rejection/completion paths and selection-safe block replacement.
- **S3-W22 (P2)**: Linear-time math preprocessing using pre-indexed lines and O(1) protected-tag tracking.
- **S3-W23 (P2)**: Scope error-feedback `MutationObserver` to preview/error hosts and changed subtrees instead of full-body scans on scroll.
- **S3-W24, W25, W26, W27, W28 (P2)**: Group search matches per `Text` node; highlight SVG `<text>` without HTML `<span>`; exclude hidden/deleted/gutter/toolbar from search & reveal collapsed quotes; Unicode-aware whole-word search; `WeakSet`/`Set` ownership tracking for highlights, error nodes, and export cleanup.
- **S3-W29 / S2-F10 (P2)**: Bounded overflow incident category past 100 records.
- **S3-W30 (P2)**: Inline failure recovery action, direct report route, concise disclosure, and accessible bridge-less fallback.
- **S3-W31 (P2)**: Dispose resolved search-regex error feedback wrappers completely.
- **S3-W32 (P2)**: Preview-scoped heading/anchor resolution preventing collisions with app chrome IDs.
- **S3-W35, W36 (P2)**: Preserve original image source & enforce copy budget on percent-encoded SVG in partial copy; unified row-aware table text extraction in `block-copy.ts`.
- **S3-W37, W38, W45, W47 (P2/P3)**: Modal focus trap & restoration in `help-overlay.ts`; Safari 14 focus ring fallback in `error-feedback.css`; keyboard-accessible button for individual collapsed blockquotes; Safari 14.0 physical edge fallbacks for multi-value `inset:`.
- **S3-W39 / S1-S02 (P2)**: Shared shell initialization and explicit `showLineNumbers` handling in Source View and TSV.
- **S3-W40, W41, W42 (P2/P3)**: YAML alias expansion depth/node/character budget; strict `---` delimiter lines; preserve YAML timestamp scalars/timezone.
- **S3-W43, W44, W46, W48 (P3)**: Multiline highlight span line numbering; refresh persistent UI labels on language change + 6-language Vega errors; re-render theme-dependent diagrams on theme switch; fix local `playground.ts` theme passthrough.

### Wave 4 — Quick Look Extension, XPC Handoff & Diagram Export
- **S2-Q1, Q2, Q3, Q4, Q9, Q11 (P1/P2)**: Lifetime/WebView nil guards & cancellation; immediate DOM/scheme invalidation on document switch; token-owned `followRenderBusy`; queued early Follow/Reload & acknowledged Follow state; typed render outcome gating readiness/usage/reload & process-death cleanup; retire image error notice on recovery & scoped read failures.
- **S2-B1, B3, B4, B5 (P1/P2/P3)**: Privacy-safe unified logging in Quick Look & `RendererBundleSchemeHandler`; avoid leaking full document paths via unauthenticated `extensionContext.open` fallback; generation/changeCount-guarded clipboard writes in `DiagramExportBridge`/`DiagramRasterizer` (and fix weak-var warning); fix `"Reload File"` localization key.

### Wave 5 — Host App: CLI Exporter, HTML/PDF Export, File Monitoring & Render Lifecycle
- **S1-E01, E03, E04, E05, E06, E07, E08, E09, E10 / S4-T03 (P1/P2/P3)**: Reject same CLI input/output; structured bounded background HTML image inliner with total output cap & revision verification; reject failed renders for export; dedicated export task lifecycle on reload; CLI early deadline + background I/O + cleanup; privacy-safe logs; stage-specific CLI error feedback.
- **S1-M01, M02, M03, M04, M05, M06, M07, M08 / S4-T09 (P1/P2)**: Immutable fd ownership in `DispatchSource` cancel handlers; generation-bound delayed rename/delete & read state; single-fd pre/post stat + dirty event coalescing; pause 2s auto-retry on unchanged unreadable revision; bind reload & zoom-reset notifications to actual completion & preserve `forceFullRender`; off-main-thread image collection in Host App (skipped in source mode); guard 10s handshake timeout; operation-scoped incident notices.

### Wave 6 — Host App: Navigation, Layout, Menus, Windows, Preferences, Updates & CLI/Self-Test
- **S1-N01–N09 (P2/P3)**: Strict URL splitting before decoding & cross-doc anchor decode; case-insensitive `http:`/`https:`/`mailto:`; preserve uncollapsed symlink `..` & off-main-thread checks; strict `open` URL validation; `ReadingJourney` token invalidation & 100-entry cap; dynamic native toolbar width passed to web-renderer (fixing 26pt Finder-button overlap); `TabMRUController` respects user shortcut overrides; cancel window restore timers on user drag/resize.
- **S1-S01–S09 / S4-T10 (P2/P3)**: `uiLanguage` in render policy; `SharedPreferenceStore` dirty-key merge; finite clamped font sizes; check `synchronize` before restart + async launcher; token-scoped `UpdateRestorationManager`; in-place Sparkle download error feedback; external editor `open -t` exit-code recovery; Finder-specific guidance & explicit user-triggered Copy Path action.
- **S1-O01–O05 (P2/P3)**: Strict mutually exclusive CLI flags with `--`; `QuickLookSelfTest` unique internal run ID & exclusive temp dir; bounded incremental pipe read with guaranteed timeout in `QuickLookRegistration`; exact path field matching in `pluginkit`; WelcomeView drop `isFileURL` validation & error reporting.

### Wave 7 — Feedback Consent, Attachment Lifecycle, Handoff Security, Follow-up & Telemetry
- **S2-B2 (P1)**: Single-use authenticated XPC handoff token; external URLs treated as untrusted fresh drafts without merging saved notes/attachments by UUID.
- **S2-F1–F12, S1-F01–F10 (P1/P2/P3)**: Immutable consent binding; serialized upload/reconcile/revoke with URLSessionTask cancellation; split capability metadata from bulk material & roundtrip verification; atomic staged job directories; verified final ZIP SHA-256; indexed upload management & safe pruning; separate immutable archive from editable form notes; immediate cleanup & expiry sweep of transfer tokens; tail-window line offset translation; case-insensitive ZIP namespace protection; follow-up reply compaction under 8 MiB; `@MainActor`/actor isolation in `FeedbackFollowUpController`; isolated discovery vs linked-issue polling; unified tracking toggle & cancellation; completion-gated notification dedup; reserved URL budget for Incident ID; draft persistence & synced material window; separate sample vs full-document state; off-main-thread `ditto` ZIP creation; pasteboard write verification & `StarReminder` error feedback.
- **S2-T1–T3 (P2/P3)**: Suspended task + atomic cross-process opt-out/epoch check before `resume`; 90-day retention in broker preparation & expired lifecycle scrubbing; honest durability return value.

### Wave 8 — Build System, Release/Packaging/Install/Diagnostic Scripts & CI Workflows
- **S4-R01–R10 (P1/P2/P3)**: Unified app/DMG validator (IDs, versions, builds, dev markers, both architectures, minos 11.0); strict master/feed commit verification in `publish-release.sh` & `release-manifest.py`; pinned Sparkle tool & public-key signature check + refuse overwriting lone private key; exact-match appcast item reuse & non-zero cancel exit; remote release check & non-destructive prepare dirs in `release.sh`; isolated tag build in `create_macports_tarball.sh`; reject shallow clones & enforce monotonic build; dual-arch full-policy `verify-release-entitlements.sh`; remote tag/body/asset verification & partial draft resume; strict mock assertions in `release-publication.test.py`.
- **S4-O01–O10 (P1/P2)**: Private `mktemp -d` in `install.sh`; deterministic build path & atomic swap with mandatory XPC check; safe `delete_release.sh` without auto hard-reset; registration rollback in `install-flux-markdown.sh`; reuse host Quick Look ordering in `install.sh`; `--only` commit & branch verification in `update-homebrew-cask.sh`; complete 2-file comparison & `pipefail`; frozen snapshot & honest PR checklist in `submit-to-homebrew.sh`; single-object NDJSON & truncation handling in `diagnose-quicklook-session.sh`; stderr separation & allowlisted JSON re-encoding in `diagnose-update.sh`.
- **S4-C01–C09 (P2/P3)**: Build before artifact tests in CI; real HTML + `NewComputerModern-NOTICE.txt` + packaged app/appex checks in `asset-closure.py`; code-enforced label allowlist in `classify-issues.yml`; fixed regex & error failure in `label-merged-pr.yml`; durable/alerted state in `feishu-upstream-watch`; SHA-pinned Actions & `persist-credentials: false`; complete `docs/` coverage & exit propagation in `check-links.sh`; remove catch-all `%:` in `Makefile`; validated single-fetch `analyze-pr.sh`.

### Wave 9 — Test Architecture Hardening, Real WebKit Probes & Release Notes
- **S4-T05, T11, T12, T13, T14 (P2/P3)**: Per-case `LocalSchemeHandler` & context limits + CLI PDF verification in `Tests/RendererIntegration/main.swift`; deterministic blocking-I/O & menu dispatch Finder tests; deterministic cancellation & post-authorization symlink tests without `0.1s` sleep; real `WKScriptMessageHandler` for `linkClicked`; accurate `CHANGELOG.md` `[Unreleased]` entries and `docs/debug/DEBUG_ERROR_FEEDBACK.md` inventory update.

### Wave 10 — Blind Re-Review Loop (Codex Astra Max 6.3)
- Launch fresh, independent Codex Astra Max 6.3 reviewers covering all modified commits and regression surfaces.
- Fix any newly discovered or residual issues and repeat until **0 P0 / 0 P1 / 0 P2** findings remain.

## Progress Log

- **2026-12-22 Round 1 Audit**: Completed 4 parallel read-only Codex Astra Max 6.3 (`gpt-6.3-astra`, `effort=max`) reviews covering 100% of the repository (180 tracked findings across 4 slices).
- **Wave 1 (`c195b90`)**: Shared file security (`openat`/`O_NOFOLLOW`/`fstat`/inode verification), linear-time single-pass image collector, deduplicated image budgets, pre-validated `LocalSchemeHandler`, `BoundedFileReader` checkpoint/UTF-16/UTF-32/legacy-tail hardening, and case-insensitive ZIP namespace protection. Verified with `MarkdownTests` + `Tests/FeedbackFollowUp/main.swift`.
- **Wave 2 + Wave 3 (`62ef405`)**: All 47 tracked web-renderer findings (`W01–W47`) + local `playground.ts` (`W48`). Verified with `tsc --noEmit`, `vite build`, Jest 85/85 suites (831/831 tests), and `asset-closure.py`.
- **Wave 4 (`ec4ff52`)**: Quick Look lifecycle, render readiness, privacy-safe logs, brokered search handoff, and diagram export clipboard guards (`S2-Q1..Q4, Q9, Q11, B1, B3..B5`). Verified with 9 XCTest suites (54/54 tests).
- **Wave 5 (`46a9938`)**: Host App CLI/HTML/PDF export, file monitoring, render lifecycle, live UI language, and dynamic native toolbar width (`S1-E01..E10, M01..M08, S01, N07, S4-T03, T09`). Verified with 8 XCTest suites (59/59 tests).
- **Wave 6 (`d717e06`)**: Host App link navigation, Reading Journey, MRU shortcuts, window frame restoration, preferences concurrency, updates, Finder reveal, CLI arg parsing, and Quick Look self-test (`S1-N01..N06, N08..N09, S03..S09, O01..O05`). Verified with 17 XCTest suites (215/215 tests) + `plutil -lint` across all 12 string tables.
- **Wave 7 (`a2e25cd`)**: Feedback consent binding, serialized cross-window attachment coordinator, externalized `document.txt` journals, ZIP SHA-256 verification, authenticated single-use XPC handoffs, follow-up reply compaction & actor-isolated concurrency, StarReminder/FeedbackView hardening, and telemetry retention + atomic opt-out gating (`S2-B2, F1..F8, F10, F12, T1..T3, S1-F01..F10`). Verified with 7 XCTest suites (112/112 tests) + `scripts/test-feedback-follow-up.sh`.
- **Wave 8 (`9bb654e`)**: Unified release/DMG/dual-arch entitlements validator, master/feed commit guards, Sparkle key/signature & appcast conflict hardening, isolated tag MacPorts build, safe installers/rollback/`delete_release.sh`, Homebrew tap/submit guards, diagnostic NDJSON/stderr separation, SHA-pinned CI workflows, `asset-closure.py` HTML + all-licenses + extension verification, `check-links.sh`, `Makefile`, and `analyze-pr.sh` (`S4-R01..R10, O01..O10, C01..C09`). Verified with syntax checks, 19 Node tests, 48 Python script tests, `test-install-signing.sh`, `check-links.sh`, and `asset-closure.py`.
- **Wave 9**: Hardened `Tests/RendererIntegration/main.swift` (per-case App vs Quick Look image limits, real native `linkClicked` `WKScriptMessageHandler`, distinct `<picture>` widths, comma-in-`srcset`, source line numbers, offline Vega safety), non-blocking Finder inspect test, positive-control symlink escape test, `CHANGELOG.md`, and `docs/debug/DEBUG_ERROR_FEEDBACK.md`.
- **Wave 10 (Next)**: Full test suite (`make test LOCAL_DEPLOYMENT_TARGET=12.0`), Release build (`make app CONFIGURATION=Release LOCAL_DEPLOYMENT_TARGET=12.0`), and fresh blind Codex Astra Max 6.3 Round 2+ re-reviews until 0 actionable defects remain.
