# FluxMarkdown Architecture Map

> Compact orientation map for humans and coding agents (`≤100` lines). Authoritative target definitions live in [project.yml](../../project.yml).

## Targets & Trust Boundaries
| Target | Type | Sandbox | Key Sources |
| --- | --- | --- | --- |
| `Markdown` (`FluxMarkdown.app`) | Host App (SwiftUI + AppKit) | **Off** (local files, CLI PDF, Sparkle 2.9.3) | `Sources/Markdown/`, `Sources/Shared/`, `web-renderer/dist` |
| `MarkdownPreview` (`.appex`) | Quick Look Extension (AppKit) | **On** (user-selected read-only + scoped exceptions) | `Sources/MarkdownPreview/`, `Sources/Shared/`, `web-renderer/dist` (host-only Typst WASM/fonts stripped in pure-shell post-build phase) |
| `SearchLauncher` (`.xpc`) | XPC Broker | **On** (auditToken-authenticated QuickLook → Host handoffs) | `Sources/SearchLauncher/`, 10 files from `Sources/Shared/` |
| `QuickLookShortcutProbe` | Standalone Helper | Ad-hoc | `Sources/ShortcutProbe/`, `Sources/Shared/QuickLookShortcutIdentity.swift` |
| `MarkdownTests` | Hostless XCTest Bundle | N/A | `Tests/MarkdownTests/`, Host + Preview + Shared sources |
| `web-renderer` | Vite 7 + Strict TS 5.9 Engine | Runs inside `WKWebView` | `web-renderer/src/` (built to `web-renderer/dist/`) |

## Engineering Tiers (`AGENTS.md`)
- **Tier-0 (Core Product — Maximum Rigor)**: `web-renderer/src/`, `Sources/MarkdownPreview/PreviewViewController.swift`, `Sources/Markdown/MarkdownWebView.swift`, `Sources/Shared/WebRendererHost.swift`, `LocalSchemeHandler.swift`, `BoundedFileReader.swift`, `SearchLauncher`, `CLIExporter.swift`.
- **Tier-1 (Auxiliary App UX — Bounded Complexity)**: Error Feedback, Updater UX, QuickLook Registration, Star Reminder, Telemetry.
- **Tier-2 (Maintainer Tooling & CI — Simplicity = Reliability)**: `scripts/`, `.github/workflows/`, `Makefile`.

## Canonical Fast-Loop Commands
```bash
make doctor                        # Verify Node, Xcode, XcodeGen, uv, unified Python 3.14
make check-fast                    # Fast static/contract gate (<20s): tsc (src+test), guardrails, links, workflow security
make test-web [FILE=...]           # Run web-renderer Jest suite (optionally filtered to one file)
make test-scripts [SUITE=...]      # Run Python script tests in parallel via unified uv Python 3.14
make app-debug                     # Incremental Debug build using per-worktree DerivedData
make test-app [ONLY=...]           # Incremental Debug XCTest (skips RenderBenchmarkTests)
make test                          # Full web + Swift Debug test gate
make ci-linux                      # Local mirror of CI Linux docs-and-renderer job
```

## Toolchain Invariants
- **Deployment target**: macOS `11.0`, Universal (`arm64` + `x86_64`). Local Xcode ≥27 uses `LOCAL_DEPLOYMENT_TARGET=12.0` for local diagnostics; GitHub Actions (`macos-15` + Xcode 16.4) is the authoritative macOS 11 gate.
- **Unified Python**: `uv`-managed Python `3.14` (`.python-version`, `scripts/lib/python.sh`); never introduce a dual Python matrix.
- **Localization**: 6 locales (`en`, `zh-Hans`, `de`, `es`, `fr`, `ar`), switched at runtime via `Bundle.main` swizzle in `Sources/Shared/LocalizationManager.swift`.
