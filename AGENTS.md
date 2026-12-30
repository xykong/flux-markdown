# PROJECT KNOWLEDGE BASE

**Generated:** 2026-01-05
**Context:** Hybrid macOS QuickLook Extension (Swift + TypeScript)

## OVERVIEW
macOS QuickLook extension for Markdown files. Hybrid architecture: Native Swift app hosts a `WKWebView` which runs a bundled TypeScript rendering engine.

## STRUCTURE
```
.
├── Makefile            # Main build orchestrator (npm + xcodegen + xcodebuild)
├── project.yml         # XcodeGen config (Generates .xcodeproj - DO NOT EDIT PROJECT DIRECTLY)
├── Sources/
│   ├── Markdown/       # Host App (SwiftUI + AppKit) - Document viewer, CLI PDF, Settings, Sparkle
│   ├── MarkdownPreview/# QuickLook Extension (AppKit) - WKWebView, QLPreviewingController
│   ├── SearchLauncher/ # Sandboxed XPC Broker - auditToken-authenticated QuickLook handoffs
│   └── Shared/         # Shared Core - WebRendererHost, scheme handlers, ErrorFeedback, BoundedFileReader
├── web-renderer/       # Strict TS + Vite 7 Rendering Engine -> See web-renderer/AGENTS.md
└── scripts/            # Versioning, verification, and packaging scripts
```

## WHERE TO LOOK
| Task | Location | Notes |
|------|----------|-------|
| **Project Config** | `project.yml` | Add files/targets here. Run `make generate` to apply. |
| **Build Logic** | `Makefile` | `make all` builds everything. |
| **Shared Host Core** | `Sources/Shared/WebRendererHost.swift` | Process pool, handler teardown, prefs, `.mmd` wrapping, navigation policy. |
| **Extension Logic** | `Sources/MarkdownPreview/PreviewViewController.swift` | Lifecycle, Follow tail streaming, JS Bridge. |
| **Host UI** | `Sources/Markdown/MarkdownApp.swift` | SwiftUI DocumentGroup, Welcome & per-window view mode. |
| **Rendering** | `web-renderer/src/index.ts` | Modular renderer entry (see `web-renderer/AGENTS.md`). |
| **Privacy Policy** | `docs/PRIVACY.md` | Telemetry, private attachments, external images & Vega datasets. |
| **Rules** | `.clinerules` | TDD & Doc-first requirements. |
| **Release Policy** | `docs/release/RELEASE_PROCESS.md` | Authoritative release, attribution and acceptance rules. |
| **Release Runbook** | `docs/release/RELEASE_RUNBOOK.md` | Preparation, publication, correction and recovery commands. |
| **Release Record** | `docs/release/RELEASE_RECORD_TEMPLATE.md` | Evidence and pending-state template; never prefill success. |
| **Homebrew Cask (tap)** | `../homebrew-tap/Casks/flux-markdown.rb` | Full-featured version. Updated automatically by `update-homebrew-cask.sh`. |
| **Homebrew Cask (official)** | `../homebrew-tap/Drafts/flux-markdown-official.rb` | Official-compliant draft; updating it is not an upstream submission. |
| **Homebrew Submission Guide** | `docs/release/HOMEBREW_SUBMISSION.md` | How to submit and maintain the official cask. |

