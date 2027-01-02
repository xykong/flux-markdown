## [Unreleased]
_无待发布的变更_

## [1.69.1363] - 2027-01-02
### Fixed
- **Homebrew upgrades & Quick Look registration when Editor-only Markdown apps leave `.viewer` empty (`editor-restore:-50`)**: When another Markdown editor such as Microsoft Word or Sublime Text owns `.all`/`.editor` for a Markdown UTI while `.viewer` was previously absent (`nil`) with no explicit `LSHandlers` role override, accept FluxMarkdown filling the empty `.viewer` role if LaunchServices rejects assigning the Editor-only app to `.viewer` (`paramErr` `-50` or leaving `.viewer` unchanged) while `.all` and any originally-present sibling role remain preserved—preventing false `editor-restore:-50` / `editor-restore-unconfirmed` rollbacks and automatically self-healing stuck active repair ledgers left by `v1.68.1356`. Thanks to [@watchdealer-pavel](https://github.com/watchdealer-pavel) for the detailed LaunchServices diagnosis in [#91](https://github.com/xykong/flux-markdown/issues/91) and to [@pmcarrion](https://github.com/pmcarrion) for reporting `NSOSStatusErrorDomain:-50` at `editor-restore` in [#92](https://github.com/xykong/flux-markdown/issues/92) (confirmation on the reporter's setup is still pending).
- **Quick Look off-main image analysis concurrency**: Moved blocking local image analysis and image-markup classification off Swift Concurrency's cooperative thread pool onto dedicated bounded GCD queues so stalled network or external volumes cannot starve unrelated tasks on low-core Macs.

## [1.68.1356] - 2027-01-02
### Fixed
- **Homebrew upgrades when FluxMarkdown is the default Markdown app**: Ignore LaunchServices absent-app role fallbacks (such as Xcode or calibre reported for `.editor`/`.viewer` while Homebrew removes `/Applications/FluxMarkdown.app` before running the installer) when `LSHandlers` has no explicit conflicting role preference, automatically self-heal active repair ledgers left by `v1.67.1347` so subsequent upgrades no longer fail with `editor-restore-unconfirmed` or `repair-startup-recovery-unresolved`, and report rollback status accurately in `install-flux-markdown.sh` instead of claiming a previous application was restored when none existed. Thanks to [@MichielMak](https://github.com/MichielMak) for the detailed diagnosis and workaround in [#91](https://github.com/xykong/flux-markdown/issues/91).
- **Xcode 16.4 / Swift 6.1 source build compatibility**: Replaced Swift 6.2-only `weak let` bindings with `weak var` in host and Quick Look sources so source builds (including MacPorts on Xcode 16.4) compile cleanly.

## [1.67.1347] - 2027-01-01
### Added
- **Reveal in Finder**: Open the active saved Markdown file directly in Finder from **File → Reveal in Finder (`⌥⌘R`)**, the document toolbar folder button, or the preview context menu, with off-main-thread file checks and contextual recovery (**Open Containing Folder** or explicit **Copy Document Path**) if the file was moved or removed.

### Changed
- **Minimum system requirement raised to macOS 12 Monterey**: Release builds now target **macOS 12.0+** while continuing to ship as Universal (`arm64` + `x86_64`) binaries for both Apple Silicon and Intel Macs. macOS 11 Big Sur installations remain on `v1.66.973` via Sparkle.

### Fixed
- **Local images, `<picture>`/`srcset`, and HTML/PDF export**: Fixed local image resolution across folders containing `#`/`%`/spaces, query/fragment suffixes (`?raw=true`, `#gh-dark-mode-only`), HTML entities, `file://` URLs, `<picture>`/`<source srcset>` (including filenames containing commas), and BMP images; raised Host App and CLI image budgets to 256 images / 256 MiB while keeping Quick Look bounded at 32 images, 8 MiB each and 8 MiB combined; switched to descriptor-safe `openat`/`O_NOFOLLOW` reading and linear-time single-pass Markdown/HTML image parsing; and moved HTML export image inlining to structured DOM slots so non-image links and code snippets are never altered.
- **Manual Reload (`⌘R`) & live file monitoring**: Fixed manual reload to force a full re-render and refresh edited local images even when Markdown text is unchanged, preserve `forceFullRender` when queued before renderer handshake, report reload completion only after rendering finishes, avoid auto-retry loops on unchanged unreadable files, and close file-monitor descriptor/generation races.
- **Quick Look says why local images are missing**: When Quick Look leaves out a local image, the notice now names the reason it can show: the image is outside your home folder (the only place Quick Look can read), it is given by an absolute path (Quick Look shows document-relative images only), or the file was not found. It previously always pointed to the preview's size limits. **Open in FluxMarkdown** stays the recovery; other cases keep the previous guidance. Contributed by [@ziadulhuq](https://github.com/ziadulhuq) in [PR #85](https://github.com/xykong/flux-markdown/pull/85).
- **Non-UTF-8 text encodings and `NSCocoaErrorDomain:261` recovery**: Added safe read support for UTF-8 (with BOM stripping), UTF-16/UTF-32 (BOM and conservative BOM-less UTF-16), and common legacy text encodings (`Windows-1252`, `Windows-1251`, `GB18030`, `Big5`, `Shift-JIS`, `EUC-JP`, `EUC-KR`) across the host app, live reload, Quick Look preview/Follow, CLI PDF export, and reproduction packaging, while still rejecting binary files and corrupted UTF-8 without mojibake and preserving original bytes on save. Remaining unrecognized-encoding errors now show localized encoding-specific guidance across all 6 languages and offer **Open in External Editor** recovery. Thanks to [@raidianblaster](https://github.com/raidianblaster) for reporting [#86](https://github.com/xykong/flux-markdown/issues/86) (confirmation on the reporter's specific file is still pending).
- **Renderer reliability, source line numbers, RTL/language updates & layout**: Fixed Source View line-number toggling and static source export (excluding deleted diff rows and emitting `no-referrer`/CSP meta tags), dynamic native toolbar width reservation (preventing overlap with the Finder button), live UI language/RTL updates without reopening documents, Safari 14 `structuredClone` and CSS fallbacks, `<picture>` failure-loop prevention, search/zoom/copy fidelity, and YAML frontmatter parsing limits.
- **System appearance sync across window chrome, TOC sidebar & Feature Guide**: Synchronized Host App window/app appearance (`NSWindow`/`NSApp`), dynamic circular toolbar icon colors, `WKWebView` `effectiveAppearance` observation, renderer `prefers-color-scheme` updates (including Source View), dark/light media-query exclusions for `data-theme="light"`, and Feature Guide gesture-hint contrast so switching between System, Light, and Dark modes keeps the titlebar, toolbar buttons, TOC sidebar, and Feature Guide visually consistent. Thanks to [@official-Cromatin](https://github.com/official-Cromatin) for reporting [#89](https://github.com/xykong/flux-markdown/issues/89).
- **Prevent outer viewport horizontal panning and header splitting**: Disabled outer `html`/`body` horizontal overflow and elastic overscroll (`overflow-x: clip; overscroll-behavior: none`) while preserving independent horizontal scrolling inside wide code blocks, tables, math, TSV, and diagram containers so trackpad/Magic Mouse panning and vertical overscroll no longer pull the reading header (`← →` / `Contents`) away from the native toolbar buttons. Thanks to [@official-Cromatin](https://github.com/official-Cromatin) for reporting [#90](https://github.com/xykong/flux-markdown/issues/90).
- **Host app navigation, shortcuts, preferences & recovery**: Fixed symlink-aware relative link resolution, Reading Journey token/cap handling, MRU `Control-Tab` respect for custom macOS shortcuts, user window-drag preservation during launch restoration, multi-process preference dirty-key merging, font-size bounds validation, external editor exit-code checking, and inline contextual feedback for Sparkle manual downloads and GitHub Star reminder failures.
- **Quick Look lifecycle, authenticated XPC handoffs, feedback attachments & telemetry**: Hardened Quick Look preview cancellation/teardown and privacy-safe logging; switched XPC feedback handoffs to short-lived single-use authenticated tokens; bound optional attachment uploads to explicit consent snapshots with ZIP SHA-256 verification and revocation support; compacted follow-up reply history under 8 MiB with main-actor GitHub polling and delivery-confirmed notifications; and enforced 90-day telemetry retention and atomic opt-out gating before upload start.

## [1.66.973] - 2026-12-18
### Fixed
- **Opening Markdown files with third-party UTIs (`NSCocoaErrorDomain:256`)**: Added `public.markdown`, `net.ia.markdown`, and all declared/regular-file Markdown extension UTIs to `MarkdownDocument.readableContentTypes`, `WelcomeView`'s open panel, and `UTImportedTypeDeclarations`, while filtering out package/directory/non-document types, guarding `FileWrapper.isRegularFile` before reading, and keeping `writableContentTypes` narrow. This fixes cases where apps such as Microsoft Word register `public.markdown` without `public.plain-text` conformance—especially on macOS 14—allowing Quick Look to preview a file while the host app previously rejected it with `NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`. Thanks to [@hy200104](https://github.com/hy200104) for reporting [#84](https://github.com/xykong/flux-markdown/issues/84) (confirmation on the reporter's specific file is still pending).
- **Opening symbolic links and Finder aliases**: Resolved POSIX symlinks using kernel `realpath` semantics (including relative paths through symlinked directories with `..`) and Finder aliases in a bounded, cycle-checked off-main-thread loop across Quick Look handoff, Welcome drag-and-drop/picker, **File → Open Recent** (deduplicating reopened alias entries), Reading Journey back/forward navigation, in-document local links, post-update restoration, and CLI `--export-pdf` (while preserving the requested default PDF output location). Also guarded stale navigation/link callbacks, preserved `.fileTooLarge` incidents with **Open in External Editor** recovery, classified document open failures into privacy-safe categories (`invalidInput` / `resourceUnavailable`), and redacted private paths from native debug logs. Thanks to [@hy200104](https://github.com/hy200104) for reporting [#84](https://github.com/xykong/flux-markdown/issues/84).

### Security
- **DOMPurify & dependency updates**: Upgraded `dompurify` to `3.5.1` and patched transitive renderer dependency audit issues.

## [1.65.962] - 2026-12-11
### Added
- **Most-recently-used tab switching**: Press **Control-Tab** / **Control-Shift-Tab** to cycle through tabs in a window in most recently viewed order—keep holding Control to step forward or back through your tab history, release Control to commit, or press **Escape** to return to the starting tab. Positional **Show Previous/Next Tab** remains independent (using **⇧⌘[ / ⇧⌘]** by default while preserving any custom macOS App Shortcuts), and the behavior can be toggled in **Settings → General**. Thanks to [@maprihoda](https://github.com/maprihoda) for requesting this in [#83](https://github.com/xykong/flux-markdown/issues/83).

### Changed
- **Faster startup and smaller app bundle**: Reduced the renderer's eager startup JS+CSS payload by 55% (`1,470 KiB` → `656 KiB`) by lazy-loading Mermaid and its `.woff2`-only KaTeX styles, moving Quick Look Typst transpilation to MathJax 4 SVG, and stripping host-only Typst WASM/font assets from the Quick Look extension (`53 MiB` → `23 MiB`, shrinking the universal app bundle from `112 MiB` to `84 MiB`).
- **Privacy & file-association defaults**: Documented external image loading and optional Vega sample dataset requests in `docs/PRIVACY.md`, and set standard Markdown file associations to `Alternate` rank so FluxMarkdown complements existing Markdown editors cleanly.

### Fixed
- **Reliable PDF export (including Macs without printers)**: Moved WebView PDF printing to a non-blocking modal flow with atomic temporary staging and attached an in-memory CorePrinting generic printer so PDF export works reliably even on Macs with no printer configured.
- **Quick Look & host parity**: Forwarded Mermaid, math, emoji, Typst, and code-highlight theme preferences to Finder Quick Look; fixed `.mmd` wrapping and System Dark Mode in host Source View; scoped Source/Preview mode per document window; fixed Spanish selection and the Mermaid icon in Settings; preserved Quick Look scroll-position saving on dismiss; and synchronized missing localized strings across all 6 languages.
- **Math & renderer fidelity**: Rendered `\boldsymbol{…}` (including bold Greek letters under accents) and `\cancel`, `\coloneq`, and `\eqcolon` in LaTeX math; preserved Mermaid zoom controls during Follow Changes appends; fixed Source View diff highlighting; preserved RTL and dark-mode styling in HTML exports and print output; and fixed Safari 14 / macOS 11 CSS compatibility.
- **Shortcuts, multi-tab sizing & hardening**: Enforced strict modifier matching across renderer and Quick Look keyboard handlers (handling Caps Lock and preventing `Cmd+Option+C`, `Cmd+Shift+[`, or `Ctrl+Tab` cross-fire), prevented startup frame restoration from resizing existing multi-tab windows, fixed a Welcome window startup race, upgraded Quick Look-to-app handoff authentication, hardened private local state writes, and routed Welcome/URL/Help failures through contextual Error Feedback.

## [1.64.942] - 2026-12-04
### Added
- **Start without reopening documents**: Turn off **Reopen previous documents on launch** in **Settings → General** to prevent automatic reopening, including after updates. Recent files, saved reading positions, and Finder Quick Look are unchanged. Thanks to [@4pure](https://github.com/4pure) for requesting this in [#82](https://github.com/xykong/flux-markdown/issues/82).

### Changed
- **Update recovery**: A compact dialog highlights the official download and keeps one-click feedback available. Expand **Installation and Feedback Options** for manual installation instructions and diagnostic controls.

## [1.62.932] - 2026-12-02
### Added
- **Default copy format**: In rendered Markdown, the app and expanded Quick Look can copy a selection as Markdown or plain text with Command-C. Rich text remains the default. Contributed by [@Schnee013](https://github.com/Schnee013) in [PR #80](https://github.com/xykong/flux-markdown/pull/80).

### Fixed
- **Copying selections as Markdown**: Preserve the original spacing between blocks, including headings immediately followed by paragraphs and multiple blank lines. Partial headings and quotes retain their Markdown markers. Contributed by [@Schnee013](https://github.com/Schnee013) in [PR #80](https://github.com/xykong/flux-markdown/pull/80).

## [1.61.923] - 2026-12-02
### Fixed
- **Local images in the app**: Images referenced by absolute paths inside the Markdown document’s folder now load. For images stored elsewhere, use **Choose Image Folder…** beside a failed image to grant access for the open document. Thanks to [@sergiomanr](https://github.com/sergiomanr) for reporting [#81](https://github.com/xykong/flux-markdown/issues/81).

## [1.60.918] - 2026-11-24
### Fixed
- **Copying from Source View**: Preserve line breaks when pasting Markdown source into rich-text editors. Source selections copy as plain text, including across CRLF lines and file diffs. Thanks to [@Schnee013](https://github.com/Schnee013) for reporting and contributing the fix in [PR #78](https://github.com/xykong/flux-markdown/pull/78).
- **Selecting text in Finder Quick Look**: Drag to select without moving the preview window, use double- and triple-click text selection, and keep the copy toolbar available after a drag ends at the edge of the preview. Thanks to [@Schnee013](https://github.com/Schnee013) for reporting and contributing these changes in [PR #79](https://github.com/xykong/flux-markdown/pull/79).

## [1.59.907] - 2026-11-22
### Fixed
- **Source view copying**: Preserve Markdown blank lines when copying a selection, including with Quick Look’s plain-text and Markdown copy actions. Thanks to [@Schnee013](https://github.com/Schnee013) for reporting and contributing the WebKit fix in [PR #77](https://github.com/xykong/flux-markdown/pull/77).

## [1.58.899] - 2026-11-20
### Added
- **Copy selected text in Quick Look**: In Finder's expanded Quick Look preview, a small toolbar beside a selection copies it as plain text (⧉) or as Markdown (MD) with one click, which also works in hosts that never pass a right-click to the preview. The selection menu adds Copy as Markdown directly after Copy; Command-C keeps the standard copy. Each copy reports how many lines were copied and in which format. Wholly selected blocks preserve their Markdown source where it can be pasted on its own. Partial selections preserve formatting and links, reference links keep their destinations, and embedded images use their original relative path. Based on [PR #75](https://github.com/xykong/flux-markdown/pull/75) by [@ziadulhuq](https://github.com/ziadulhuq).

### Fixed
- **Quick Look input after Speech**: The preview's selection menu shows Start Speaking and Stop Speaking directly instead of in a Speech submenu. After any submenu of that menu opened, Quick Look sent later clicks to the preview without a position and stopped passing drags and scrolls until the preview was closed. Based on [PR #75](https://github.com/xykong/flux-markdown/pull/75) by [@ziadulhuq](https://github.com/ziadulhuq).
- **Quick Look selection after reopening**: When a preview reopened at the last reading position, the screen could keep an older scroll position than the page, so a new selection started a line or two above the pointer. The preview now makes the screen take the page's position after restoring it and when it appears. Based on [PR #75](https://github.com/xykong/flux-markdown/pull/75) by [@ziadulhuq](https://github.com/ziadulhuq).
- **Quick Look full screen**: Toolbar buttons and notices keep the chosen theme when Quick Look switches its own window to a dark or translucent style, so they no longer vanish over a light page. Based on [PR #75](https://github.com/xykong/flux-markdown/pull/75) by [@ziadulhuq](https://github.com/ziadulhuq).
- **Notice colors**: Error and size-limit notices follow the preview's theme when it differs from the system setting or changes. Based on [PR #75](https://github.com/xykong/flux-markdown/pull/75) by [@ziadulhuq](https://github.com/ziadulhuq).
- **Quick Look Follow Changes**: Paused Follow has a distinct button and shows when new content is waiting. Use the button to resume or double-click to stop. Based on [PR #76](https://github.com/xykong/flux-markdown/pull/76) by [@ziadulhuq](https://github.com/ziadulhuq).

## [1.57.885] - 2026-11-19
### Added
- **Follow Changes in Quick Look**: Follow the end of a growing Markdown file from the expanded Finder Quick Look toolbar. Scrolling up or selecting text pauses Follow. Resuming refreshes the file and returns to the end. Based on [PR #74](https://github.com/xykong/flux-markdown/pull/74) by [@ziadulhuq](https://github.com/ziadulhuq).
- **Large files in Quick Look**: Preview up to 2 MiB of Markdown, from the beginning or, with Follow enabled, from the end. Tail windows retain file line numbers. An incomplete preview offers an action suited to the current view and file size. TSV previews retain their existing limit.
- **Progressive Quick Look rendering**: Large previews can display the beginning or end first, then add the remaining rendered blocks in batches. Markdown links, footnotes and other definitions resolve across the entire preview window.

### Fixed
- **Native preview notices**: Keep recovery, reporting and dismissal visible. Move report review, attachments and reply management into Feedback Options.

## [1.55.872] - 2026-11-18
### Fixed
- **Reading zoom on older WebKit**: Keep reading anchors and diagram zoom centered on the correct point on macOS versions that report CSS zoom coordinates differently.
- **Compact diagram controls**: Keep diagram buttons and the More menu at a uniform compact height; isolate them from Markdown details margins and focused-view button styles across document zoom levels.
- **Diagram smart zoom reset**: Double-tap with two fingers over a Mermaid or standalone SVG diagram to restore its local 100% scale while preserving the document zoom; the same gesture over body text resets the document zoom.
- **Mermaid gestures and File menu**: Pinch the diagram under the pointer without resizing surrounding text; keep diagram controls at a stable size, share continuous scales with their buttons, and prevent automatic fitting from cancelling reading zoom. Remove duplicate native Open/Open Recent entries while preserving durable recent-file history.
- **Reading zoom**: Keep the outline and controls at a stable size while pinch, keyboard and Command-scroll zoom only the reading column. Preserve the text under the gesture throughout reflow, share the same 50–300% scale and reset across controls, and avoid multiplying PDF print size by the reading zoom twice.

### Changed
- **Feedback attachment privacy**: When continuing to GitHub with a document attached, upload it privately by default and include a reference in the report. Public download links require an explicit choice.
- **Prefilled feedback and current-document attachment**: Restore an editable automatic issue summary and select the current document snapshot by default, preparing a reviewable ZIP locally with an opt-out. Quick Look transfers the snapshot to the host through a bounded private handoff; GitHub attachment upload and final publication remain explicit user actions.
- **Inline error feedback**: Show one compact red Feedback entry in the error region’s upper-right corner; open a focused native feedback dialog on activation, with optional notes/materials and collapsed diagnostics. Failed formulas no longer show a competing hover-copy button over the feedback entry; copying valid formulas remains available.

### Added
- **Reading workflow**: Show scoped zoom feedback and gesture help, inspect diagrams in a focused fit/100% view, navigate back/forward across outline jumps and local document links, restore per-file semantic reading positions and document zoom, and copy/save standalone diagram PNG/SVG files with native confirmation and recovery. Quick Look hands file saving to the host app.
- **Feedback reproduction packages**: Review and edit a failed formula fragment, choose a complete document and referenced local resources, and save a bounded ZIP for attachment on GitHub. Mathematical reports now distinguish failure categories and preserve per-formula incident identity. Thanks to [@syutheoria](https://github.com/syutheoria) for the report in [#73](https://github.com/xykong/flux-markdown/issues/73) that exposed the missing reproduction context; the reported formula failure itself is still under investigation.
- **Issue reply reminders**: Track verified submitted Issues, retain unread replies across restarts, and open each exact new comment when its reminder is clicked. App-running checks, optional system notifications and manual Issue linking are available in My Feedback.

## [1.51.834] - 2026-11-15
### Fixed
- **Display math spacing** (#72): Remove the extra blank row reserved by hidden formula copy controls above displayed equations, preserving normal formula margins and copy-error recovery. Thanks to [@avdbauw](https://github.com/avdbauw) for reporting the [follow-up in #72](https://github.com/xykong/flux-markdown/issues/72#issuecomment-6880530545).

## [1.50.828] - 2026-11-13
### Fixed
- **Inline math spacing** (#72): Keep formula copy controls out of the text flow so hidden buttons do not leave a gap before the following words. Keyboard access and inline copy-error recovery remain available. Thanks to [@avdbauw](https://github.com/avdbauw) for reporting [#72](https://github.com/xykong/flux-markdown/issues/72).

## [1.49.823] - 2026-11-12
### Fixed
- **Editor-style file links** (#71): Open local links that carry an editor-style `path:line[:column]` suffix, such as `/path/File.java:57` or `notes.md:12`, at the file that exists instead of reporting a failed destination or leaving the link inert; Markdown and TSV targets also jump to that source line. The copy-link recovery now copies a plain path for local files, and the notice explains that the target may be missing from this Mac or resolved relative to the document. Thanks to [@creamJelly](https://github.com/creamJelly) for reporting [#71](https://github.com/xykong/flux-markdown/issues/71).

## [1.48.816] - 2026-11-11
### Fixed
- **Quick Look selection copying**: Restore Command-C for selected text in Finder's ordinary rendered and source previews, while leaving focus assignment to AppKit. Full-screen Command-C remains limited and may copy Finder filenames; use the selection's context-menu Copy action in that mode. Thanks to [@Schnee013](https://github.com/Schnee013) for reporting and implementing [#70](https://github.com/xykong/flux-markdown/pull/70).

## [1.47.799] - 2026-11-08
### Fixed
- **Referenced SVG sizing**: Keep percentage-width SVG images within their drawing dimensions and readable text scale on wide/fullscreen windows, center standalone diagrams in the reading column, and preserve inline icons, explicit alignment and exported layout.
- **Recent documents**: Keep app-owned recent-document history across development signing changes and upgrades, migrate available system history, preserve temporarily unavailable files, and honor explicit clearing. System history already invalidated before migration cannot be recovered.
- **Mermaid sizing**: Cap automatic diagram labels at body-text size and fit available width instead of stretching small diagrams across wide windows.

### Added
- **Copy document path**: Copy the active saved document's plain filesystem path from the File menu or with Command-Option-C, including Unicode and spaces.
- **Per-diagram zoom**: Mermaid and standalone SVG images share localized zoom-out/reset/zoom-in controls on hover or keyboard focus. Each diagram scales independently, with local scrolling when enlarged; controls are excluded from copying, search and exports.

## [1.46.779] - 2026-11-08
### Fixed
- **Letter sequence typography** (#68): Preserve `(c)` / `(C)` after matching `(b)` / `(B)` sequence markers, including across paragraphs, list items and inline formatting. Independent copyright abbreviations and other smart typography retain their existing behavior. Thanks to [@lgsoltek](https://github.com/lgsoltek) for reporting [#68](https://github.com/xykong/flux-markdown/issues/68) and suggesting automatic sequence detection.

## [1.45.774] - 2026-11-07
### Added
- **Lightweight Markdown extensions** (#64): Render definition lists, document-scoped abbreviation titles and `++inserted text++`, preserving code literals and semantic HTML/PDF output. This addresses the first non-math compatibility batch, not all dialects in the supplied corpus. Thanks to [@MxJ24](https://github.com/MxJ24) for the feedback in [#64](https://github.com/xykong/flux-markdown/issues/64).
- **Quick Look diagnostic session**: Collect one bounded self-test/Finder comparison into a local, allowlisted ZIP without repairs or uploads. Trace dedicated test fixtures by extension identity, request and preview mode; keep missing evidence and user-observed outcomes separate. Supports investigation of #58 and the historical #49 report without claiming either root cause is fixed. Thanks to [@ajeantt12](https://github.com/ajeantt12) for the feedback in [#49](https://github.com/xykong/flux-markdown/issues/49). Thanks to [@DevJayHay](https://github.com/DevJayHay) for the feedback in [#58](https://github.com/xykong/flux-markdown/issues/58).

### Fixed
- **Runtime dependency security**: Update DOMPurify to 3.4.17 and markdown-it to the compatible 14.3.3 patch; runtime npm audit reports no findings at verification.
- **RTL contents**: Follow each heading’s own text direction for contents alignment, indentation and the active marker, independently of interface language. Give Arabic/Hebrew-only headings nonempty, unique navigation targets while preserving existing nonempty anchors.
- **Quick Look self-test accuracy**: Require the expected extension executable, version and build, plus a completed current render with visible test content. Other app copies, missing/error output, hidden content and stale/source-mode renders no longer qualify as a verified preview. This improves diagnostics; it does not establish a fix for the unresolved Finder fallback reports #49/#58.

## [1.44.761] - 2026-11-06
### Fixed
- **Automatic update startup**: Upgrade Sparkle to 2.9.3 so an on-demand progress helper is actively woken after submission, preventing the reproduced `4005 → 10` agent-connection timeout tracked in [#61](https://github.com/xykong/flux-markdown/issues/61). Existing installations whose old updater already fails need a manual DMG or Homebrew upgrade first. Thanks to [@aFakeRobot](https://github.com/aFakeRobot) for the feedback in [#61](https://github.com/xykong/flux-markdown/issues/61).

## [1.43.755] - 2026-11-05

### Added
- **Expanded mathematics**: Support parenthesis/bracket math delimiters, `math` fences, selected AMS equation environments and presentation MathML, alongside dollar-delimited formulas. Addresses the test corpus in [#64](https://github.com/xykong/flux-markdown/issues/64). Thanks to [@MxJ24](https://github.com/MxJ24) for the feedback in [#64](https://github.com/xykong/flux-markdown/issues/64).
- **Equation navigation and source**: Add document-scoped numbering, labels, forward references, explicit/starred tags, formula-source search and source copying.

### Fixed
- **Reading and export**: Keep oversized formulas locally scrollable under native zoom, preserve mathematical direction in RTL documents, and retain vector mathematics and equation links in exports.
- **Mathematical failures**: Preserve source and reject incomplete mathematical exports. Explain unsupported image-backed MathML, and keep copy recovery usable in narrow previews with localized live status messages.

## [1.42.645] - 2026-10-29
### Added
- **Copy code and quotes**: Copy ordinary code blocks, blockquotes and GitHub alerts in FluxMarkdown and full Finder Quick Look. Preserve code indentation and line breaks, and copy quotes as readable plain text without Markdown quote markers. Thanks to [@angedell](https://github.com/angedell) for [#65](https://github.com/xykong/flux-markdown/issues/65); implemented in [#66](https://github.com/xykong/flux-markdown/pull/66).
- **Hover copy controls**: Reveal copy buttons on hover or keyboard focus, then fade them out after a short delay. Keep copy feedback and recovery actions visible. Enabled by default, with an opt-out under Settings → Rendering; existing opt-outs are preserved. Compact Finder previews and HTML/PDF exports remain free of copy controls.

### Changed
- **Settings layout**: Move usage-statistics sharing and GitHub support reminders to the bottom of the Appearance settings page.

### Fixed
- **Typst setting**: Display Typst source as ordinary code when Typst rendering is disabled instead of leaving a loading placeholder.

## [1.41.635] - 2026-10-28
### Added
- **TSV table previews**: View `.tsv` files as tables in Finder Quick Look and FluxMarkdown, with source view, text selection, search handoff, themes and export support. Preserve empty cells and keep the first record as data.
- **Bounded table viewing**: Limit TSV previews to 500 KiB, 1,000 rows, 100 columns and 20,000 cells, with explicit truncation notices in previews and exports. UTF-8 and LF/CRLF/CR are supported; quotes, HTML and formulas remain literal text. Initial host-app opening still uses the system-provided full file buffer.

### Fixed
- **MacPorts installation**: Use the Xcode PortGroup and preserve versioned source-archive paths for the MacPorts package.

## [1.40.622] - 2026-10-26
### Added
- **Arabic interface**: Add Arabic localization and right-to-left interface text in the app and Quick Look, keeping documents, code and math in their appropriate reading direction. Thanks to [@abdelhaqelamraoui](https://github.com/abdelhaqelamraoui) for [#62](https://github.com/xykong/flux-markdown/pull/62).

### Fixed
- **RTL layout**: Preserve physical Left/Right contents positions, search centering and native toolbar spacing when switching interface languages. Include Arabic translations for usage statistics and contextual error recovery.
- **Settings layout**: Give translated sidebar labels enough space and prevent restoring the window below its supported minimum size.

## [1.39.614] - 2026-10-26
### Fixed
- **Relative HTML images** (#63): Preserve directory-based relative image and link URLs during HTML sanitization. The reported pure-Markdown image failure still requires affected-file/environment evidence. Thanks to [@zhengcan](https://github.com/zhengcan) for the feedback in [#63](https://github.com/xykong/flux-markdown/issues/63).

## [1.38.608] - 2026-10-26
### Fixed
- **Quick Look statistics**: Send queued usage through the authenticated helper when the preview host blocks direct networking, without requiring the main app to open. Preserve shared hourly throttling and opt-out.
- **Telemetry time**: Send Unix-second upload and UTC-day timestamps, independent of user timezone or daylight saving time. Preserve existing counters and compatibility with earlier uploads.
- **Updater configuration**: Use Sparkle's direct installer launcher for the non-sandboxed host app and remove obsolete installer sandbox exceptions. The reported update failure in #61 still needs confirmation on the affected machine. Thanks to [@aFakeRobot](https://github.com/aFakeRobot) for the feedback in [#61](https://github.com/xykong/flux-markdown/issues/61).
- **Update failure guidance**: Offer the official download page, explain manual DMG installation, and tell users how to report a persistent failure. Provide a copyable download link if the browser cannot open. Localized in English, Simplified Chinese, German, French, and Spanish.
- **Update failure reporting**: Connect diagnostics to Sparkle's actual abort callback and exclude normal no-update/cancellation outcomes.
- **Local images**: Allow referenced images up to the existing 8 MiB document resource budget, so the README demo GIF is no longer blocked by the previous 2 MiB per-image limit.

### Added
- **Timezone statistics**: Include the system IANA timezone once per usage upload, with no redundant UTC offset. Preserve UTC daily counters and count participating installations once by their latest reported timezone in a selected interval.
- **Usage statistics**: Optional daily usage statistics, enabled by default with a direct opt-out. Count reading time and document views by UTC date, app/macOS version and App/Quick Look source; never collect document names, paths or contents. Persist cumulative counters and upload at most hourly while in use, with offline retry and duplicate-safe analysis.
- **Contextual error feedback**: Offer recovery actions and one-click prefilled GitHub reports from app, Quick Look and renderer errors. Capture bounded, privacy-filtered error-time diagnostics; allow optional review/exclusion and copy/save fallback. Native recovery remains available when WebKit cannot render.
- **Update diagnostics**: Include the latest update failure's timestamp, versions, and underlying error codes in issue reports and application logs, without retaining private paths or error descriptions.

## [1.36.582] - 2026-10-18
### Fixed
- **Localization** ([#60](https://github.com/xykong/flux-markdown/issues/60)): Localize reload and reset-zoom feedback in both the app and Quick Look instead of always displaying Chinese. Thanks to [@ziadulhuq](https://github.com/ziadulhuq) for the report.
- **Interface translations**: Add missing English, Simplified Chinese, German, French and Spanish strings for Quick Look toolbar controls and notices, Typst and Finder preview settings, and search controls and errors. Localize the help dialog accessibility label.
- **Renderer messages**: Localize Typst loading and error messages, Mermaid syntax errors and source disclosure, GraphViz error headings and empty-source notices, and preview/source rendering error headings.

## [1.36.573] - 2026-10-16
### Fixed
- **Window sizing**: Preserve the current App window width and height when dragging a document between displays with different scaling or usable areas; only the window origin follows the drag.

## [1.36.568] - 2026-10-16
### Fixed
- **QuickLook local images** (#59): Restore portable read-only access for referenced images in the user home folder; retain image limits and report actual read failures. Locations outside the home directory still depend on host/system permissions. Thanks to [@ziadulhuq](https://github.com/ziadulhuq) for the feedback in [#59](https://github.com/xykong/flux-markdown/issues/59).
- **Incomplete previews**: Keep a persistent native notice when a document exceeds the 500 KiB QuickLook limit, even when truncation occurs inside a code block or image URI.

### Added
- **QuickLook troubleshooting**: Add an actual preview self-test and registration diagnostics to issue reports; distinguish registration repair from verified rendering. The original fallback reports #49/#58 still require confirmation on affected systems. Thanks to [@ajeantt12](https://github.com/ajeantt12) for the feedback in [#49](https://github.com/xykong/flux-markdown/issues/49). Thanks to [@DevJayHay](https://github.com/DevJayHay) for the feedback in [#58](https://github.com/xykong/flux-markdown/issues/58).

## [1.36.561] - 2026-10-16
### Fixed
- **Reading width**: Let Markdown and wide tables use the full available window width in App and QuickLook, with modest margins and space reserved only for the open contents sidebar.

## [1.36.556] - 2026-10-12
### Added
- **Star reminders**: Offer an optional, nonmodal support invitation after seven days and three active reading dates. Retry after 14 days, then every 30 days while enabled; preserve cooldowns across upgrades, stop after a successful support link handoff or opt-out, and provide a settings switch. QuickLook remains free of proactive prompts.
- **Project support**: Add localized GitHub Star links to the welcome page, Help menu and App/QuickLook feature guide. Open the repository in the default browser, including a trusted fixed-target launcher for QuickLook.

## [1.35.547] - 2026-10-12

### Changed
- **Contents appearance**: Blend docked navigation into the reading surface with a fading separator, quieter chapter highlights and circular controls; soften the narrow-window panel edges.

## [1.35.539] - 2026-10-11

### Fixed
- **Document safety**: Prevent scripts and unsafe links embedded in Markdown HTML or generated diagrams from executing, while preserving passive HTML, task lists and formulas.
- **Live previews**: Keep the latest document when asynchronous rendering finishes out of order. Preserve external file updates when switching source/preview or changing display settings, and keep search results synchronized.
- **Mixed-diagram output**: Preserve native Typst SVG glyphs and prevent its styles from hiding Graphviz labels; show rendered Typst formulas outside code-block containers.
- **Math and diagrams**: Restore native Typst rendering with bundled offline WASM and fonts; fix Emoji rendering after KaTeX is disabled.
- **Exports**: Wait for diagrams, fonts and images before exporting. Report missing resources and timeouts instead of silently creating incomplete output.
- **Local files**: Preserve valid UTF-8 when truncating large QuickLook previews; load file changes asynchronously and enforce consistent local-image limits.

### Changed
- **Rendering**: Reuse one Markdown parse for the contents outline and rendered document; load Mermaid only when needed.
- **Dependencies**: Update runtime and test dependencies to resolve all reported npm audit findings at release verification.
- **Offline resources**: Native Typst fonts and WASM are now included in the app, increasing download/install size. QuickLook retains its lightweight math path.

## [1.35.525] - 2026-10-10

### Fixed
- **Homebrew upgrades** (#53/#55): Preserve an explicit FluxMarkdown editor preference while Homebrew temporarily removes the previous application. Avoid mistaking LaunchServices' temporary Xcode fallback for the user's choice, while retaining registration failure checks and rollback. Thanks to [@marshalfevzi](https://github.com/marshalfevzi) for the feedback in [#53](https://github.com/xykong/flux-markdown/issues/53). Thanks to [@dlaporte](https://github.com/dlaporte) for the feedback in [#55](https://github.com/xykong/flux-markdown/issues/55).

## [1.35.521] - 2026-10-10

### Added
- **Positioned document links** (#52): Open source lines or heading fragments through markdownpreview URLs, including already-open documents and original line numbers after front matter. Thanks to [@Baggydawg](https://github.com/Baggydawg) for the feedback in [#52](https://github.com/xykong/flux-markdown/issues/52).
- **Reading status**: Show the current chapter path and scroll position in spare toolbar space, with responsive truncation, QuickLook filenames and brief content-update notices.
- **Contents sidebar** (#50): Reserve space beside wide previews for a persistent directory. Keep docked preferences separate from temporary narrow-window navigation; selecting a heading closes the narrow overlay. Choose a persisted left/right directory position with its entrance on the same side. Place right-side contents controls beside the existing top tools with a small gap, retain a centered floating search panel without document reflow, and omit controls and spacing from printed/exported output. Thanks to [@dethpickle](https://github.com/dethpickle) for the feedback in [#50](https://github.com/xykong/flux-markdown/issues/50).
- **Quick Look recovery** (#49): Add a registration/priority repair action that preserves existing Markdown editor handlers and reports failures. Thanks to [@ajeantt12](https://github.com/ajeantt12) for the feedback in [#49](https://github.com/xykong/flux-markdown/issues/49).
- **Feedback diagnostics**: Keep the latest 200 settings changes without time expiration and prepare reviewable bug reports.


### Fixed
- **YAML date values** (thanks [@xluffy](https://github.com/xluffy), [#56](https://github.com/xykong/flux-markdown/pull/56)): Display dates in metadata fields, arrays and nested values.
- **Homebrew installation** (#53/#55): Prepare a vendor installer with checked registration and rollback, replacing deprecated flight hooks when the new package is published. Thanks to [@marshalfevzi](https://github.com/marshalfevzi) for the feedback in [#53](https://github.com/xykong/flux-markdown/issues/53). Thanks to [@dlaporte](https://github.com/dlaporte) for the feedback in [#55](https://github.com/xykong/flux-markdown/issues/55).
- **Quick Look search alternative** (#54): Use the preview search button to open the current document with focused, editable search in FluxMarkdown. Repeated requests retain the query and inherit the preview display and window position. Direct Command-F inside Finder Quick Look remains constrained by the system; Command-F works in the standalone app. Thanks to [@milstev](https://github.com/milstev) for the feedback in [#54](https://github.com/xykong/flux-markdown/issues/54).
- **Bare URL links** (#51): Recognize plain HTTP/HTTPS references as clickable links in the app and Quick Look while preserving code literals and explicit Markdown links. Thanks to [@arman29-dev](https://github.com/arman29-dev) for the feedback in [#51](https://github.com/xykong/flux-markdown/issues/51).
- **Quick Look full-screen scrollbar gestures**: Prevented Quick Look's double-click interception from blocking WebKit's native pan recognizer when dragging the full-screen document scrollbar.
  - Three-finger scrollbar drags can now yield to native WebKit scrolling without leaving subsequent trackpad scrolling unresponsive.

## [1.34.475] - 2026-08-14

### Fixed
- **App full-screen linked documents**: Prevented local Markdown links opened from a full-screen App window from flashing and then shrinking into a window-sized area inside the full-screen tab.
  - Startup frame restoration now recognizes the entire full-screen tab group and cancels delayed windowed-frame applications after a document joins it.
  - Full-screen transitions and full-screen tab geometry no longer overwrite the saved windowed document frame.

## [1.34.471] - 2026-08-12

### Fixed
- **Quick Look full-screen scrolling**: Restored smooth two-finger scrolling in Finder Quick Look full screen by removing the renderer's blocking wheel-event bridge and handling pinch magnification natively.
  - Kept standalone app scrolling, Command-scroll zoom, two-finger double-tap reset, and Mouseless-style synthesized scrolling working.
  - Prevented Quick Look full-screen dimensions from overwriting the saved windowed preview size.
- **Quick Look system appearance in full screen**: Kept System appearance aligned with the macOS Light/Dark setting when Finder's remote full-screen host uses a dark presentation appearance.
  - Applied the resolved appearance directly to both the native preview container and `WKWebView`, keeping renderer themes and CSS media queries consistent.

## [1.34.464] - 2026-07-20

### Fixed
- **Local HTML images**: Rendered raw HTML `<img>` elements that reference local files, including explicitly referenced parent-directory paths such as `../assets/avatar.png`, in the standalone app, Quick Look, and CLI PDF export.
  - Local image access remains restricted to the Markdown file's directory plus exact image files referenced by the current document; unreferenced traversal and symlink escapes remain blocked.
  - The yellow missing-image appearance is now applied only after an actual image load failure.

## [1.34.459] - 2026-07-17

### Fixed
- **Mermaid Gantt task labels**: Preserved visible colons inside Gantt task labels without confusing them with Mermaid's task-metadata delimiter.
- **Markdown paragraph line breaks** (#38, thanks [@timokox](https://github.com/timokox)): Reflowed single source line breaks within paragraphs while preserving explicit hard breaks written with two trailing spaces ([#39](https://github.com/xykong/flux-markdown/pull/39)). Thanks to [@hynek](https://github.com/hynek) for the feedback in [#38](https://github.com/xykong/flux-markdown/issues/38).
- **Standalone app toolbar visibility** (#44): Fixed toolbar controls becoming invisible when the selected Markdown preview appearance differs from the macOS window appearance. Thanks to [@hzt384232274](https://github.com/hzt384232274) for the feedback in [#44](https://github.com/xykong/flux-markdown/issues/44).

## [1.34.449] - 2026-06-29

### Fixed
- **QuickLook renderer loading** (#48): Fixed blank or fallback QuickLook previews by loading bundled renderer assets through a `WKURLSchemeHandler` custom scheme instead of relying on sandboxed `file://` module loading. Thanks to [@echoparkbaby](https://github.com/echoparkbaby) for the feedback in [#48](https://github.com/xykong/flux-markdown/issues/48).
  - The standalone app, QuickLook extension, and PDF exporter now share the same bundled renderer loading path.
  - Release builds now use release-only entitlements, and the release verifier rejects debug-only entitlements or build-machine home paths.
- **QuickLook startup appearance** (#47): Fixed the initial QuickLook preview background matching neither Light nor Dark Mode during renderer startup. Thanks to [@t-hayash](https://github.com/t-hayash) for the feedback in [#47](https://github.com/xykong/flux-markdown/issues/47).
- **Keyboard zoom shortcuts** (#45): Added working `Cmd+=` / `Cmd+-` zoom shortcuts in the standalone app and QuickLook preview. Thanks to [@hzt384232274](https://github.com/hzt384232274) for the feedback in [#45](https://github.com/xykong/flux-markdown/issues/45).
- **iA Writer Markdown type support** (#40): Added the `net.ia.markdown` UTI to the app and QuickLook extension file type declarations. Thanks to [@patro85](https://github.com/patro85) for the feedback in [#40](https://github.com/xykong/flux-markdown/issues/40).
- **Homebrew tap validation** (#46): Documented Homebrew trust instructions and moved the official cask draft out of the live tap casks so tap validation is not broken by the submission draft. Thanks to [@vnl](https://github.com/vnl) for the feedback in [#46](https://github.com/xykong/flux-markdown/issues/46).
- **Toolbar button visibility** (#44): Covered the native adaptive toolbar controls with regression tests so toolbar buttons stay visible across appearances. Thanks to [@hzt384232274](https://github.com/hzt384232274) for the feedback in [#44](https://github.com/xykong/flux-markdown/issues/44).

## [1.34.445] - 2026-06-03

### Added
- **MDC QuickLook support** (#41, thanks [@marko-cancar](https://github.com/marko-cancar)): Added `.mdc` to the supported Markdown-family file types so Finder QuickLook, the standalone app, and the documentation all recognize AI instruction/rules files.

### Fixed
- **QuickLook local images**: Fixed relative local images failing inside QuickLook previews under the app sandbox.
  - QuickLook now safely inlines supported sibling image assets for Markdown rendering.
  - The renderer applies inline image data only to Markdown image tokens, avoiding accidental replacements in code, text, or links.
  - `local-md://` fallback reads now enforce base-directory containment for traversal, encoded traversal, and symlink escape paths.
- **Development QuickLook installs**: Fixed development install signing so QuickLook entitlement paths expand the current home directory before re-signing nested extension code.

### Tests
- **Finder pane preference isolation**: Isolated Finder pane preview tests from the real user preference store so automated runs no longer inherit local settings.

## [1.33.436] - 2026-06-02

### Fixed
- **Toolbar button feedback and QuickLook clicks**: Unified the standalone app and QuickLook toolbar controls on shared native circular AppKit buttons, restored reload/reset zoom feedback tips, and fixed QuickLook toolbar clicks that could pass through to the preview web view.
  - Standalone app reload/reset tips now appear in the historical upper-center position with a light rounded card.
  - QuickLook reload/reset actions now reuse the native toast feedback path.
  - Offset QuickLook toolbar buttons now convert hit-test coordinates correctly before dispatching actions.
- **Development install QuickLook registration**: Fixed local `make install` / `make install-debug` re-signing stripping the QuickLook extension sandbox entitlement, which caused PluginKit to reject `MarkdownPreview.appex` with "plug-ins must be sandboxed". Development installs now sign nested code explicitly with the correct entitlements and release DMGs verify the QuickLook sandbox entitlement after packaging.
- **App window restore stability**: Improved standalone app window size restoration by validating restored frames against visible screens, ignoring transient accessory windows during startup, and using saved document dimensions before SwiftUI applies fallback sizing.

### Added
- **Development display version marker**: Local development installs now show an `-dev-<timestamp>` display version in both the standalone app and QuickLook preview, making it easier to distinguish installed development builds from released builds.

## [1.32.427] - 2026-05-13

### Added
- **Typst math rendering** (#36, thanks [@Killer545537](https://github.com/Killer545537)): Added support for `typst` and `typst-math` fenced code blocks in Markdown previews.
  - QuickLook and Finder previews use lightweight `tex2typst` transpilation through the existing KaTeX renderer.
  - The standalone app can use the lazy-loaded `typst.ts` WASM renderer for higher-fidelity SVG output, with transpilation fallback.
  - Added an `enableTypst` preference, Settings toggle, renderer styles, WASM bundling configuration, and regression tests for fence detection and source encoding.

### Fixed
- **App toolbar button hit areas**: Fixed floating toolbar controls only responding when clicking directly on the icon/character. The toolbar now uses AppKit-backed 30×30 controls with bounds-based hit testing so clicks anywhere inside the circular button trigger the action.

## [1.31.416] - 2026-05-12

### Added
- **Two-Finger Pinch Zoom (Visual Scale)**: Double-finger pinch/spread on trackpad now performs smooth visual magnification (0.25× to 5.0×) via `WKWebView.setMagnification()` — scales entire page content without reflow, similar to photo zoom in Photos.app.
- **Two-Finger Double-Tap Reset**: Two-finger double-tap on trackpad (macOS `smartMagnify` event) instantly resets visual magnification to 100% with smooth 0.25s animation.

### Changed
- **Cmd+Scroll Zoom (Throttled)**: Cmd+scroll now uses smooth, zero-frame-drop text reflow zoom via `pageZoom`. User perceives zero lag during gesture (real-time snap to 0.05 steps) with exact final value committed at gesture end. Range: 0.5× to 3.0×.
  - Previous version: simple `pageZoom += 0.05` per scroll without accumulation or snapping → stuttering UX with drift on momentum scrolls.
  - Fix: Accumulate scroll deltas, snap to 0.05-step grid during gesture, commit exact final zoom only at phase `.ended` with momentum events filtered out.

## [1.31.402] - 2026-04-29

### Added
- **全局 UI 语言切换** (#34, thanks [@timokox](https://github.com/timokox)): 设置中的语言选择器现在控制整个应用界面语言，而不仅限于帮助面板
  - 新增 `LocalizationManager`：通过运行时替换 `Bundle.main` 子类，使所有 `NSLocalizedString` 调用在不重启的情况下即时切换语言
  - `AppearancePreference.uiLanguage` setter 调用 `apply()` 以触发 SwiftUI 视图重新渲染
  - AppKit 原生菜单栏（文件/编辑等）、`Settings` 场景标题、Sparkle 更新窗口等通过 `AppleLanguages` 在下次启动时切换，Settings 页面新增"立即重启"提示
  - 新增 **Deutsch（德语）** 和 **Français（法语）** 语言选项；补全所有 UI 字符串的 `en` / `zh-Hans` / `de` / `fr` 本地化
  - Help overlay（`?` 面板）扩展支持 `de` / `fr`，并包含 `navigator.language` fallback 逻辑

## [1.31.398] - 2026-04-28

### Added
- **German (de) Localization** (#31, thanks @timokox): Added German translations for all UI strings including menu items, search, updater, toast messages, and the new "Open in External Editor" menu item.
- **French (fr) Localization** (#32, thanks @timokox): Added French translations for all UI strings including menu items, search, updater, toast messages, and the new "Open in External Editor" menu item.
- **Open in External Editor** (#33, thanks @timokox): Added "Open in External Editor" menu item (⌥⌘E) under the File menu. Opens the current document in the user's default plain-text editor via `open -t`, allowing quick handoff to TextEdit/IDE/etc. without re-associating the file type.

## [1.30.391] - 2026-04-28

### Added
- **Line Numbers in Rendered Preview** (#30): Display source-file line numbers in a left gutter for all block elements (headings, paragraphs, lists, blockquotes, code blocks) in the rendered Markdown preview. Numbers correspond to the original source file line, making it easy to locate any section. Enabled by default; toggle off in Settings → Rendering → "Line Numbers in Code Blocks". Thanks to [@aFakeRobot](https://github.com/aFakeRobot) for the feedback in [#30](https://github.com/xykong/flux-markdown/issues/30).
- **Line Numbers in Source View**: The Source View already displays line numbers via the built-in diff gutter; the gutter is hidden when line numbers are disabled in Settings.
- **Settings toggle**: Added "Line Numbers" toggle in Settings → Rendering section.

## [1.29.368] - 2026-04-20

### Added
- **Collapse Blockquotes by Default (Settings)**: Added "Collapse Blockquotes by Default" toggle in Settings → Rendering, allowing users to auto-collapse all blockquote/alert sections when opening a document
- **Blockquote placeholder bar**: When blockquotes are collapsed, each is replaced by a compact placeholder bar (with `▶` arrow) instead of a gradient-truncated preview; clicking any placeholder individually expands that block without affecting others

### Fixed
- **Source↔Preview toggle not restoring rendered content (App)**: Fixed clicking "Show Preview" after "Show Source" leaving the window stuck on source code view
  - Root cause: `onlyThemeChanged` fast-path in `MarkdownWebView.executeRender` incorrectly fired when content was unchanged and mode was `.preview`, skipping the `renderMarkdown` call entirely
  - Fix: added `viewMode == lastViewMode` guard so that any mode transition always triggers a full render; moved `lastViewMode` tracking into `executeRender` so the previous mode is available at comparison time
- **QuickLook source↔preview race condition**: Fixed `renderSource` overwriting a pending async `renderMarkdown` result in the QuickLook extension
  - Replaced `evaluateJavaScript` with `callAsyncJavaScript(in: WKContentWorld.page)` to properly await the async Promise before completion
  - Switched `rendererReady` and `providePreview` callbacks from `renderPendingMarkdown` to `renderCurrentMode` so WebView reloads restore the correct view mode

## [1.28.360] - 2026-04-20

### Fixed
- **App Zoom: no reset button in toolbar** (#27): Added "Reset Zoom" button (arrow.uturn.backward) between Zoom Out and Zoom In buttons in the App window toolbar; `Cmd+0` shortcut also triggers reset Thanks to [@Ctrl-Alb](https://github.com/Ctrl-Alb) for the feedback in [#27](https://github.com/xykong/flux-markdown/issues/27).
- **App Zoom: zoom level persists across files** (#27): Each document now opens at 100% zoom — zoom is session-only, not saved to UserDefaults, WKProcessPool isolated per window to prevent WebKit zoom state inheritance
- **App Zoom: no upper zoom limit** (#27): Zoom In is now capped at 300% (`min(3.0, ...)`)
- **App Zoom: trackpad inertia triggers zoom** (#27): `scrollWheel` handler now ignores `.mayBegin`, `.cancelled` phases and any non-zero `momentumPhase` events
- **App Zoom: content overflow instead of reflow** (#27): Switched from `webView.magnification` (visual-only scale) to `webView.pageZoom` (triggers proper layout reflow)
- **App Zoom: zoom resets when switching files** (#27): `Coordinator.render()` resets `pageZoom = 1.0` on each new document load

## [1.27.349] - 2026-04-20

### Fixed
- **Zoom: reset button hidden behind reload button**: Fixed `resetZoomButton` being invisible due to both `resetZoomButton` and `reloadButton` sharing the same layout constraint (`trailing = zoomOutButton.leading - 8`), causing them to stack on top of each other (#27)
  - `reloadButton` now correctly anchors to `resetZoomButton.leadingAnchor - 8`, making both buttons visible
- **Zoom: session-only zoom not working when QL reuses view controller**: Fixed zoom not resetting to 100% when QuickLook reuses the same `PreviewViewController` for a different file (#27)
  - Added `webView.pageZoom = 1.0` reset at the start of `preparePreviewOfFile` to handle view controller reuse
- **App toolbar buttons invisible in dark mode (Bug3)**: Fixed toolbar buttons in the standalone App window being invisible in dark mode due to hardcoded `Color.black.opacity(0.1)` background (#26, thanks @Ctrl-Alb)
  - Replaced with adaptive `Color(NSColor.windowBackgroundColor).opacity(0.85)` background and `Color(NSColor.labelColor)` foreground
  - All 6 toolbar buttons are now clearly visible in both Light and Dark modes
- **App theme switch causes full re-render (Bug2)**: Fixed theme toggle in the App window triggering a full page re-render, resetting scroll position (#26, thanks @Ctrl-Alb)
  - Added `lastRenderedContent` tracking in `MarkdownWebView.Coordinator`; when only the appearance mode changes (content unchanged, preview mode), calls `window.updateTheme()` instead of `window.renderMarkdown()`
  - Scroll position, TOC state, and DOM state are all preserved on theme switch in the App window
- **Source View GitHub theme poor contrast in dark mode (Bug5)**: Fixed syntax highlighting in Source View having poor readability when using the GitHub theme in dark mode (#26, thanks @Ctrl-Alb)
  - Added `GITHUB_DARK_OVERRIDE` CSS rules in `applyCodeTheme()` that inject `[data-theme="dark"]` scoped high-contrast token colors using the GitHub Dark palette
  - Tokens (keywords, strings, functions, etc.) now use distinct, accessible colors in dark mode

## [1.26.343] - 2026-04-19

### Fixed
- **Theme switching: non-destructive DOM updates**: Fixed theme toggle triggering a full re-render that reset scroll position and document state (#26, thanks @Ctrl-Alb)
  - Implemented `window.updateTheme()` which only updates `data-theme` attribute, preserving entire DOM
  - Scroll position, TOC expansion, open details blocks, and cursor position are all retained on theme switch
- **Theme switching: system appearance sync**: Fixed QuickLook preview not following macOS system appearance (Light/Dark) in Finder (#26, thanks @Ctrl-Alb)
  - Added KVO observer on `view.effectiveAppearance` in Swift to detect OS-level appearance changes
  - Preview now automatically updates when user switches between Light and Dark in System Preferences
- **Theme switching: button visibility**: Fixed theme toggle button invisible/hard to see in certain themes (#26, thanks @Ctrl-Alb)
  - Changed button background from hard-coded `NSColor.black.withAlphaComponent(0.1)` to adaptive `NSColor.systemFill` which responds to both Light and Dark modes
- **Theme switching: Show Source respects theme**: Fixed "Show Source" view not following manual theme switch (#26, thanks @Ctrl-Alb)
  - `toggleTheme()` now calls unified `applyThemeToWebView()` which covers both rendered and source view modes
- **Theme switching: source view dark mode contrast**: Fixed poor readability of source code in dark mode (#26, thanks @Ctrl-Alb)
  - Rewrote `source-view.css` to use CSS variables (`--bg`, `--fg`, `--border`) that adapt to `[data-theme="dark"]`
  - Dark mode now uses proper contrast colors instead of inheriting light-mode values
- **Zoom: reset button**: Fixed missing zoom reset button in the toolbar (#27, thanks @Ctrl-Alb)
  - Added a dedicated "Reset Zoom" button that restores zoom to 100%
  - `Cmd+0` keyboard shortcut also triggers reset
- **Zoom: not persisted across sessions**: Fixed zoom level being saved and restored across different files/sessions (#27, thanks @Ctrl-Alb)
  - Zoom is now session-only; each file opens at 100% zoom
- **Zoom: maximum cap**: Fixed zoom having no upper limit, allowing runaway zoom (#27, thanks @Ctrl-Alb)
  - Zoom is now clamped to a maximum of 300%
- **Zoom: inertia scroll mis-trigger**: Fixed trackpad inertia scroll (after fingers lifted) incorrectly triggering zoom (#27, thanks @Ctrl-Alb)
  - Added `phase` check in `scrollWheel` handler; inertia events (`.mayBegin`, `.cancelled`) are now ignored for zoom
- **Zoom: proper text reflow**: Fixed zoom not causing text to reflow — content overflowed instead of wrapping (#27, thanks @Ctrl-Alb)
  - Replaced `transform: scale()` (visual-only) with CSS variable `--zoom-scale` applied to font-size, which triggers proper text layout reflow

## [1.25.310] - 2026-04-18

### Added
- **RTL 语言自动检测**: 自动识别阿拉伯语、希伯来语等从右至左语言，动态应用 `dir="rtl"` 方向 (#23, thanks @3mrr4dy)
  - 当正文中 RTL 字符占比超过 30% 时自动切换方向
  - 切换回 LTR 内容时自动移除方向属性，不影响中英文等 LTR 语言

### Fixed
- **窗口最小尺寸限制**: 修复窗口无法缩小到 800×600 以下的问题 (#24, thanks [@zackmezera](https://github.com/zackmezera))
  - 将最小宽度从 800 降低至 320，最小高度从 600 降低至 200
  - 允许用户灵活布局多窗口工作区（如分屏并排显示）
  - 修复两处硬编码的窗口最小尺寸：SwiftUI `.frame()` 和 `NSWindow.minSize` 设置
- **Dock 图标尺寸异常（macOS Sequoia）**: 修复图标在 Sequoia Dock 中显示比其他应用偏大的问题 (#22, thanks @ramysami)
  - 补全 AppIcon.appiconset 中所有必需尺寸（16×16 至 1024×1024）
  - 将图标内容填充率从 ~84–86% 调整为符合 Apple 指导规范的 ~80%，四边各留约 10% 透明边距
  - 提供完整分辨率集合，避免系统强制缩放单一大尺寸图标
- **Mouseless 等工具滚动变缩放**: 修复使用 Mouseless 等鼠标增强工具时，滚动操作触发页面缩放而非滚动的问题 (#21, thanks @qns7)
  - Mouseless 合成的滚动事件携带 `ctrlKey=true`，被 WKWebView 误识别为双指缩放手势
  - 拦截 `ctrlKey+wheel` 事件并重定向为 `scrollBy()`，正常滚动和真实捏合缩放均不受影响

## [1.24.303] - 2026-04-18

### Fixed
- **无界面 Homebrew 安装**：直接使用 pluginkit 注册扩展，无需 GUI 登录会话。（感谢 [@jwadamson](https://github.com/jwadamson) 在 [#20](https://github.com/xykong/flux-markdown/issues/20) 中提供反馈。）

- **CSS 样式丢失（macOS 26 Tahoe）**: 修复在 macOS 26 Tahoe 上预览时样式表完全失效的问题 (#19)（感谢 [@TheChasman](https://github.com/TheChasman) 在 [#19](https://github.com/xykong/flux-markdown/issues/19) 中提供反馈。）
  - 修复 `<base>` 标签插入导致样式表 URL 被重定向至用户文件目录的时序 bug
  - 将样式表预加载从异步 `fetch()` 改为同步读取 `cssRules`，避免 WKWebView 安全策略拦截

## [1.23.297] - 2026-04-17

### Added
- **PDF 导出字体大小选择**: 导出 PDF 时，保存面板内新增字体大小滑动条（8–72px）
  - 默认值自动匹配当前应用的有效视觉字号（基础字号 × 页面缩放比）
  - 使用 Cmd+/- 缩放后，导出滑动条会正确反映当前视觉字号
- **CLI PDF 导出**: 新增命令行 PDF 导出工具，适用于自动化/无头环境

### Fixed
- **实时预览刷新**: 新增文件变更自动检测，保存后立即刷新预览；新增 Reload 按钮和 Cmd+R 快捷键支持手动刷新 (#17, thanks @joergp)
  - 使用 `DispatchSource` 监听文件系统事件，兼容 vim/Emacs 等原子写入方式
  - 支持轮询兜底，确保各类编辑器保存方式均能触发刷新
- **多窗口 PDF 导出**: 修复同时打开多个 Markdown 文件时，Cmd+Shift+P 会弹出多个保存面板的问题（现在只导出当前活跃窗口）(#18, thanks @MxJ24)（相关报告：[#10](https://github.com/xykong/flux-markdown/issues/10)。）
- **PDF 导出内容分页**: 使用 NSPrintOperation 替换手动分页方案，PDF 内容不再出现截断或错位 (#18, thanks @MxJ24)
- **PDF 导出字体大小**: 修复导出的 PDF 字体大小与应用预览不一致的问题 (#18, thanks @MxJ24)
  - 修复 `@media print` 中 `.markdown-body` 字体大小覆盖问题，所有 em/rem 间距现按选定字号等比缩放
  - 导出后不再影响应用内预览的字体大小
- **键盘快捷键**: 修复 Cmd+Shift+P / Cmd+Shift+E 等快捷键在非活跃窗口也会触发的问题

## [1.22.275] - 2026-04-09

### Added
- **版本号显示**: 在 App 和 QuickLook 预览窗口右上角显示当前版本号
  - App 端：版本号位于工具栏按钮下方、目录（TOC）按钮左侧
  - QuickLook 端：版本号锚定在缩放按钮下方，与 App 端位置对齐
  - 使用等宽字体（10pt），半透明次要文字色，保持界面整洁

## [1.21.266] - 2026-04-03

### Fixed
- **Quick Look 共享偏好**：使用文件存储共享偏好，避开 macOS 26 的 App Group 容器访问问题。（感谢 [@Zhijian-Git](https://github.com/Zhijian-Git) 在 [#13](https://github.com/xykong/flux-markdown/issues/13) 中提供反馈。）

- **目录面板底部截断**: 修复 TOC 侧边栏滚动到底部时最后一项显示不全的问题（感谢 [@aFakeRobot](https://github.com/aFakeRobot) 在 [#16](https://github.com/xykong/flux-markdown/issues/16) 中提供反馈。）

## [1.20.261] - 2026-04-01

### Added
- **Mermaid 文件支持**: 新增 `.mmd` 扩展名支持，直接预览 Mermaid 图表文件（感谢 [@h31105](https://github.com/h31105) 在 [#15](https://github.com/xykong/flux-markdown/issues/15) 中提供反馈。）
  - 自动将 `.mmd` 文件内容包装为 Mermaid 代码块进行渲染
  - 支持所有 Mermaid 图表类型：flowchart、sequence、gantt、classDiagram 等
- **更多 Markdown 变种扩展名**: 支持以下新扩展名
  - `.livemd` — Livebook 笔记本（Elixir 生态）
  - `.markdown` `.mdown` `.mkd` `.mkdn` `.mkdown` `.mdwn` — Markdown 变种
- **QuickLook Extension 注册增强**: 改进 macOS Ventura+ 上的 extension 注册
  - 使用 `pluginkit -e use` 显式启用 extension
  - 自动设置 extension 优先级，避免被已卸载的旧 extension 抢占
  - 使用 `UTExportedTypeDeclarations` 导出 UTI，解决 macOS 26 上 `.markdown` 等扩展名不被识别的问题

### Fixed
- **Mermaid 无引号节点标签 `\n` 换行支持**: 修复 `\n` 在无引号节点标签（如 `A[text\nline2]`、`G{decision\nmore}`）中不换行的问题
  - Mermaid v11 只对双引号标签 `A["text\nline2"]` 转换 `\n` → `<br>`，无引号标签的 `\n` 会原样显示
  - 扩展 `preprocessMermaidNewlines` 函数，增加对 `[...]`、`{...}`、`(...)` 三种无引号括号的预处理
  - 使用字符类排除模式避免重复处理已由双引号 pass 处理的内容
  - 更新 JSDoc 文档记录 Mermaid 内部行为差异，避免后人重走弯路
- **主应用 Cmd+scroll 缩放支持**: 在主应用中按住 Cmd 键滚动鼠标现在可以缩放内容，与 macOS 预览.app 行为一致
  - 在 `ResizableWKWebView` 中添加 `scrollWheel(with:)` 方法拦截 Cmd+scroll 事件
  - 缩放范围限制在 0.5x–3.0x，与 QuickLook 扩展保持一致
  - 缩放级别自动持久化到用户偏好设置
- **Swift 6 严格并发检查**: 修复编译警告
  - `PreviewViewController.swift`: 在 `Task.detached` 外捕获 `uiLanguage`
  - `WindowAccessor.swift`: 使用 `MainActor.assumeIsolated` 处理通知回调
  - `SharedPreferenceStore.swift`: 显式丢弃 `removeValue` 返回值
  - 测试文件添加 `@MainActor` 修饰

### Tests
- **FileExtensionTests**: 新增 37 个测试用例
  - Fixture 文件存在性验证
  - `.mmd` 包装逻辑测试
  - UTI 声明完整性验证
  - 所有新扩展名的渲染验证

## [1.16.204] - 2026-02-27

### Added
- **PDF 导出分页功能**: 导出 PDF 时自动将长文档分页为标准 A4 页面
  - 使用 CoreGraphics 将单页 PDF 切片为多个 A4 页面
  - 添加 `@media print` CSS 规则优化打印样式（防止代码块、图片跨页截断）
  - 最后一页内容自动对齐到页面顶部
- **欢迎窗口 (Welcome Window)**: 直接启动 App 时显示友好的欢迎界面，引导用户快速上手
  - 大号 "+" 按钮支持点击打开文件或拖拽文件到窗口
  - 简洁的使用提示：QuickLook 空格预览、双击打开、拖拽文件
  - 快捷入口：Open Settings (Cmd+,)、Troubleshooting 帮助文档
  - 显示应用图标，提升品牌识别度
- **用户友好帮助文档**: 新增 `docs/user/HELP.md`，由浅入深引导用户
  - 先体验成功（Space 预览）
  - 常见问题由简到难排查
  - 文末引导到高级排障文档

### Fixed
- **HTML 导出功能重构**: 参考 MPE (Markdown Preview Enhanced) 方案，彻底重构 HTML 导出逻辑
  - 生成纯净的独立 HTML 文件，不再包含臃肿的 JS Bundle（文件体积大幅缩小）
  - 内联所有 CSS 样式，确保离线打开时格式、字体、代码高亮正确显示
  - 自动将本地图片（GIF、PNG、JPG、SVG、WebP）转换为 base64 Data URI，确保图片在任意环境下正常显示
  - 导出的 HTML 可直接分享给他人，无需依赖原始文件路径
- **构建过程警告修复**: 清理 `make install` 过程中的冗余警告信息
  - 抑制 xcodebuild 的 DVTDeviceOperation 内部警告（Xcode 15/16 已知问题）
  - 抑制 Vite 打包的 chunk size 警告（本地应用无需严格限制块大小）
  - 静默 Vite 详细构建日志，提升输出可读性
- **安装脚本兼容性修复**: 修复 macOS 新版本上默认应用设置失败的问题
  - 将废弃的 Python LaunchServices 脚本替换为 Swift 原生实现
  - 修复 macOS 12+ 不再自带 LaunchServices Python 模块的问题

- **应用图标透明通道修复**: 修复 macOS 12.7 和 15.7 上应用图标显示白色方形背景的问题（感谢 [@MxJ24](https://github.com/MxJ24) 在 [#10](https://github.com/xykong/flux-markdown/issues/10) 中提供反馈。）
  - 使用 AI 图像分割 (rembg) 精准移除白色背景，保留图标内部的白色纸张区域
  - 强制对齐图标边缘为数学直线，消除 AI 抠图产生的波浪边缘
  - 完美保留下拉阴影的半透明渐变效果

### Changed
- **Troubleshooting 文档优化**: 在 `docs/user/TROUBLESHOOTING.md` 顶部添加提示，引导普通用户先看 HELP.md

## [1.19.256] - 2026-03-26

### Fixed
- **链接导航支持文件名含空格 (%20 编码)**: 点击链接现在可以正常打开目标文件
  - 新增 `LinkNavigation` 模块封装 URL 解析逻辑，使用 `removingPercentEncoding` 解码 href 中的空格
  - 新增测试用例覆盖 `%20` 编码的各种场景
  - 新增 `docs/debug/DEBUG_PERCENT_ENCODED_LINK_NAVIGATION.md` 记录问题和排查过程
  - 添加测试 fixture 文件用于手工验证

## [1.19.253] - 2026-03-21

### Fixed
- **Mermaid sequenceDiagram participant 标签引号渲染**: 修复 `participant U as "用户（飞书）"` 语法中引号被原样渲染到方块中的问题
  - Mermaid parser 不会自动剥除 `as "..."` 中的引号，导致用户看到 `"用户（飞书）"` 而非 `用户（飞书）`
  - 预处理函数新增 quote stripping 逻辑，在渲染前剥除 participant/actor alias 的引号
  - 同时支持带 `\n` 换行的 alias（如 `participant X as "line1\nline2"`）

## [1.19.250] - 2026-03-21

### Fixed
- **Sparkle 更新提示 Markdown 渲染**: 修复更新提示界面中 `**粗体**` 等 Markdown 语法显示为原始星号的问题
  - `scripts/generate-appcast.sh` 新增 Markdown → HTML 转换逻辑
  - 支持 `### 标题` → `<h3>`、`**粗体**` → `<strong>`、`` `代码` `` → `<code>`、`- 列表` → `<ul><li>`
  - 批量修复 `appcast.xml` 中历史版本的 description 格式
  - 更新 `/publish` 命令文档，明确说明 description 必须是 HTML 格式
- **帮助面板触发逻辑优化** (Issue #12): 修复 Cmd 长按触发功能指南时，在 Cmd+Tab、Cmd+Space、老板键等快捷键组合下误触发的问题（感谢 [@upliftspice666](https://github.com/upliftspice666) 在 [#12](https://github.com/xykong/flux-markdown/issues/12) 中提供反馈。）
  - 新增修饰键检测：按下非修饰键（如 Tab、Space、字母）时立即取消 Cmd-hold 计时器
  - 仅纯 Cmd 长按（不按其他功能键）才会触发帮助面板

### Added
- **帮助面板偏好设置**: 新增复选框控制 Cmd 长按自动弹出功能
  - 用户可在帮助面板底部勾选/取消"按住 ⌘ 2 秒自动打开此面板"
  - 偏好设置持久化存储，重启后仍然生效
  - 仅 App 模式显示（QuickLook 模式下 Cmd 长按本来就不生效）

### Changed
- **帮助面板 badge 逻辑修正**: App 专属快捷键显示 "App" badge，两平台通用的功能不再显示 badge

## [1.18.246] - 2026-03-21

### Added
- **Mermaid 节点标签换行支持**: AI 生成的 Mermaid 图表常在双引号节点标签中使用 `\n` 表示换行（如 `A["line1\nline2"]`），但 Mermaid 默认将其渲染为字面字符串
  - 新增预处理函数，自动将引号内的 `\n` 转换为 `<br/>` HTML 换行标签
  - 用户无需手动修改 AI 生成的文档即可获得正确的换行效果
  - 支持所有 Mermaid 图类型（flowchart、sequence、class 等）

## [1.17.243] - 2026-03-17

### Fixed
- **App 模式文件实时刷新**: 修复用外部编辑器修改文档后 App 窗口内容不更新的问题
  - 使用 DispatchSource (kqueue) 监听文件变更事件 (.write/.delete/.rename)
  - 检测到变更后自动重新读取文件并触发重渲染
  - 兼容原子写入（先写临时文件再 rename）的场景
  - 通过 size + mtime 去重，避免无意义重渲染

## [1.17.239] - 2026-03-09

### Added
- **功能帮助面板**: 按 `?` 键或点击右上角 `?` 按钮显示完整的快捷键与功能指南
  - 区分 QuickLook 与 App 两种运行环境，显示不同的可用功能
  - QuickLook 环境显示黄色警告横幅，提示键盘事件被系统拦截
  - App 独占功能（导出、设置、检查更新）标记黄色 `App` badge
  - 两端都支持的功能标记蓝色 `QuickLook` + 黄色 `App` badge
  - 支持 `?` 键、按住 `⌘` 2秒、点击 `?` 按钮三种触发方式
  - 首次打开时显示 Toast 提示
- **多语言支持**: 帮助面板支持中英文切换
  - Settings → Appearance → Language 选择 System Default / English / 中文
  - 默认跟随系统语言设置

## [1.16.236] - 2026-03-05

### Added
- **链接状态栏**: 鼠标悬停在链接上时，当显示文字与实际链接不一致，在窗口左下角显示实际链接地址
  - 支持 QuickLook 预览和主应用
  - 自动解码 URL 编码的中文链接（如 `#%E4%B8%AD%E6%96%87` 显示为 `⚓ #中文`）
  - 显示链接类型图标：🔗 外部链接、⚓ 内部锚点、✉️ 邮件链接
  - 裸链接（显示文字即 URL）不显示状态栏，避免冗余

### Fixed
- **Help 菜单修复**: 修复 Help 菜单显示 "Help isn't available for FluxMarkdown" 的问题
  - 添加自定义 Help 菜单，替换默认的 macOS Help 菜单
  - FluxMarkdown Help (Cmd+?) 打开在线帮助文档
  - 添加 README、Report an Issue、Release Notes 快捷链接

## [1.16.231] - 2026-02-28

### Fixed
- **搜索框自动大写修复**: 禁用 macOS 在搜索框中自动将句首字母大写的行为（感谢 [@upliftspice666](https://github.com/upliftspice666) 在 [#11](https://github.com/xykong/flux-markdown/issues/11) 中提供反馈。）
  - 添加 `autocapitalize="off"` 属性禁用自动大写
  - 添加 `autocorrect="off"` 属性禁用自动纠正
  - 添加 `autocomplete="off"` 属性禁用自动完成
  - 添加 `spellcheck="false"` 属性禁用拼写检查

## [1.16.226] - 2026-02-28

### Added
- **DMG 安装界面设计**: 全新的 DMG 安装界面，提供专业的用户体验
  - 现代化明亮风格背景设计，包含中文安装指引（「拖拽到 Applications 安装」）
  - Retina/HiDPI 支持：使用多分辨率 TIFF 背景图，确保在 Retina 显示屏上文字清晰锐利
  - 新增 `assets/dmg/` 目录存放 DMG 相关资源（SVG 源文件、PNG 背景图、TIFF 多分辨率图）

### Changed
- **DMG 构建工具迁移**: 从已废弃的 `appdmg` 迁移到 `create-dmg`
  - 更可靠的背景图片渲染
  - 原生支持 macOS Finder 布局特性

### Fixed
- **DMG 背景图片显示**: 修复背景图片不显示、只显示在左上角、不铺满窗口等问题
- **DMG Retina 支持**: 修复 Retina 显示屏上背景文字模糊的问题
- **DMG 窗口滚动条**: 修复 DMG 窗口出现横向和纵向滚动条的问题
  - 调整窗口尺寸以适配 macOS 标题栏高度
  - 隐藏文件 `.background` 定位到窗口内，避免触发滚动条
- **Applications 文件夹图标**: 修复 Applications 快捷方式显示为空白方框的问题
  - 使用 `--app-drop-link` 参数确保正确的 Finder 图标渲染

## [1.16.195] - 2026-02-26

### Changed
- **文档结构重组**: 按主题分层重构 `docs/` 目录结构，提升文档可维护性和可发现性
  - 新增 `docs/README.md` 作为文档总索引
  - 按主题分层：`docs/{user,dev,release,design,debug,testing,performance,research,licenses,history}/`
  - 合并图片相关文档到 `docs/features/IMAGES.md`，原始详细文档归档至 `docs/history/images/`
  - 合并性能相关文档到 `docs/performance/PERFORMANCE.md`，原始详细文档归档至 `docs/history/performance/`
  - 统一测试路径引用：`tests/` → `Tests/`
  - 删除根目录竞品 README 副本，仅保留 `docs/research/COMPETITIVE_ANALYSIS.md` 中的分析
  - 清理所有 `.DS_Store` 文件

### Fixed
- **搜索功能导致文件被标记为已编辑**: 修复在 Host App 中使用搜索功能时，Markdown 文件被错误标记为「已编辑」且修改时间戳更新的问题 (#8)（感谢 [@upliftspice666](https://github.com/upliftspice666) 在 [#8](https://github.com/xykong/flux-markdown/issues/8) 中提供反馈。）
  - Host App: 为 `ResizableWKWebView` 隔离独立的 `UndoManager`，避免搜索输入触发 `DocumentGroup` 的 autosave
  - QuickLook Extension: 修复 security-scoped 资源访问泄漏，添加文件监控的 size/mtime 门禁
  - Web Renderer: 移除搜索框的 100ms 延迟 focus，添加 `stopPropagation()` 防止按键冒泡

### Added
- **脚注支持（Footnotes）**: 使用 `[^1]` 语法添加脚注，脚注内容自动渲染在文档底部
- **上标 / 下标**: 支持 `H~2~O`（下标）和 `x^2^`（上标）语法，适用于化学式和数学表达式
- **`==高亮==` 语法**: 使用 `==文本==` 语法高亮标注重要内容，渲染为 `<mark>` 标签
- **Smart 排版（Typographer）**: 自动转换直引号为弯引号（`"` → `""`），`--` 为连接号（–），`---` 为破折号（—）
- **Raw 源码切换**: 点击预览窗口右上角 `</>` 按钮，可在渲染视图与原始 Markdown 源码（带语法高亮）之间切换

### Added
- **YAML Frontmatter 支持**: 自动解析文档头部的 YAML 元数据，以表格形式美观展示
- **GitHub Alerts 支持**: 渲染 `> [!NOTE]`、`> [!WARNING]` 等 GitHub 风格提示框
- **扩展代码高亮**: 新增 20+ 种语言支持（Scala、Perl、R、Dart、Lua、Haskell、Elixir、Groovy、Verilog、VHDL、Makefile、TOML、Protobuf、GraphQL、PowerShell、Objective-C 等）
- **Vega/Vega-Lite 图表**: 支持 `vega` 和 `vega-lite` 代码块渲染为交互式 SVG 图表
- **Graphviz 图表**: 支持 `dot`/`graphviz` 代码块渲染为 SVG 图
- **导出功能**: 新增「导出为 HTML」和「导出为 PDF」菜单项（Cmd+Shift+E / Cmd+Shift+P）（感谢 [@MxJ24](https://github.com/MxJ24) 在 [#10](https://github.com/xykong/flux-markdown/issues/10) 中提供反馈。）
- **Settings 界面**: 全新设计的偏好设置窗口（Cmd+,），支持：
  - Appearance: Light / Dark / System 主题切换
  - Rendering: Mermaid / KaTeX / Emoji 开关
  - Editor: 字体大小调整、代码高亮主题选择（Default / GitHub / Monokai / Atom One Dark）
- **文件格式支持**: 新增 `.mdx`、`.rmd`、`.qmd`、`.mdoc`、`.mkd`、`.mkdn`、`.mkdown` 扩展名

### Fixed
- **Host App Loading 卡死**: 修复 Host App 打开文档后一直显示 "Loading renderer..." 的问题（添加 `allowUniversalAccessFromFileURLs` 配置）
- **Settings 主题按钮点击失效**: 修复 Appearance 界面 Light/Dark/System 按钮随机无法点击的问题（ZStack 重构 hit-test 层级）
- **字体大小设置不生效**: 修复 Editor 中调整字体大小后文档无变化的问题
- **代码高亮主题不生效**: 修复 Editor 中切换代码主题后文档无变化的问题
- **KaTeX 开关不生效**: 修复 Rendering 中关闭 KaTeX 后公式仍然渲染的问题（动态重建 MarkdownIt 实例）
- **Emoji 开关不生效**: 修复 Rendering 中关闭 Emoji 后 `:name:` 格式仍然转换为图标的问题

## [1.15.165] - 2026-02-22

### Added
- **性能基线测试基础设施**:
  - 新增三层性能测试框架 (JS 引擎层 / Swift-WKWebView 层 / QuickLook 系统层)
  - 新增 7 个标准 Markdown fixture 文件用于可重复性测试
  - 新增 `benchmark/js-bench/` - Playwright 驱动的 JS 渲染基准测试
  - 新增 `benchmark/swift-bench/` - XCTest 驱动的 WKWebView 桥接层测试
  - 新增 `benchmark/ql-bench/` - qlmanage 端到端系统层测试
  - 新增 `benchmark/compare.py` - 优化前后对比脚本
  - 新增 `benchmark/run-all.sh` - 一键运行全部测试
- 新增 `docs/history/performance/BENCHMARK_BASELINE.md` - 完整基线测试报告文档
  - 记录了优化前的性能基线数据，为后续优化提供量化对比基准

### Changed
- **重大性能优化 (7项)**:
  - **P0 Bundle 拆分**: 移除 `vite-plugin-singlefile`，改用标准多文件输出 + `loadFileURL`
    - `index.html` 从 5.5 MB 降至 1.84 KB (-99.97%)
    - Swift 侧从 `loadHTMLString()` 改为 `loadFileURL(_:allowingReadAccessTo:)`
  - **P1-A highlight.js Tree-shaking**: 全量导入改为 `highlight.js/core` + 按需注册 24 种语言
    - hljs 贡献从 ~400 KB 降至 ~80 KB (-80%)
  - **P1-B Mermaid 单例化**: `mermaid.initialize()` 改为仅主题变化时调用
    - mermaid 热渲染从 ~186ms 降至 ~46ms (-75%)
  - **P2-A 图片 I/O 异步化**: `collectImageData()` 移至后台 `Task.detached`
    - 消除主线程图片 I/O 阻塞
  - **P2-B LocalSchemeHandler 启用**: 注册已实现未启用的 `local-md://` scheme handler
    - 删除 ~50 行 base64→Blob 转换代码，图片改为按需加载
  - **KaTeX 懒加载**: 改为按需动态 import，仅含公式文档加载
    - `index.js` 从 554 KB 降至 317 KB (-43%)
  - **Mermaid 预热**: 渲染后空闲时刻预热 mermaid chunk
    - 同会话二次打开 mermaid 文档从 ~380ms 降至 ~20ms

## [1.14.164] - 2026-02-18

### Changed
- **⚠️ LICENSE 变更为双许可证模式（重大变更）**:
  - **开源许可证**: 从 Non-Commercial 改为 **GPL-3.0**
    - ✅ 个人、教育、开源项目可免费使用
    - ✅ 任何修改必须以 GPL-3.0 开源
    - ✅ 满足 Homebrew 官方 cask 提交要求
  - **商业许可证**: 为闭源商业使用提供选项
    - 📧 联系 xy.kong@gmail.com 咨询商业授权
    - 📜 详情见 `LICENSE.COMMERCIAL`
  - **影响**: 
    - ✅ 移除了商业使用的硬性限制
    - ✅ 允许提交到 Homebrew 官方仓库
    - ✅ 允许企业和开源项目自由采用
    - ⚠️ 如需闭源商业化，需购买商业许可证

### Added
- **README 首屏优化**: 改进项目首页的视觉呈现和用户体验
  - 添加演示 GIF (`docs/assets/demo.gif`)，展示 Mermaid、KaTeX、代码高亮、TOC 等核心功能
  - 添加 GitHub badges（Stars、Release、Downloads、License）以增强信任度
  - 添加快速导航链接（中文文档、安装、常见问题）
  - 添加显式 Star CTA（Call-to-Action）以提升 Star 转化率
  - 改进 Troubleshooting 部分使用折叠式 `<details>`，降低视觉噪音
  - 同步更新中英文 README（README.md 和 README_ZH.md）

## [1.13.158] - 2026-02-16
### Added
- **Project support**: Add localized GitHub Star links to the welcome page, Help menu and App/QuickLook feature guide. Open the repository in the default browser, including a trusted fixed-target launcher for QuickLook.

## [1.13.156] - 2026-02-16
### Added
- **Project support**: Add localized GitHub Star links to the welcome page, Help menu and App/QuickLook feature guide. Open the repository in the default browser, including a trusted fixed-target launcher for QuickLook.

## [1.13.150] - 2026-02-13

### Added
- **更新后自动恢复文件**: 更新后自动打开上次查看的 Markdown 文件
  - 在主应用打开文件时自动保存文件路径
  - 通过 Sparkle 更新器检测更新安装事件
  - 更新完成后应用重启时自动恢复上次打开的文件
  - 使用 App Groups (group.com.xykong.Markdown) 实现跨进程持久化存储
  - 如果用户之前查看的文件已被删除，会优雅地处理失败情况
  - 只在更新后触发恢复，正常启动不会影响用户体验

## [1.13.149] - 2026-02-13

### Fixed
- **菜单重复问题**: 修复主应用菜单栏中出现两个 "View" 菜单的问题
  - 将 `CommandMenu("View")` 改为 `CommandGroup(after: .windowArrangement)`
  - 菜单项现在正确添加到系统默认的 View 菜单中，而不是创建新的独立菜单
- **国际化支持 (i18n)**: 修复"检查更新"菜单项和 QuickLook 预览中的 Toast 消息在英文系统中显示中文的问题
  - 将硬编码的中文文本替换为 `NSLocalizedString` 调用
  - 在 `en.lproj/Localizable.strings` 和 `zh-Hans.lproj/Localizable.strings` 中添加对应的翻译
  - 修复的字符串包括：
    - "Check for Updates..." (检查更新...)
    - "QuickLook preview does not support link navigation" (QuickLook 预览模式不支持链接跳转)
    - "Double-click .md file to open in main app for full functionality" (请双击 .md 文件用主应用打开以使用完整功能)


### Changed
- **菜单布局优化**: 优化菜单栏结构以符合 Apple Human Interface Guidelines (HIG)
  - **Find 菜单曲目**: 从 Window 菜单移至 Edit 菜单（位置：.textEditing 组）
    - 符合 macOS 标准惯例，快捷键 ⌘+F
  - **Show Source 菜单项**: 从 Window 菜单移至 View 菜单（位置：.toolbar 组）
    - 快捷键 ⌘+⇧+M，更适合视图切换操作
  - **Appearance 子菜单**: 从 Window 菜单移至 View 菜单（位置：.toolbar 组）
    - 主题选择属于视图配置，不符合窗口管理范畴
  - **Window 菜单**: 现在仅保留窗口管理相关功能
## [1.13.141] - 2026-02-13

### Fixed
- **锚点跳转宽容匹配（Anchor Link Tolerant Matching）**: 修复手写目录链接与自动生成的 anchor ID 不匹配的问题。
  - **问题场景**: 用户手写目录时，链接可能使用多个连字符（`---`）或混淆下划线（`_`）与连字符（`-`），导致跳转失败
  - **解决方案**: 实现三层渐进式匹配策略
    - **Level 1（最高优先级）**: 精确匹配，保证准确性
    - **Level 2**: 压缩多个连续连字符（`---` → `-`），解决手写目录多连字符问题
    - **Level 3**: 统一下划线和连字符（`_` ≈ `-`），解决视觉相似字符混淆问题
  - **优先级保证**: 当文档中同时存在相似标题时，优先跳转到精确匹配的标题
  - **技术实现**:
    - 新增 `compressMultipleHyphens()` 函数压缩连字符
    - 新增 `unifyUnderscoreAndHyphen()` 函数统一下划线和连字符
    - 新增 `findElementByAnchor()` 函数实现三层渐进式查找
    - 更新主内容区和目录面板的链接点击处理器
  - **测试覆盖**: 新增 `test/anchor-matching.test.ts`，包含 10 个测试用例，覆盖所有匹配层级和优先级场景
  - **兼容性**: 与主流 Markdown 编辑器（Typora、VSCode）的宽容行为一致，提升用户体验
  - **用户体验**:
    - 手写目录小错误不再影响跳转
    - 不需要精确记住下划线还是连字符
    - 容错设计，减少用户认知负担

## [1.12.136] - 2026-02-11

### Fixed
- **双模式显示**：实现预览模式与源码模式的快速切换。（感谢 [@csaper](https://github.com/csaper) 在 [#7](https://github.com/xykong/flux-markdown/issues/7) 中提供反馈。）

## [1.10.119] - 2026-02-09

### Fixed
- **WKWebView 进程泄漏**：共享 WKProcessPool 并清理预览生命周期，避免 Web Content 进程累积。（感谢 [@sxmad](https://github.com/sxmad) 在 [#6](https://github.com/xykong/flux-markdown/issues/6) 中提供反馈。）

## [1.5.87] - 2026-02-03

### Fixed
- **实时预览刷新**：监控文件变更并自动刷新预览，保留滚动位置和缩放级别。（感谢 [@aFakeRobot](https://github.com/aFakeRobot) 在 [#4](https://github.com/xykong/flux-markdown/issues/4) 中提供反馈。）
