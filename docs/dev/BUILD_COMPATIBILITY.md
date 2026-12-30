# Build and compatibility contract

The product minimum is macOS 12.0 (Monterey), shipping as Universal (`arm64` + `x86_64`) binaries. Both local Xcode 27+ and Release CI (`macos-15` + Xcode 16.4) build `arm64` and `x86_64` for macOS 12.0 natively. A deployment target is not a substitute for runtime acceptance on the minimum OS. Vite explicitly targets Safari 14 syntax; browser API/WASM compatibility still requires minimum-system testing.

`scripts/check-build-toolchain.sh` validates the requested deployment target before invoking `xcodebuild` and never mutates the global `xcode-select` setting. Passing `LOCAL_DEPLOYMENT_TARGET` on the CLI is reserved for temporary local diagnostics and is rejected by release packaging.

Renderer checks: `npm ci`, `npm run typecheck`, `npm test -- --runInBand`, `npm run build` from web-renderer. `scripts/test-renderer-webkit.sh` then tests the actual bundle offline in WebKit, including native Typst fonts/WASM and diagram engines. Both CI renderer jobs build; the macOS jobs run real WebKit checks.

`make app` uses incremental Xcode builds. Make tracks renderer dependency freshness via the `web-renderer/node_modules/.dependencies-installed` stamp file (depending on `web-renderer/package.json` and `web-renderer/package-lock.json`), running `npm ci` whenever that stamp is missing or older than either manifest. Running `npm ci` directly inside `web-renderer/` leaves `.dependencies-installed` absent, so a subsequent `make app` or `make generate` will run `npm ci` again unless you install via `make build_renderer` / `make generate` (or create the stamp after a manual `npm ci`). `make clean` explicitly cleans the native build. The renderer build uses a Vite HTML hook instead of macOS-specific sed.

## Resource and export behavior

Quick Look reads a UTF-8-safe prefix of at most `2 MiB` (`2,097,152` bytes) for Markdown and `500 KiB` (`512,000` bytes) for TSV (each plus 1 probe byte for truncation detection; for example, a 1 MiB Markdown file renders in full while a 510 KiB TSV shows a truncated preview notice). Full App documents reject input above 32 MiB instead of silently truncating a potentially writable document. Local document resources must be referenced image files: Quick Look enforces `32` images, `8 MiB` per image, and `8 MiB` combined source bytes across inline and scheme selection, while the Host App allows `256` images, `32 MiB` per image, and `256 MiB` combined streaming bytes (inline SVG stays capped at `8 MiB` raw / `16 MiB` IPC). Limits refer to compressed source bytes, not decoded image memory.

Active HTML (scripts, event handlers, nested frames and forms) is stripped. Passive details, tables, task lists, SVG/MathML and formula presentation remain supported. CSP additionally blocks document scripts and frames. Its unsafe-eval allowance supports WASM on the existing WebKit baseline; it does not permit inline script attributes. The legacy allowUniversalAccessFromFileURLs setting is removed; bundled modules, local images and all diagram checks pass without it. Native bridge messages must originate from the main bundled renderer frame.

PDF export waits for renderer completion, fonts and images. Missing images or failed diagrams fail export rather than silently producing an incomplete PDF. Resource readiness has a 15-second deadline; CLI export has a 60-second overall deadline. Typst fonts and WASM are packaged locally and do not require a CDN.

## Dependency overrides

KaTeX is unified at the explicitly installed patched version, including the older Markdown plugin and Mermaid. Native WebKit formula/diagram checks and renderer regressions guard compatibility. The test-only @istanbuljs/load-nyc-config dependency uses patched js-yaml 4 through an override; its consumer calls load (compatible with this API). This removes the old argparse/sprintf-js chain. Check overrides whenever updating their parent packages; regenerate the lock in a clean directory if npm preserves an invalid old nested dependency.

Native Typst adds real offline WASM/fonts to the shared `web-renderer/dist/` build directory (historically measured at ~37 MiB when first added versus an earlier 6.1 MiB incomplete bundle; see `docs/performance/PERFORMANCE.md` for newer bundle baselines). At Xcode packaging time the two targets intentionally diverge:
- **Host App (`FluxMarkdown.app`)** keeps the full `WebRenderer` directory, including offline native Typst WASM (`typst_ts_*_bg-*.wasm`), NewCM fonts (`NewCM*.otf`), native loader (`typst-native-*.js`), and WASM shim (`wasm-pack-shim-*.js`).
- **Quick Look Extension (`MarkdownPreview.appex`)** uses the lightweight transpilation path and runs a `project.yml` post-build script that strips all host-only Typst WASM, NewCM fonts, native loader, and shim files from the extension bundle, then enforces packaging closure with `python3 scripts/issue64/asset-closure.py --extension-bundle <MarkdownPreview.appex>` (failing the build if any host-only asset survives).