## ARCHITECTURE & PATTERNS
- **Hybrid Bridge**: Swift loads `index.html`, calls `window.renderMarkdown(content)`. JS logs back via `window.webkit.messageHandlers.logger`.
- **Ephemeral Project**: `.xcodeproj` is ignored. Always use `xcodegen` (`make generate`).
- **Versioning**: `.version` file stores full version (e.g., `1.13.149`). Build number (third part) aligns with git commit count.
- **Sandbox & Entitlements**: Host app (`Markdown`) runs **unsandboxed** (Debug & Release omit App Sandbox to support arbitrary local document opening, external images, CLI PDF export, and Sparkle updates). Quick Look extension (`MarkdownPreview`) and XPC broker (`SearchLauncher`) run with **App Sandbox enabled** and scoped read/write exceptions (`com.apple.security.files.user-selected.read-only`, scoped home/app-group exceptions, verified at release time by `scripts/verify-release-entitlements.sh`; see `docs/dev/ARCHITECTURE.md`).
- **Release Flow**:
  1. **Prepare changes**: Verify issue/report authors, credit them inside the corresponding CHANGELOG items, test, and directly merge own work into master. PR analysis is only for external or explicitly requested PRs.
  2. **Prepare artifacts**: Run `RELEASE_PREPARE_ONLY=1 make release minor` (local Xcode targeting macOS 12.0 + Universal, or `RELEASE_REMOTE_BUILD=1` for CI remote build). The script owns version/build calculation, commits the version before tagging, and binds final artifacts in a manifest.
  3. **Verify and publish**: Validate the final tag build, tests, macOS 12.0/universal targets, signatures and manifest, then run `scripts/publish-release.sh`. Explicitly commit/push noninteractive Homebrew changes and verify both remote cask files.
  4. **Celebration artwork (required)**: Generate version-specific artwork, inspect the original and final 1200×800 WebP (target 100–200 KB), upload it at the top of Release Notes, verify public download and actual browser rendering. Broken/unavailable rendering remains pending.
  5. **Close out**: Read back GitHub, the actual public Sparkle feed and Homebrew; verify inline credits, record evidence and remaining limits, and perform applicable issue follow-up. Published channels or a successful script do not imply all acceptance checks passed.
  6. Read `docs/release/RELEASE_PROCESS.md` and `docs/release/RELEASE_RUNBOOK.md` before any release/correction. Use `docs/release/RELEASE_RECORD_TEMPLATE.md` for the result. Metadata corrections never rebuild published artifacts or rewrite manifest-bound notes.
- **Homebrew Distribution**: Two tracks — tap version (full features) and official homebrew-cask (compliant, no formula deps). See `docs/release/HOMEBREW_SUBMISSION.md`.

## CONVENTIONS
- **Own Development — No PRs**: For the maintainer's own development work,
  including agent-authored fixes and features, verify locally, merge directly
  into `master`, and push. Do not create a GitHub PR unless the user explicitly
  requests one. PR workflows in other project documents apply to external
  contributions or explicitly requested PRs, not our own development work.
  This rule also applies when preparing a release. (Maintainer decision: 2026-11-08.)
- **TDD**: Write tests/metrics *before* implementation (see `.clinerules`).
- **Docs**: Create `docs/debug/DEBUG_*.md` for hard problems.
- **Logs**: Use `os_log` via the JS bridge. Do not rely on `console.log` alone.
- **Error UX**: Every error must help the user take the next useful action and
  provide contextual feedback. Follow **ERROR GUIDANCE AND FEEDBACK** below.
- **Automatic Commits**: After completing and verifying each important,
  self-contained work item, automatically create a Conventional Commit. Do not
  wait for the user to request the commit unless they explicitly ask not to
  commit. Stage only files that belong to the completed work item, and leave
  unrelated worktree changes untouched.

## ERROR GUIDANCE AND FEEDBACK

The two requirements are inseparable: **guide the user forward** and **make
feedback one action from the failure**. A technical error dump, a generic apology,
or a link to an empty feedback form does not satisfy them.

- **Explain the task impact.** Use a short title describing what could not be
  completed, then one or two sentences giving a useful next step. State causes
  only when supported by evidence. Do not blame the user or promise an unverified fix.
- **Make recovery executable.** The primary action performs the best available
  recovery or opens a concrete alternative. Use explicit labels such as
  "Download Latest Version", "Choose Another Folder", or "Open in FluxMarkdown".
  Do not stop at "Something went wrong", "OK", "Try again later", or instructions
  to find a menu the current interface could open itself. Offer Retry only when
  it can help, and avoid unbounded or automatic retry loops.
- **Keep the first view simple.** Show the recommended recovery, a secondary
  "Report This Problem" action, and a safe dismissal where appropriate. Put long
  instructions, technical details and optional report controls behind disclosure.
  For update failures, offer the official download page directly, with concise
  manual DMG installation instructions available in the same interface.
- **Make feedback contextual and effortless.** One activation at the error must
  prepare the relevant safe diagnostic context and enter the chosen feedback
  channel. Do not require users to locate Help, copy logs, choose an already-known
  component, retype their system/app version, or pass through a compulsory local
  report editor. Additional explanation and diagnostic inspection are optional.
- **Capture before presenting.** Freeze the specific incident's identity,
  component, operation/stage, safe error information and relevant environment when
  the error occurs. Do not substitute the most recent unrelated error or later
  settings. Collect only useful allowlisted diagnostics; exclude private document
  content, paths, credentials and raw logs by default. Explain the destination and
  included data briefly before the action; users can inspect or exclude diagnostics.
