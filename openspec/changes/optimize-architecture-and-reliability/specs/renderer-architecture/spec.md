## ADDED Requirements

### Requirement: Lazy diagram and math asset loading
The web renderer SHALL keep heavy diagram engines (Mermaid, Vega, Graphviz) and Typst WASM excluded from the initial eager document load, while retaining full rendering support including Mermaid math labels, MathJax 4 formulas, and Vega remote sample datasets.

#### Scenario: Plain Markdown initial load
- **WHEN** the renderer loads `index.html` for a Markdown document without Mermaid or Typst blocks
- **THEN** `dist/index.html` SHALL NOT emit a `modulepreload` for the Mermaid chunk
- **AND** Mermaid and Typst WASM chunks are not fetched during initial rendering

#### Scenario: QuickLook packaging excludes unused Typst WASM
- **WHEN** `FluxMarkdown.app` is built with its embedded `MarkdownPreview.appex`
- **THEN** `MarkdownPreview.appex` SHALL exclude unused Typst compiler/renderer WASM and Typst OTF fonts while retaining all assets needed by QuickLook Markdown, MathJax 4, transpiled Typst, Mermaid, Vega, Graphviz, and TSV previews

#### Scenario: External Vega sample data disclosure
- **WHEN** a Markdown document contains a Vega or Vega-Lite specification referencing an external HTTPS dataset URL
- **THEN** the renderer permits loading that specification's data source
- **AND** `docs/PRIVACY.md` discloses document-initiated external network requests honestly
