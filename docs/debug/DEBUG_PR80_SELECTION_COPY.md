# PR 80 — Markdown selection boundaries

Review target ff072036 on master bde248f. For a heading followed immediately by a paragraph, select the end of the heading and the full paragraph. Copy as Markdown should retain the heading level and the one newline between source lines. The proposed per-block conversion returned plain heading text because Turndown converts the children of its input node. The initial targeted Jest run produced `title` in place of `### title`.

A real WebKit test also reproduced the opt-in Markdown format intercepting rendered TSV copy. The regression now checks that native copy is retained in rendered TSV and compact Finder, and that both the app and expanded Quick Look preserve markers for a partial heading and a partial quote. Source-view behavior is unchanged. The full Jest suite passed (784 tests), as did the targeted WebKit cases and 18 native preference/diagnostics tests on the integrated candidate.