- **Be honest about delivery.** Distinguish prepared, opened, sending, accepted
  and failed states. Opening a GitHub form is not submission; a service must
  acknowledge receipt before the app says "Sent". Explain required sign-in or
  final confirmation for the selected channel without inventing completed delivery.
- **Preserve the user's work and escape route.** Failure, dismissal and reporting
  must preserve the document and edited report. Avoid repeated prompts; keep an
  actionable error reachable until recovery or dismissal. Inline errors stay
  inline, and repeated equivalent errors may share one accessible feedback entry.
- **Make feedback failure recoverable.** Keep the report available when collection,
  browser launch or delivery fails. Offer a concrete retry, copy or save alternative;
  never recursively open another error-reporting dialog. Missing diagnostics must
  not block reporting. Retrying a send must not create duplicate reports.
- **Reuse the shared implementation.** New error surfaces must use
  `ErrorIncident` / `ErrorFeedback` and the renderer's validated `errorFeedback`
  bridge, adding their recovery and feedback checks to the coverage inventory in
  `docs/debug/DEBUG_ERROR_FEEDBACK.md`. Do not create a parallel raw-error alert,
  ad hoc diagnostic uploader, or empty Issue link.
- **Cover and verify the real surfaces.** Apply these rules to app-owned dialogs,
  notices and renderer errors in every supported language, with keyboard and
  accessibility support. Native feedback must survive renderer failure. Document
  system-owned/unreachable surfaces honestly. Reviews must demonstrate both an
  executable next step and a usable contextual report without manual troubleshooting.
- **Keep the feedback implementation lightweight (maintainer decision, 2026-12-30).**
  The two core user promises above — **executable recovery** and **one-action safe
  contextual feedback** (opening a prefilled GitHub Issue URL or offering copy/save
  fallback) — do **not** require a heavy multi-stage local CRM/ticketing/follow-up
  engine inside the app. Prefer a lean, bounded feedback implementation over
  speculative local persistence or follow-up state machines.

## GITHUB ISSUE MANAGEMENT

### Replying to Issues
- **Language**: Always reply in the same language as the issue. English issue → English reply. Chinese issue → Chinese reply. Never reply in a different language.
- **Label `done`**: When a fix is confirmed released, add the `done` label and post a reply linking the release. Do NOT close the issue — the reporter closes it.
- **Reply format** (confirmed fix):
  - State which version fixed it and link to the release tag.
  - List the specific fixes relevant to that issue.
  - Provide update instructions (Homebrew + DMG link).
- **Resolved issues**: Add `done` and a release reply; leave closure to the reporter.
- **Inactive unresolved reports (maintainer decision, 2026-11-06)**: When the reporter's latest message (including the original issue if they never replied) is more than one calendar month old and needed evidence is still missing, close as `not planned`, not as fixed, without adding `done`. Maintainer replies do not reset the reporter's inactivity clock. Preserve the history; fresh evidence can justify reopening. Apply during issue reviews; this rule does not itself schedule or authorize an unattended closing job.
- **Related reports**: Share investigation/tooling and cross-reference evidence; do not declare duplicate root causes solely from similar symptoms.

### Workflow for Closing Out Fixed Issues
```bash
# 1. Add done label
gh issue edit <NUMBER> --add-label "done"

# 2. Post reply (in the issue's language)
gh issue comment <NUMBER> --body "..."

# Unresolved inactive reports may be closed under the inactivity rule above.
```

### Issue Reply Template (English)
```
Fixed in [vX.Y.Z](https://github.com/xykong/flux-markdown/releases/tag/vX.Y.Z).

**What changed:**
- [specific fix relevant to this issue]

**To update:**
\`\`\`bash
brew update && brew upgrade --cask flux-markdown
\`\`\`
Or download the DMG from the [Releases page](https://github.com/xykong/flux-markdown/releases/tag/vX.Y.Z).
```

### Issue Reply Template (Chinese)
```
已在 [vX.Y.Z](https://github.com/xykong/flux-markdown/releases/tag/vX.Y.Z) 中修复。

**修复内容：**
- [与此 issue 相关的具体修复]

**更新方式：**
\`\`\`bash
brew update && brew upgrade --cask flux-markdown
\`\`\`
或从 [Releases 页面](https://github.com/xykong/flux-markdown/releases/tag/vX.Y.Z) 直接下载 DMG。
```

## ANTI-PATTERNS
- **Never commit .xcodeproj**: It is generated.
- **No manual build numbers**: Use `make` or scripts.
- **Do not edit `dist/`**: It is a build artifact of `web-renderer`.

