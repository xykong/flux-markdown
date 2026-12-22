# Contextual error feedback implementation

Baseline: c252863; user approved implementing and validating add-error-feedback.

Acceptance: every inventoried app-owned failure offers task guidance, useful recovery and contextual reporting; a single activation opens a populated GitHub form, with optional inspection/exclusion, bounded safe diagnostics and non-recursive fallback. Validate source/event identity, malicious fields, missing diagnostics, repeated activation, Sparkle completion, renderer failure without JS and actual Quick Look handoff. Do not claim default-branch template availability before publication.

Evidence and per-surface acceptance will be recorded here. Local diagnostic builds explicitly use macOS 12 on Xcode 27; shipping minimum remains macOS 11.

## GitHub handoff decision

Verified the repository's real logged-in GitHub editor with a non-private title/body fixture: `/issues/new?title=...&body=...` opens the populated blank issue editor with no mandatory category/platform fields. No issue was submitted. Runtime uses this existing, verified route so feedback works before a newly added template reaches the default branch. `app_error.yml` and a tested template URL variant remain available for future template adoption; its publication is not a dependency of this release's default route. This is the graceful compatibility path for the approved one-click experience, not an extra user step.

## Implementation and evidence

- Shared `ErrorIncident` has typed operation/source/phase/reason, UUID scope, bounded error chain, failure-time version/environment/settings, recent related settings changes and operation events. JSON is validated again at IPC boundaries; 100 events / 64 KiB storage, 16 KiB requests. Raw error strings, document source and private paths are excluded. Optional notes remain user-controlled.
- `ErrorFeedback` implements one-action browser routing, duplicate-click suppression, optional local review/exclusion, retained drafts, copy/save fallback and history clearing. Native notices do not depend on WebKit. NSError recovery options expose file-open feedback through the system document error presenter.
- Quick Look's authenticated XPC service accepts only validated report payloads and fixed host-app destinations. The host preserves extension snapshots instead of replacing them with its own current state. A separate bounded operation opens the selected document in the matching host for recovery.
- **Quick Look file-backed review handoff (Q12-21)**: Because Quick Look runs in a restricted sandbox and transfers feedback through a file-backed XPC handoff to the host app, the host intentionally routes file-backed Quick Look reports (both inline Report and Review) through the local review window before GitHub confirmation so users can inspect transferred diagnostics and confirm publication safely. Both native Quick Look controls (`ErrorFeedback.reportActionHelp`) and the renderer's Quick Look inline Report tooltip/accessibility description (`web-renderer/src/error-feedback.ts`) describe this FluxMarkdown review handoff across all six locales.
- The default runtime route uses the verified GitHub plain Issue editor. The optional specialized template is ready locally but not published; no client workflow depends on it.
- Initial new native tests failed because ErrorIncident/Store/Registry did not exist; initial renderer test failed before the feedback module existed. The existing updater presentation tests were updated for the new three-button behavior and verify that error capture precedes handoff and Sparkle acknowledgement occurs exactly once.
- Native functional suite passed 345 tests before the final additional UI/localization coverage tests. Final counts and CI outcome are recorded below. The unrelated benchmark suite waits indefinitely for its old harness handshake and was stopped; functional tests use the repository CI's documented `-skip-testing:MarkdownTests/RenderBenchmarkTests`. Real production-renderer WebKit checks run separately.
- Renderer suite: 374 passing tests, including every supported error class, stale document controls, redacted payloads, input-error replacement and image recovery. Actual WebKit: 19 passing cases, including a real Mermaid failure, one report message, stale-button rejection and exclusion of feedback UI from HTML export. Print CSS hides the same controls.
- Installed a backup-preserved Release-entitlement candidate locally. Deep signature and release-entitlement checks passed. Actual QLPreview self-test returned `quicklook_preview=rendered`. In Finder Space, the non-private Mermaid fixture showed recovery guidance and report/review buttons. One click opened the prefilled GitHub editor through the extension → XPC → host route; the report identified `Source: quicklook`, the correct candidate version, failure-time settings and renderer event. The fixture source sentinel was absent. No Issue was submitted.
- A later native accessibility capture intermittently returned `cgWindowNotFound`; this does not negate the completed Finder handoff, but further visual coverage is backed by native view/layout/action tests rather than claimed as additional screenshots.
- MacPorts source transformation passes with the new updater wrapper stripped; shared error feedback has no Sparkle dependency. Product minimum remains macOS 11; local Xcode 27 tests explicitly override to 12.0.

