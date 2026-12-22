# AGENTS.md - web-renderer

## OVERVIEW
Strict TypeScript (`"strict": true`) + Vite 7 Markdown rendering engine for FluxMarkdown (macOS Host App, Quick Look Extension, and CLI PDF Exporter).

## STRUCTURE
- `src/`: Modular TypeScript source code:
  - `src/index.ts`: Entry orchestrator (`window.renderMarkdown`, `window.renderSource`, progressive batching, lifecycle)
  - `src/render-types.ts` & `src/globals.d.ts`: Shared render interfaces and ambient globals (zero `@ts-ignore`)
  - `src/math-engine.ts`: Primary MathJax 4 SVG engine (TeX/LaTeX + MathML)
  - `src/typst-renderer.ts` & `src/typst-native.ts`: Quick Look Typst → MathJax 4 transpilation and Host-only Typst WASM compilation
  - `src/diagram-engines.ts` & `src/mermaid-preprocess.ts`: Lazy Mermaid 11 (with on-demand `.woff2`-only KaTeX CSS for `$$`), Vega, Vega-Lite, and Graphviz
  - `src/frontmatter.ts`, `src/code-highlight.ts`, `src/anchor-navigation.ts`, `src/link-status-bar.ts`, `src/html-export.ts`
  - `src/table-of-contents.ts`, `src/search.ts`, `src/reading-state.ts`, `src/reading-controls.ts`, `src/help-overlay.ts`, `src/error-feedback.ts`, `src/selection-copy.ts`, `src/block-copy.ts`, `src/tsv-renderer.ts`
- `test/`: Jest unit test suites
- `dist/`: Build output (gitignored; bundled by Xcode into `Contents/Resources/dist/` and served via `flux-renderer://`)
- `vite.config.ts`: Vite 7 config with dependency-free `renderer-compat` chunk and `katex-woff2-only` CSS filter

## CONVENTIONS
- **Math Stack**: MathJax 4 SVG is the primary math renderer; `katex` is retained solely as Mermaid 11's dynamic peer for diagram `$$...$$` math labels (CSS lazy-loaded only when needed, `.woff2`-only).
- **Strict TypeScript**: Keep `"strict": true` passing with zero `@ts-ignore`.
- **Safari 14 / macOS 11 CSS Compatibility**: Do not use `:has()` or newer selectors without macOS 11 Safari 14 fallback.
- **Localization**: Use centralized `currentRendererLanguage()` (supporting `en`, `de`, `fr`, `es`, `zh`, `ar`); never hardcode UI strings in CSS `content:`.
- **Testing**: Jest unit tests + `python3 ../scripts/issue64/asset-closure.py` + real WebKit suite (`FLUX_TEST_WINDOW_POLICY=ci-foreground ../scripts/test-renderer-webkit.sh`).

## COMMANDS
- `npm ci`: Install locked dependencies
- `npm run typecheck`: Strict TypeScript validation (`tsc --noEmit`)
- `npm test`: Execute standalone Jest unit test suites (no `dist/` required)
- `npm run build`: Typecheck + production Vite build
- `npm run test:bundle`: Verify built `dist/` bundle assertions after `npm run build`
- `python3 ../scripts/issue64/asset-closure.py`: Verify built asset reachability closure
- `FLUX_TEST_WINDOW_POLICY=ci-foreground ../scripts/test-renderer-webkit.sh`: Run real macOS WebKit integration tests
