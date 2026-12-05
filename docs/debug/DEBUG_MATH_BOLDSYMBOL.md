# Bold Greek symbols in LaTeX math

FluxMarkdown v1.64.942 reported `Undefined control sequence \boldsymbol`
in the main app and Quick Look renderer bundles. Both inline
`$\boldsymbol{\omega}$` and display math with
`\dot{\boldsymbol{\omega}}` reproduced it. The source document uses valid
LaTeX. The MathJax TeX package list included `ams` but not the separate
`boldsymbol` extension.

Acceptance covers inline and display math in a nested Markdown list, verifies
that bold omega remains bold under an accent and an adjacent ordinary omega
remains unchanged, and exercises the bundled renderer in app, Quick Look and
compact Finder contexts. The original document is not changed.

The engine test failed with syntax errors before the fix. The fix imports the
locked dependency's bundled extension and adds it to the explicit TeX package
list. Type checking, the production build, all 785 Jest tests and the focused
real WebKit regression passed. A separate WebKit probe loaded the original
document and rendered 132 math items with no math errors in each of the three
contexts. The full local WebKit runner stopped at its foreground-window policy;
its focused regression does not require foreground interaction.
