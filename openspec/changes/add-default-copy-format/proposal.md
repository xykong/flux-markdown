# Change: Choose a default format when copying rendered Markdown

## Why

PR #80 lets people who regularly paste Markdown into an editor select that format once. Existing users expect the system copy operation and rich text in formatted destinations.

## What Changes

- Keep native rich text as the default. In the app’s settings, let users explicitly choose Markdown or plain text for rendered Markdown in the app and expanded Quick Look.
- The opt-in preference also applies to native Copy commands delivered to the renderer. Use the existing source-view plain-text behavior. Leave rendered TSV and compact Finder with native copying.
- When a Markdown selection spans top-level blocks, preserve their source line spacing and the semantic structure of partial selections.

## Impact

- Extends the Standard Copy requirement of the existing add-selection-copy proposal only when the user chooses another format. Its explicit toolbar and context-menu actions continue to select their own format.
- Affects shared settings, the host, the extension and the renderer.
