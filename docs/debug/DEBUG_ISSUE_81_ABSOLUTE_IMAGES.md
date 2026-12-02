# Issue 81 — absolute local image paths in the main app

The v1.59.907 host omitted absolute PNG references from its per-document allowlist. Reproduce with a Markdown note containing a single absolute path to an existing PNG, then change the reference to a relative path as a control. Use synthetic images only.

Acceptance: an explicit absolute image under the note's directory decodes. For images elsewhere the user can select the image folder from the failed image, keep the original Markdown, and retry in the same document. Unselected external folders, unreferenced files, symlinks and over-budget images must stay excluded. Folder choices belong to the open document. Feedback attachments retain their separate consent rules.

Verified with a synthetic note and two PNG files. A main-app window displayed the PNG under the note directory and offered the localized native folder chooser beside the external image. The real WebKit regression checks decoded width and the external recovery action. The native collector tests cover the selected directory, a similarly named sibling, an unreferenced file and a symlink. The pre-fix recovery test failed because no chooser button existed.
