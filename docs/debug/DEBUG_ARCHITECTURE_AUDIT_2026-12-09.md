# Architecture, Performance & Reliability Audit Remediation (2026-12-09)

Baseline commit: `9d1e903` (`v1.64.942` + boldsymbol math fix).

## 1. Initial Quantitative Baselines (Before)

| Metric | Before (`9d1e903`) | Target / Notes |
|---|---:|---|
| `web-renderer/dist` total | 173 files / 49,328,568 B (**47.04 MiB**) | Reduce redundant fonts & strip unused Typst WASM from QuickLook `.appex` |
| Eager startup payload (`dist/index.html`) | 1,505,591 B (**1,470.3 KiB**) | Remove accidental `mermaid` (`816.5 KiB`) modulepreload & eager `katex.min.css` (`24.2 KiB`) |
| `MarkdownPreview.appex` `WebRenderer` copy | Full 47.04 MiB copy (29.76 MiB unused Typst WASM/OTF) | Strip unused Typst WASM/OTF in QuickLook `.appex` (~30 MiB saved) |
| Jest suite (`web-renderer`) | 80 suites / 785 tests passed | Maintain 100% pass + add failing-first regression tests |
| TypeScript strictness (`tsconfig.json`) | `noImplicitAny: true` only; 10 `@ts-ignore` | Enable `strict: true` + `skipLibCheck: true`, zero `@ts-ignore` |
| `appcast.xml` | 184,330 B / 81 items | Retain latest 15 versions (~80%+ reduction, preserve multi-version release notes) |
| `git archive HEAD` (MacPorts source proxy) | 13,910,499 B (**13.27 MiB**) | Add `.gitattributes` `export-ignore` & untrack `output/` |
| `openspec` governance | 30 active changes / 5 specs | Archive completed/withdrawn changes, consolidate `openspec/specs/` |

## 2. Explicit Scope Decisions & Non-Regression Guardrails

- **Vega / Vega-Lite remote sample data**: Preserve external `https:` dataset loading (e.g., Vega sample URLs) and disclose honestly in `docs/PRIVACY.md`.
- **Relative `../` local images**: Preserve explicit-reference parent-directory image resolution with symlink-escape rejection (per `DEBUG_HTML_PARENT_IMAGE_PATHS.md`), while fixing the broken unescape regex (`#"\\([() ])"#`) and removing dead `LocalSchemeHandler.isContained`.
- **PDF export**: Retain `NSPrintOperation` multi-page A4 `@media print` pagination (do NOT regress to single-page `WKWebView.createPDF`), executing `NSPrintOperation` safely on the main thread.
- **KaTeX & Mermaid math labels**: Remove dead `@iktakahiro/markdown-it-katex`, migrate QuickLook Typst transpilation to MathJax 4, lazy-load `.woff2`-only KaTeX CSS only when KaTeX is invoked, and keep `katex` available for Mermaid's internal math label support.
- **XPC `auditToken` verification**: Upgrade `SearchLauncher` from `kSecGuestAttributePid` to `kSecGuestAttributeAudit` while remaining compatible with both Developer ID signed builds and ad-hoc (`-`) local/CI builds.
- **macOS 11 minimum deployment target**: Preserved in `project.yml` (`macOS: "11.0"`); local Xcode 27 diagnostics use explicit temporary `MACOSX_DEPLOYMENT_TARGET=12.0` override without modifying product configuration.

## 3. Workstream Progress & Independent Verification Evidence

- [ ] Epic 1: Baselines, Privacy disclosure & OpenSpec proposal (`optimize-architecture-and-reliability`)
- [ ] Epic 2: Web renderer bundle chunking, lazy Mermaid, MathJax QuickLook Typst & lazy `.woff2`-only KaTeX CSS
- [ ] Epic 3: Web renderer bug fixes, `strict: true` TS, centralized i18n, Safari 14 CSS & `index.ts` modularization
- [ ] Epic 4: Native P0/P1 fixes (main-thread PDF export, off-main-thread telemetry, pre-read size guard, Follow incremental scanner, image regex, XPC `auditToken`, `%{private}@` logging, ErrorFeedback coverage)
- [ ] Epic 5: Shared `WebRendererHost`, cross-host parity (`.mmd`, render settings, dark Source View), leak/crash fixes, Settings/i18n parity & Swift modularization
- [ ] Epic 6: QuickLook `.appex` Typst asset stripping, `Info.plist`/`Makefile`/`Package.swift` fixes, `appcast.xml` retention, `.gitattributes` & repo hygiene
- [ ] Epic 7: CI expansion, `benchmark/` modernization & fresh run, OpenSpec archival & documentation sync
- [ ] Epic 8: Final independent end-to-end verification (Jest, real WebKit, XCTest, real CLI PDF, entitlements, asset closure, script suites, `openspec validate --strict`)