## COMMANDS
```bash
make generate                    # Generate Xcode project from project.yml
make build_renderer              # Build TypeScript engine (npm ci && build)
make app                         # Build macOS app for current host arch
make test                        # Run web-renderer tests + MarkdownTests XCTest suite
make release [major|minor|patch] # Release new version
./scripts/install.sh             # Build & install locally (clears QL cache)
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
./scripts/analyze-pr.sh <PR_NUM> # Analyze PR and generate CHANGELOG entry
./scripts/update-homebrew-cask.sh # Update both tap and official Homebrew Cask
./scripts/submit-to-homebrew.sh   # Submit official cask to homebrew/homebrew-cask
```

## RELEASE VERSION POLICY

- Release attribution must credit verified issue reporters as well as implementation
  contributors, with profile and issue links. Keep GitHub Release Notes,
  `CHANGELOG.md`, and the corresponding Sparkle description consistent. Verify
  that complete `@handles` survive generated HTML; never infer a report is fixed
  merely because it is credited. See `docs/release/RELEASE_PROCESS.md`.
- Put each reporter/contributor credit directly in the corresponding feature or
  fix item. Do not create a separate Acknowledgments/致谢 section or collective
  thank-you list, including when repairing historical release notes.

- Regular user-requested releases increment the minor version by default. Do not
  choose patch-only releases unless the user explicitly requests one. The third
  component remains the script-generated commit-count build number.

## Architecture verification scope (maintainer decision, 2026-12-31)

- Official deployment target is **macOS 12.0 (Monterey)**, Universal (`arm64` + `x86_64`), raised from macOS 11.0 based on 180-day production telemetry (4,009 installations: 79 active Intel `x86_64`, 0 macOS 11).
- Validate Intel (`x86_64`) functionality on the available Intel device.
- Signing, notarization and installed-app functional checks remain applicable.

## Python engineering tooling policy (maintainer decision, 2026-12-30)

- FluxMarkdown is a native macOS Swift application; Python is used strictly for
  engineering, build, release, and test scripts.
- Standardize on **one unified Python version (`3.14`, pinned in `.python-version`)**
  provisioned and invoked via **`uv`** (`uv python install --managed-python 3.14`,
  `uv run --python 3.14 --no-project python <script>` or `scripts/lib/python.sh`).
- **Never run or reintroduce a dual Python interpreter matrix** (such as running
  test suites twice under both Python 3.14 and Apple Python 3.9) in CI or local
  verification.

## Engineering Tiers, Audit Stop Rules & Test Hygiene (maintainer decision, 2026-12-30)

- **Three Engineering Tiers**:
  - **Tier-0 (Core Product — Maximum Rigor)**: Markdown/Math/Diagram/Typst rendering
    (`web-renderer/src/`), HTML/SVG sanitization, QuickLook extension, Host document
    viewer, bounded file I/O, local scheme handler, XPC search broker, PDF/HTML export.
  - **Tier-1 (Auxiliary App UX — Bounded Complexity)**: Error Feedback, Updater UX,
    QuickLook registration helper, Star reminder, Telemetry. Keep auxiliary subsystems
    lean and strictly bounded relative to core product code.
  - **Tier-2 (Maintainer Scripts & CI — Simplicity = Reliability)**: Release, DMG,
    Homebrew/MacPorts, diagnostic, and CI scripts. Prefer small, idempotent, fail-fast
    code over multi-file speculative crash-recovery layers.
- **Audit Acceptance & Stop Rules**:
  - Every audit finding must state concrete user impact, a reproducible trigger, and
    its tier. Speculative Tier-2 edge cases without real failure evidence go to a
    backlog rather than straight into code patches.
  - Stop audit rounds once accepted P0/P1 findings reach `0` or the release audit
    budget is reached; never run unbounded back-to-back audit rounds.
- **Test & Branch Hygiene**:
  - **No new `RoundN` test files**: Do not create new `RoundN*.swift`,
    `codex-rN*.test.ts`, or `roundN-*.test.py` files. Place new regression tests in
    the appropriate domain test file with a concise comment citing the issue/commit.
  - **Behavioral over source-grep tests**: New tests must exercise real behavior or
    compiled bundle outputs; raw regex/substring matching on production source files
    does not count as a behavioral regression test.
  - **Continuous CI Signal**: Keep unpushed local `master` commits ≤ 1 working day
    and verify green GitHub Actions CI (Xcode 16.4 / macOS 12.0 target) routinely.