## Coverage inventory

| Surface | Implementation / verification |
| --- | --- |
| Quick Look diagnostic CLI | Uses existing native ErrorIncident/ErrorFeedback for app failures; new stage markers contain only dedicated fixture/request UUIDs, mode, validated version/build and allowlisted error domain/code. The standalone collector preserves partial evidence and offers explicit output-folder, inspect/share and ZIP-failure alternatives; no report is sent. Evidence/privacy/interruption/timeout tests and real positive/negative session capture pass. |
| Quick Look self-test | Failure continues through shared native ErrorFeedback. Verification now requires canonical extension identity/version/build and the completed visible fixture; missing root, caught errors, stale/source mode and wrong/hidden content are rejected. Covered by native evidence tests and the real WebKit probe case; actual candidate launch rejected a different installed extension without claiming success. |
| Update errors | Real Sparkle user-driver path; failure captured before dismissal, report after acknowledgement; download/review/close remain accessible; unit checks include repeated failed update cycles. |
| Document read/encoding/size | `DocumentReadFailure` exposes localized Foundation recovery options for choosing a file, reporting, review and closing; tested without opening another modal. OS-owned inaccessible failures still use Help fallback. |
| Reload | Main app/extension attach native persistent notice; main app retry retains current content. Registry deduplicates repeated same-kind/code errors within one document. |
| HTML/PDF export | Foreground failures retain operation-specific titles. A closed renderer preparation result identifies mathematical blockers, offers Open in Editor, and records only the typed blocker in shared ErrorIncident. Other failures retain retry/save-location recovery; cancelled panels generate no feedback. Native notice/action, strict payload/incident validation, real WK invalid→valid recovery and actual App CLI PDF checks pass. Actual foreground editor/report activation and VoiceOver remain unverified under desktop lock. |
| Renderer load/navigation/timeout/termination | Native notice survives failed JS; main app bounded handshake timer plus retry preserving queued content; extension offers matching host app. Narrow native layout tested at 360 px. |
| Local images/preview limit | Native extension notice offers host opening; web images have inline feedback removed on successful load. Known limits remain classified separately. When the reason is known, the Quick Look notice names it instead of the preview limits: outside the home folder, an absolute path, or a missing file (`UnreadableImageCause`, six languages). |
| Quick Look repair/self-test | Failed outcomes use shared guidance/feedback; successful behavior unchanged. Actual installed Release self-test passed. |
| Search and external destinations | Inline regex guidance and focus recovery; search launcher/native link failures use shared notices; editor child-process failures checked after termination. Local file links resolve editor-style `path:line[:column]` targets to the existing file (issue #71), name the missing-target/locative cause in the notice and copy a plain path as recovery; resolver, decision and clipboard text are unit-tested. |
| Renderer/Source/Mermaid/Typst/GraphViz/Vega/KaTeX | Existing error classes wired to bounded metadata-only bridge; technical details folded; direct editor/reload/host recovery; module-load failures get reload/reinstall guidance. DOM coverage tests and real Mermaid WebKit/Finder path pass. |
| MathJax mathematical input limits (issue 64 implementation) | Shared math incident/feedback entry with six-language simplification/split guidance and existing editor/host recovery. Original source retained; error prevents complete-success export. UTF-8/count/aggregate boundary and real-engine tests pass. Native limit recovery/report activation remains part of final issue-64 acceptance. |
| MathJax missing bundled glyph (issue 64) | Native WK transport probe in six languages × three renderer contexts checks source preservation, named recovery/report/inspect actions, fixed five-field diagnostics, incident identity, stale-control rejection and valid-document recovery. The opt-in receiver records only; actual native recovery/report execution, trusted keyboard and VoiceOver remain separate acceptance. See `scripts/issue64/resource-failure.js`. |
| Unsupported image-backed mathematics | MathML `mglyph`, nested SVG `image` and HTML `img` retain formula source, reject successful export and preserve following formulas. Shared math/resourceUnavailable incident, six-language explanation and existing editor recovery; diagnostic tests exclude source. Native bundle and loopback HTTP probes verify zero requests for the mathematical images, with an ordinary-image positive control. Actual host recovery/report activation and VoiceOver remain separate gates. |
| Mathematical source-copy failure at narrow zoom | Real native Space activation with an injected negative copy reply; inline/display formulas in English/German/Arabic at 320 points and 2x page zoom retain exact selectable source, bounded recovery controls and clean export. Real Enter selects all source without replacing the isolated pasteboard. Shared feedback UI is retained; actual report/editor execution and VoiceOver are separate gates. See `copy-failure-recovery.json`. |
| Copy-result live status | Pending, localized failure and success update the same polite status node; failure instructions appear once and successful retry removes recovery UI. Six-language tests plus native failed-copy transport verify the DOM behavior. Actual VoiceOver speech remains unverified. |
| Feedback failures | Injected browser failure preserves same draft; report opt-out, Unicode URL budget, missing store, copyable summary and no recursive feedback verified. |
| CLI | stderr adds actionable input/output guidance and a prefilled report URL with safe summary; no GUI feedback launch. |
| OS windows / extension not invoked / crash before capture | Cannot add a button to code that never runs; Help feedback remains the documented fallback. These are not represented as captured incidents. |

## Remaining release-only gate

If switching the runtime to `app_error.yml`, publish it on the default branch and verify it first. The current verified title/body route does not require that publication. No release, master push, issue reply or done label is included in this task.

## Final refinements

- Quick Look-related reports can add allowlisted registration/enabled/signature/self-test status, explicitly timestamped as a report-time check. Collection is asynchronous with a two-second fallback; late results cannot reopen or replace an already-handed-off report. Timeout and unavailable history are disclosed, and optional user notes remain intact.
- Native notices use vertically arranged actions in narrow previews. Guidance and recovery activation are exercised for every FailureKind, and both native bundles' five language resources are validated. Update report continuations retain the manual download action. Update reports carry the known target version and only relevant language settings.
- Runtime GitHub URL generation handles long Unicode notes within 6000 bytes, explicitly marks omitted content, and retains complete notes locally. Reports with diagnostics excluded still contain a useful task summary.

## Cleanup and compatibility verification

The temporary acceptance install was replaced with the backed-up original 1.36.573 app. Its strict signature is valid and the saved Markdown-editor state matches byte-for-byte. Test-owned last-file/preview-state changes were restored conditionally; other current settings were not overwritten. The preview helper and test host processes were stopped; unsubmitted test GitHub tabs were closed.

Implementation commits: `41d43b7` and `f013440`. Verification branch: `verify/error-feedback-20261018`. Runs: initial [39119222259](https://github.com/xykong/flux-markdown/actions/runs/39119222259), final [39119432970](https://github.com/xykong/flux-markdown/actions/runs/39119432970). Both use the repository's pinned Xcode 16.4 workflow, macOS 11 deployment target and universal arm64/x86_64 packaging. The branch is for validation only; master and releases were not published by this task.

## Document error presenter correction

A direct Foundation bridge probe caught that Swift `RecoverableError` alone did not populate the NSError recovery metadata on this SDK. Added explicit `CustomNSError` userInfo and both synchronous/asynchronous NSObject recovery-attempter overrides. Regression tests inspect the actual NSError options/attempter and verify callback result/context and exactly-once completion; closing does not launch feedback. These tests failed before the correction and passed afterward.

- Final recovery review separates missing renderer resources from a transient render failure: missing files offer downloading/reinstalling the app, with a copy-link fallback if the browser cannot open. Reload recovery reuses retained rendered content directly instead of treating externally loaded disk content as a new SwiftUI model edit.

## Packaging regression

A full staged MacPorts build exposed a YAML-null dependency block after stripping the test target's only Sparkle dependency. The exporter now removes empty dependency blocks. A regression test runs the real export transforms and XcodeGen parser; this check is included in release CI. Document recovery also reports the original read as unrecovered when an alternative/report is chosen, rather than implying that reporting repaired the file.

## Final verified result

- Final product-code commit: `19625b7a117678dfa9c792f2f291821269e2d618`.
- [Final CI run 39120891184](https://github.com/xykong/flux-markdown/actions/runs/39120891184) passed every applicable job: MacPorts export regression, renderer build/tests, real WebKit, macOS 11 native tests, universal Release build, signature/entitlement checks and artifact packaging.
- Local native functional run: 351 passed, no failures. CI executed 351 native tests with zero failures and one expected skip because the adjacent homebrew-tap checkout is absent. Renderer: 42 suites / 374 tests passed. Actual WebKit: all 19 cases passed. Final targeted recovery/supplement checks passed after the last functional refinements.
- Downloaded final CI artifact to `build/feedback-ci-39120891184/`; verified its SHA256, provenance commit and strict deep signature. Host app, Quick Look extension and XPC helper each contain arm64 and x86_64 slices, with macOS 11.0 minimum for both slices.
- Actual staged MacPorts Release build passed after the empty-dependency export fix; `otool` confirms no Sparkle linkage and release-entitlement verification passes. This local no-Sparkle build explicitly targets macOS 12 for the installed Xcode 27 diagnostic toolchain.
- Direct NSError bridge probe passed with the localized recovery label and recovery attempter present. Sync/async recovery callback tests pass; feedback/alternative actions do not falsely report that the original read succeeded.
- Acceptance-only error history was archived under ignored build artifacts and removed from the user's store. Original 1.36.573 installation and its editor association were restored. No release, default-branch push, Issue submission, reporter reply or done label was performed.
- The only commit after the verified product-code revision updates these acceptance records and OpenSpec task status; no application behavior changes are included in that documentation commit.

## Usage statistics preference failure

The shared usage-statistics switch reports persistence failure through
`FailureKind.usageSettings` / `ErrorFeedback`. Recovery retries the explicit
opt-out; guidance explains closing the app/Quick Look and checking disk space.
The switch does not claim the preference was saved on failure. Feedback captures
the preference incident without uploading local telemetry counters or identifiers.

## Arabic coverage (PR #62)

Arabic is covered in both native error/feedback bundles, including usage-statistics failure recovery added on master. Resource parity tests compare Arabic with current English keys; FailureKind title/guidance checks now include all six languages. Renderer feedback recovery/report controls include Arabic. See DEBUG_PR62_ARABIC_RTL.md for regression and CI evidence.

## TSV preview coverage (2026-10-28)

TSV uses the existing read and renderer failure paths. Read failures remain native `ErrorIncident`/`ErrorFeedback` incidents; bounded preview truncation is an inline, non-failure notice and contains no document content in diagnostics. Renderer failures retain the existing recovery/report controls. Automated coverage includes safe TSV rendering, bounded UTF-8 decoding, native file-type registration, and 23 real WebKit cases. Host table/source UI was observed. Signed-install Finder TSV preview and QuickLook-to-host search handoff subsequently passed; error-report submission was not performed. See docs/design/TSV_PREVIEW.md.

## Block copy failures (Issue #65)

`FailureKind.copy` uses the shared native incident registry and validated renderer
`errorFeedback` bridge in both app and Quick Look. Inline failures offer Select
Text, explicit reactivation of Copy, and contextual report/inspection; native
recovery opens the editor (app) or FluxMarkdown (Quick Look). Oversize/missing
bridge/timeout/failed writes never show success, and document text is excluded
from diagnostics. Both native bundles and renderer controls cover all six
languages. See `DEBUG_BLOCK_COPY.md` for clipboard readback, lifecycle, privacy,
export and actual QuickLook acceptance evidence.

## Update diagnostic sessions (2026-11-02)

- Update failures now freeze a typed session in the existing ErrorIncident before the error UI is shown. The public Sparkle check/appcast/download/extraction/install/abort/cycle callbacks record safe stages through os_log and a bounded persisted history (32 events/session, three sessions). Unknown error descriptions are not exported; recognized code-10 descriptions map through an exact allowlist.
- The user-driver and abort callback share an idempotent frozen snapshot. A later check gets a new session; error dialogs retain their original context. Startup errors without a check callback use `observationStarted`, not an invented check event. The existing recovery/report/dismiss UI and diagnostic opt-out remain unchanged.
- Coverage: real Sparkle selector tests, before-acknowledgement capture, repeated real failed checks, persistence/restart, history limits, invalid decoded history and private error rejection. Existing incident/feedback tests and MacPorts export are included.
- Old installed versions can be observed with `scripts/diagnose-update.sh`; `collect-update-evidence.sh --live` forwards to it. System evidence remains outside the normal automatic report, with an allowlisted local ZIP and a separately private raw directory. See `docs/debug/DEBUG_UPDATE_DIAGNOSTIC_SESSION.md` for operating instructions and limits.


Issue 64 actual App menu verification found native overlays missing from WebKit's external AX tree and an untranslated editor caption. NativeMagnifyingWebView now exposes IncidentNotice groups alongside its remote document tree; the App reuses the translated Open in External Editor key. Thirty targeted native tests pass, and actual HTML export on invalid math now exposes the translated recovery and contextual report controls in the external AX tree. This is not VoiceOver speech or report-delivery proof.

## Document path clipboard & Reveal in Finder
File → Copy Document Path (Command-Option-C) uses the focused saved document. Clipboard rejection captures `.copy` before presenting the shared native `ErrorFeedback` recovery/report surface; Retry retains the original URL and diagnostics contain no path. Unicode, spaces and shell punctuation are tested with an isolated pasteboard. No document/non-file URLs disable the action.
File → Reveal in Finder (Command-Option-R), the document toolbar folder button, and the WebView context menu use `DocumentFinderReveal` on the active saved document. Filesystem checks run off the main thread; existing files (including inside hidden directories and symlinks) activate Finder via `NSWorkspace.shared.activateFileViewerSelecting`. If the file was moved or deleted while open, `.link` (`resourceUnavailable`) is captured without any file path in diagnostics and presented via shared `ErrorFeedback` with Finder-specific guidance and an executable **Open Containing Folder** recovery; if opening the containing folder fails, the clipboard is never silently overwritten — instead an explicit user-triggered **Copy Document Path** action verifies pasteboard writes. See [DEBUG_RELOAD_IMAGES_AND_REVEAL_IN_FINDER.md](DEBUG_RELOAD_IMAGES_AND_REVEAL_IN_FINDER.md).
Recent-document reopening retains unavailable entries. Failed opens capture `.fileRead` and present shared native feedback with “Choose Another File”; the action opens the native file picker. The report excludes the document path.

### Full-codebase audit error-feedback surfaces (2026-12-22)
- **GitHub Star reminder (`StarReminderCard`)**: Failed browser opens capture a frozen `.browser` incident via `ErrorFeedback`, keep the card inline, offer verified **Copy Link** (with selectable URL fallback when pasteboard write fails), and provide a direct **Report This Problem** action.
- **Sparkle manual download secondary failure (`AppUpdaterController`)**: Keeps failure feedback in-place with the original frozen update draft, verified link copy with selectable URL fallback, and exactly-once Sparkle acknowledgement.
- **Settings persistence & relaunch (`SettingsView` / `SharedPreferenceStore`)**: Checks `synchronize` before relaunching; persistence failure retains selections and presents contextual recovery/feedback without exiting; relaunch runs asynchronously with bounded timeout.
- **External editor handoff (`DocumentOpenSupport`)**: Verifies `open -t` exit status asynchronously and preserves the original incident with concrete recovery if launch or editor handoff fails.
- **Attachment lifecycle & My Feedback (`IncidentReportWindow`, `FeedbackAttachmentCoordinator`, `FeedbackFollowUpController`, `FeedbackView`, `FeedbackMaterialWindow`)**: Binds uploads to an immutable consent snapshot, disables edits while uploading, clears stale selection on failed replacement, separates `document.txt` from `job.json`, verifies ZIP SHA-256 before POST, exposes all retained upload capabilities in **My Feedback** (**Uploaded Attachments** with **Review…** and **Delete**), reserves URL budget for `Incident: <UUID>`, persists general feedback drafts across close/reopen, checks clipboard write return values across all copy actions, and gates notification deduplication on system acceptance. See [DEBUG_CODEX_FULL_CODE_REVIEW_2026_12_22.md](DEBUG_CODEX_FULL_CODE_REVIEW_2026_12_22.md).

## Promotion source association (implementation in progress)

The host's attribution URL route uses `FailureKind.attribution` and the existing
`ErrorFeedback` recovery/report flow. Retriable network failures retry the same
claim ID; expired/conflicting/invalid capabilities open the fixed promotion page.
The fallback for browser-open failure offers copying that public page link.
Codes, installation IDs and raw claim URLs are excluded from incident payloads.
Opt-out is a normal no-submission state, not a forced settings change.
Translations are present in all six host/Quick Look resource bundles and checked
by `ErrorIncidentTests.testAllIncidentGuidanceHasTranslationsForBothBundles`.
Signed-install interactive acceptance is still pending.

## Inline math spacing (Issue #72)

Inline formula copy actions float below the formula to avoid reserving prose width. Copy-error tools explicitly return to normal flow. Real WebKit spacing/focus and existing native narrow English/German/Arabic recovery checks cover this layout; see `DEBUG_ISSUE_72_MATH_SPACING.md`.


### Display-math follow-up (Issue #72)

Display formula copy actions also float instead of reserving an invisible row. Both inline and display errors return to normal flow. A windowless WebKit matrix verifies display geometry, pending/success states and static error positioning at narrow/wide widths in App/Quick Look rendering contexts with English/Arabic. The display-copy unit regression verifies failed-copy source preservation, retry and disposal. Trusted keyboard/installed-app acceptance was not repeated for this follow-up; see `DEBUG_ISSUE_72_MATH_SPACING.md`.


## 2026-11-17：复现材料与回复提醒

详见 [DEBUG_FEEDBACK_REPRODUCTION.md](DEBUG_FEEDBACK_REPRODUCTION.md)。

| Surface | Recovery / feedback behavior | Evidence / limits |
| --- | --- | --- |
| Mathematical inline errors | Existing editor/reload recovery plus diagnostic-only report, optional reproduction materials, My Feedback | 621 full-renderer Jest tests; per-formula identity and safe range validation; Quick Look installed handoff pending |
| Native error controls / renderer fallback | Existing recovery retained; materials and My Feedback use shared ErrorFeedback | Native ErrorIncident and FeedbackFollowUp tests; pixel capture unavailable |
| Reproduction editor / package failures | Preserve draft, remove resources/use smaller sample/change save location; ZIP remains local until user uploads | arm64 and Intel package probe + system unzip; real GitHub upload pending |
| Issue polling failure / rate limit | Preserve unread state, explicit retry or later check; cannot clear reminders by polling | Injected 304/429/503 and pagination tests; live #73 readback |
| Reply browser-open failure | Keep unread marker, retry or copy exact comment link | Native controller open-injection and persisted-state readback; real system notification click pending |


## 2026-11-17：验收调整——紧凑反馈入口

用户要求错误区域只保留右上角红色“! 反馈”，点击后再展示恢复、报告、复现材料、我的反馈与披露说明。该显式验收要求取代 renderer 的常驻恢复/报告按钮排布；原生渲染失败后备仍保留。详见 [DEBUG_COMPACT_ERROR_FEEDBACK.md](DEBUG_COMPACT_ERROR_FEEDBACK.md)。


## 最终验收方向：原生反馈对话框

点击红色入口直接打开简化原生反馈对话框，移除行内选项面板。入口外观、文字范围、窄窗口和真实聚焦状态新增 WebKit 快照验证；见 DEBUG_COMPACT_ERROR_FEEDBACK.md 的最终交互章节。先前“点击展开旧选项”的记录是已替代方案。


## 自动摘要与默认当前文档

首次打开反馈对话框预填摘要并默认准备当前文档 ZIP，清楚展示排除和准备失败状态；Quick Look 使用受信任 XPC 与私有一次性文件交接快照。详见 [DEBUG_FEEDBACK_AUTOFILL_ATTACHMENTS.md](DEBUG_FEEDBACK_AUTOFILL_ATTACHMENTS.md)。

### Self-hosted feedback attachments (2026-11-17)

The shared native feedback dialog prepares the default document locally. Only explicit Continue uploads it to the independent HTTPS attachment service; a validated receipt and full SHA-256 download check are required before opening GitHub. Failure preserves the dialog and a private restart-recovery journal; retry reconciles the original upload capability. Excluding a document keeps the no-file route. Public download links are protected from URL-budget truncation. Uploaded attachments can be revoked from the same dialog. Native controller/HTTP fixtures cover failure-before-navigation and retry; deployment/public fixture evidence is tracked in `DEBUG_FEEDBACK_ATTACHMENT_UPLOAD.md`.

### Private attachment default (2026-11-17)

New shared feedback dialogs keep the document selected but public sharing unchecked. Private upload receives only a server-verified v2 receipt/reference, never downloads the file and publishes no file URL; public sharing remains an explicit per-report choice with full download verification. Scope mismatches, legacy responses, failed sends and changed drafts fail closed. Both scope and reference are included in restore/budget tests. Backend enforces private GET/HEAD denial even with uploader capabilities, an authenticated SSH export procedure/audit, private lifetime limits and a public-only legacy view. Runtime/UI, real GitHub reference-only form and deployment evidence: `DEBUG_PRIVATE_FEEDBACK_ATTACHMENTS.md`.

### Reading workflow diagram export (2026-11-18)

Diagram copy/save uses the shared native `ErrorIncident.diagramExport` and `IncidentNotice` / `ErrorFeedback` flow. Invalid/unavailable SVG offers Reload File; clipboard/raster failures offer Try Again; file-write failures offer Choose Another Folder. Cancellation has a separate acknowledgement, stale generations cannot show a notice over another file, and retry reuses the captured request. Quick Look save opens the current file in FluxMarkdown and reports handoff only after the launch callback succeeds; a failed handoff offers Open in FluxMarkdown and contextual reporting. Safe diagnostics exclude document paths and SVG contents by default. Native payload/SVG validation, PNG pixel/clipboard/file readback and real Mermaid bridge checks cover the core; installed system save-dialog checks have passed, while the Finder Quick Look handoff boundary is recorded in [DEBUG_READING_WORKFLOW.md](DEBUG_READING_WORKFLOW.md).

Quick Look Markdown truncation uses the shared native incident and reporting actions. Within the app size limit, recovery opens FluxMarkdown. Above the app limit, recovery uses Follow Changes where available or locates the file in Finder for the compact preview. Unit tests cover routing and six-language strings. Finder activation is tracked in [the PR #74 verification record](DEBUG_PR74_QUICK_LOOK.md).

### Native inline notice density

Finder showed the truncation notice while previewing a synthetic 2 MiB file in 1.55.872. Report review, reproduction materials, reply management and delivery instructions occupied several rows over otherwise readable content. The shared native notice must keep recovery, reporting and dismissal visible, put optional actions in one native menu, and expose the report destination and data with accessible help. Verify the layout in wide and narrow viewports and use Finder to distinguish an exact-limit preview from an actually truncated one.

## Quick Look selection-copy failures (PR #75)

The selection toolbar uses the shared inline `copy` incident and validated
`errorFeedback` bridge. An unconfirmed write offers an explicit retry and
the normal Command-C recovery. Oversized formatted selections offer Command-C
without repeating the same oversized request. The diagnostic event excludes
the selection and clipboard payload. Dismissed or replaced selections cannot
revive errors from older clipboard acknowledgements.

In the main app, a failed absolute local image also offers **Choose Image Folder…** beside its feedback action. The existing incident bridge opens the native folder picker. The path is excluded from the bridge message. See [Issue 81 verification](DEBUG_ISSUE_81_ABSOLUTE_IMAGES.md).

### Update recovery panel redesign

The previous `NSAlert` put all diagnostic controls and three full-width actions on
the first screen. Replace it with a compact native recovery panel. The heading
and one line of guidance lead to a single horizontal action row. Keep the
official download as the default action, GitHub feedback as a direct secondary
action, and Escape as a non-destructive dismissal. A collapsed disclosure shows
manual DMG instructions and the shared diagnostic controls. The same frozen
incident drives both the direct report and optional review. Verify the real
panel in light and dark appearance and check localized button lengths, focus,
disclosure and acknowledgement before release.


### Welcome view, URL handoff & external Help links (2026-12-09)

Drop and file-open errors in `WelcomeView` and URL-initiated document open failures in
`AppDelegate.handleURLEvent` now capture `.fileRead` and present shared `ErrorFeedback`
with executable "Choose Another File" recovery instead of raw `localizedDescription` text
or silent dismissal. Unchecked Help, README, Troubleshooting, and Release Notes browser
opens now offer a contextual copy-link fallback if `NSWorkspace.shared.open` fails.
`ErrorFeedback.report` safely dispatches off-main-thread callers to the main queue instead
of trapping on `precondition(Thread.isMainThread)`.

### Language-change automatic relaunch failure (2026-12-10)

`SettingsView.relaunchApp()` checks both `Process.run()` and `/usr/bin/open` exit status.
If automatic relaunch fails, it captures `FailureKind.relaunch` (distinct from `.renderer`)
and presents shared `ErrorFeedback` with an executable **Quit FluxMarkdown** primary action
and contextual reporting across all 6 languages (`testAllIncidentGuidanceHasTranslationsForBothBundles`).

### App-side document open recovery and classification (Issue #84, 2026-12-18)

`DocumentContentTypes` and `DocumentOpenSupport` align `MarkdownDocument.readableContentTypes`
and `WelcomeView.allowedContentTypes` with `Info.plist` (`public.markdown`, `net.ia.markdown`,
all `com.fluxmarkdown.*` UTIs, and regular-file third-party UTIs mapped to supported extensions),
filter package/directory/link/media UTIs and keep `MarkdownDocument.writableContentTypes` narrow,
guard `FileWrapper.isRegularFile` before accessing `regularFileContents`, resolve POSIX symlinks
(`lstat` + `realpath`) and Finder aliases off the main thread in a bounded cycle-checked loop,
preserve wrapped or stripped `DocumentReadFailure` incidents (preventing `.fileTooLarge` downgrade
and offering **Open in External Editor** on the failed target), guard stale callbacks in
`ReadingJourneyStore` and `MarkdownWebView`, and record allowlisted `IncidentReason` values
(`invalidInput`, `resourceUnavailable`, `operationFailed`) without exporting file paths,
filenames, or raw UTIs. Verified with unit tests (`DocumentOpenSupportTests`), a real SwiftUI
`DocumentGroup` probe, and Release CLI symlink PDF export; see
[DEBUG_ISSUE_84_FILE_READ.md](DEBUG_ISSUE_84_FILE_READ.md).

### Multi-encoding document reading and 261 error recovery (Issue #86, 2026-12-21)

`DocumentTextDecoder` adds safe read support for UTF-8 (with BOM stripping), UTF-16/UTF-32
(with BOM and conservative BOM-less UTF-16), and common legacy text encodings (GB18030, Big5,
Shift-JIS, EUC-JP, EUC-KR, Windows-1252, Windows-1251) across `MarkdownDocument`,
`MarkdownWebView.reloadFromDisk`, `PreviewFileReader` (head & tail), `CLIExporter`, and
`FeedbackReproduction`, while rejecting binary files and corrupted/truncated UTF-8 without
mojibake and preserving original bytes in `MarkdownDocument`. Remaining `NSCocoaErrorDomain:261`
failures preserve error code `261` in `DocumentReadFailure`, display encoding-specific localized
guidance in all 6 languages across both bundles (`ErrorIncident.unsupportedEncodingGuidance`),
and offer **Open in External Editor** as the primary recovery action when the target file URL is
known. Verified with `DocumentTextDecoderTests`, full XCTest suite (578 executed, 0 failed),
Release build, standalone scripts, and Release CLI PDF export across 5 encodings; see
[DEBUG_ISSUE_86_ENCODING.md](DEBUG_ISSUE_86_ENCODING.md).
