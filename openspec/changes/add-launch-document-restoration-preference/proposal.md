# Change: Make document restoration on launch optional

## Why

[Issue #82](https://github.com/xykong/flux-markdown/issues/82), reported by [@4pure](https://github.com/4pure), asks for a way to launch FluxMarkdown without revealing a previously viewed document.

## What Changes

- Add a localized “Reopen previous documents on launch” switch under Settings → General. Default to on, preserving existing launch behavior.
- When off, keep the normal welcome screen available without loading a past document. Cover both system session restoration and the app-owned Sparkle relaunch path.
- Preserve explicit file and URL opens, Open Recent, reading position memory, and Finder Quick Look. The switch is not a clear-history control.

## Impact

- Affected specs: settings UI.
- Affected code: host app settings and lifecycle, update restoration manager, localizations, and native tests.
- The explicit app-owned opening path is conditional on a pending update. Establish separately whether and how SwiftUI/AppKit restores document windows on an ordinary relaunch before choosing that integration point. Do not introduce an ordinary-launch reopen path just because the switch defaults to on.
