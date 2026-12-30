import {
  SVG_ARIA_IDREF_ATTRS,
  decodeLocalSVGFragmentId,
  readAnchorHref,
  rewriteSvgStylesheetIds,
  sanitizeDetachedSVGDocument,
  sanitizeDiagramFragment,
  sanitizeDiagramHTML,
  sanitizeDocumentFragment,
  sanitizeDocumentHTML,
  sanitizeMathHTML,
  sanitizeMathOutput,
  sanitizeSrcsetValue,
} from '../src/safe-html';

describe('document resource URI policy', () => {
  test.each([
    'plugin/assets/plugin.svg',
    'assets/pic.png',
    './assets/pic.svg',
    '../pic.svg',
    'chapter2/pic.svg',
    'pic.svg',
    'https://example.com/pic.svg',
    'local-md:///tmp/pic.svg',
    'file:///tmp/pic.svg',
    'file://localhost/tmp/pic.svg',
  ])('preserves passive resource reference %s', source => {
    const root = document.createElement('div');
    root.innerHTML = sanitizeDocumentHTML(`<img src="${source}"><a href="${source}">link</a>`);
    expect(root.querySelector('img')?.getAttribute('src')).toBe(source);
    expect(root.querySelector('a')?.getAttribute('href')).toBe(source);
  });

  test.each([
    'javascript:alert(1)',
    'JaVaScRiPt:alert(1)',
    'java&#x09;script:alert(1)',
    'vbscript:msgbox(1)',
    'custom-scheme:payload',
    'custom2:payload',
    'smb2://attacker/share',
    'file://evil.example/share/pic.png',
    'file:12',
  ])('rejects unsupported URI %s (WH-F08)', source => {
    const root = document.createElement('div');
    root.innerHTML = sanitizeDocumentHTML(`<img src="${source}" onerror="alert(1)"><a href="${source}">link</a>`);
    expect(root.querySelector('[src], [href], [onerror]')).toBeNull();
  });
});

describe('editor-style line references (issue 71)', () => {
  test.each([
    'notes.md:12',
    'notes.md:12:4',
    'Makefile:12',
    'src/文件.java:57',
    'src/../docs/notes.md:9',
    'Chapter.2.md:100',
  ])('keeps relative path with a line suffix clickable: %s', source => {
    const root = document.createElement('div');
    root.innerHTML = sanitizeDocumentHTML(`<a href="${source}">link</a>`);
    expect(root.querySelector('a')?.getAttribute('href')).toBe(source);
  });

  test.each(['javascript:1', 'JaVaScRiPt:1', 'vbscript:1', 'data:1', 'file:1'])(
    'still rejects a script-capable or file scheme with a numeric payload %s',
    source => {
      const root = document.createElement('div');
      root.innerHTML = sanitizeDocumentHTML(`<a href="${source}">link</a>`);
      expect(root.querySelector('[href]')).toBeNull();
    }
  );
});

describe('R63 safe-html regression coverage (WH-F01–WH-F11)', () => {
  test('WH-F01: forbids <template> across document, diagram, and math sanitizers', () => {
    const docOut = sanitizeDocumentHTML(
      '<template><img srcset="ok.png 1x, javascript:alert(1) 2x"><svg><use href="https://evil.example/x.svg#a"/></svg></template><p>ok</p>'
    );
    expect(docOut).not.toContain('<template');
    expect(docOut).not.toContain('javascript:');
    expect(docOut).not.toContain('evil.example');
    expect(docOut).toContain('<p>ok</p>');

    const diagOut = sanitizeDiagramHTML(
      '<template><svg><use href="https://evil.example/x.svg#a"/></svg></template><svg viewBox="0 0 10 10"><rect width="5" height="5"/></svg>'
    );
    expect(diagOut).not.toContain('<template');
    expect(diagOut).not.toContain('evil.example');

    const mathOut = sanitizeMathHTML(
      '<template><svg><use href="https://evil.example/g.svg#x"/><a href="https://evil.example">x</a><span style="background:url(https://evil.example/p.png)"></span></svg></template><span>ok</span>'
    );
    expect(mathOut).not.toContain('<template');
    expect(mathOut).not.toContain('evil.example');
    expect(mathOut).toContain('<span>ok</span>');
  });

  test('WH-F02: diagramPolicy & sanitizeDetachedSVGDocument sanitize srcset and enforce ALLOWED_DOCUMENT_URI_RE', () => {
    const dataPng = 'data:image/png;base64,iVBORw0KGgo=';
    const validSvg = `<svg xmlns="http://www.w3.org/2000/svg"><foreignObject><div xmlns="http://www.w3.org/1999/xhtml"><img srcset="${dataPng} 1x" alt="badge"/></div></foreignObject></svg>`;
    const diagHtml = sanitizeDiagramHTML(validSvg);
    expect(diagHtml).toContain(`srcset="${dataPng} 1x"`);

    const detached = sanitizeDetachedSVGDocument(validSvg);
    expect(detached).not.toBeNull();
    expect(detached!.svg.querySelector('img')?.getAttribute('srcset')).toBe(`${dataPng} 1x`);

    const mixedSvg = '<svg xmlns="http://www.w3.org/2000/svg"><foreignObject><div xmlns="http://www.w3.org/1999/xhtml"><img srcset="ok.png 1x, javascript:alert(1) 2x, file://evil.host/share/x.png 3x"/><a href="notes.md:12">line</a><a href="custom2:bad">bad</a></div></foreignObject></svg>';
    const diagFrag = sanitizeDiagramFragment(mixedSvg);
    expect(diagFrag.querySelector('img')?.getAttribute('srcset')).toBe('ok.png 1x');
    const links = Array.from(diagFrag.querySelectorAll('a'));
    expect(links[0]?.getAttribute('href')).toBe('notes.md:12');
    expect(links[1]?.getAttribute('href')).toBeNull();

    const detachedMixed = sanitizeDetachedSVGDocument(mixedSvg);
    expect(detachedMixed).not.toBeNull();
    expect(detachedMixed!.svg.querySelector('img')?.getAttribute('srcset')).toBe('ok.png 1x');
  });

  test('WH-F03: root <svg id> is included in clobbering ID rewrite and duplicate/ancestor <use> checks', () => {
    const rootClobber = '<svg xmlns="http://www.w3.org/2000/svg" id="title" width="100" height="50"><style>#title rect { fill: #00f; }</style><rect width="100" height="50" fill="#f00"/></svg>';
    const res = sanitizeDetachedSVGDocument(rootClobber);
    expect(res).not.toBeNull();
    expect(res!.unrewritableIdReferences).toBe(false);
    const newId = res!.svg.getAttribute('id');
    expect(newId).toMatch(/^flux-svg-id-\d+$/);
    expect(res!.svg.querySelector('style')?.textContent).toContain(`#${newId} rect`);

    const rootDup = sanitizeDocumentHTML('<svg id="box"><g id="box"><rect width="10" height="10"/></g><use href="#box"/></svg>');
    expect(rootDup).not.toContain('<use');
  });

  test('WH-F04: SVG <use> validation rejects indirect/ancestor cycles, dangling dependents, and math <defs><g> cycles', () => {
    const indirectCycle = sanitizeDocumentHTML(
      '<svg viewBox="0 0 10 10"><defs><g id="a"><use href="#b"/></g><g id="b"><use href="#a"/></g></defs><use href="#a"/></svg>'
    );
    expect(indirectCycle).not.toContain('<use');

    const ancestorCycle = sanitizeDocumentHTML(
      '<svg viewBox="0 0 10 10"><defs><use id="u1" href="#g1"/><g id="g1"><use href="#u1"/></g></defs><use href="#g1"/></svg>'
    );
    expect(ancestorCycle).not.toContain('<use');

    const danglingForward = sanitizeDocumentHTML(
      '<svg viewBox="0 0 10 10"><defs><use id="bad" href="#ok" xlink:href="https://evil.example/x.svg#a"/><rect id="ok" width="5" height="5"/></defs><use href="#bad"/></svg>'
    );
    expect(danglingForward).not.toContain('<use');

    const danglingReverse = sanitizeDocumentHTML(
      '<svg viewBox="0 0 10 10"><use href="#bad"/><defs><use id="bad" href="#ok" xlink:href="https://evil.example/x.svg#a"/><rect id="ok" width="5" height="5"/></defs></svg>'
    );
    expect(danglingReverse).not.toContain('<use');

    const mathSelfCycle = sanitizeMathOutput(
      '<svg><defs><g id="g1"><use href="#g1"/></g></defs><use href="#g1"/></svg>'
    );
    expect(mathSelfCycle.html).not.toContain('<use');
  });

  test('WH-F05: rewriteSvgStylesheetIds handles @keyframes and @-webkit-keyframes without flagging unrewritable', () => {
    const rename = new Map([['title', 'flux-svg-id-1'], ['forms', 'flux-svg-id-2']]);
    const css = `
      @keyframes pulse { 0% { fill: #abc; filter: url(#forms); } to { opacity: 1; } }
      @-webkit-keyframes fade { from { opacity: 0; } to { opacity: 1; } }
      #title rect { animation: pulse 2s infinite; }
    `;
    const res = rewriteSvgStylesheetIds(css, rename);
    expect(res.unrewritable).toBe(false);
    expect(res.css).toContain('fill: #abc;');
    expect(res.css).toContain('filter: url(#flux-svg-id-2);');
    expect(res.css).toContain('#flux-svg-id-1 rect');

    const animSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50"><title id="title">A</title><style>@keyframes pulse { from { opacity: 0.5; } to { opacity: 1; } } rect { animation: pulse 2s infinite; }</style><rect width="100" height="50" fill="#00f"/></svg>';
    const detached = sanitizeDetachedSVGDocument(animSvg);
    expect(detached).not.toBeNull();
    expect(detached!.unrewritableIdReferences).toBe(false);
  });

  test('WH-F06 & WH-F07: rewriteSvgStylesheetIds escapes special remapped IDs and handles advanced CSS selectors & url() escapes', () => {
    const specialMap = new Map([
      ['a.b', 'flux-gv-1-a.b'],
      ['ns:node', 'flux-gv-1-ns:node'],
      ['a"b', 'flux-gv-1-a"b'],
    ]);
    const escaped = rewriteSvgStylesheetIds('#a\\.b { fill: red; } #ns\\:node { fill: blue; } [id="a\\"b"] { fill: green; }', specialMap);
    expect(escaped.unrewritable).toBe(false);
    expect(escaped.css).toContain('#flux-gv-1-a\\.b');
    expect(escaped.css).toContain('#flux-gv-1-ns\\:node');
    expect(escaped.css).toContain('[id="flux-gv-1-a\\"b"]');

    const map = new Map([['body', 'flux-svg-id-1'], ['forms', 'flux-svg-id-2']]);
    expect(rewriteSvgStylesheetIds('[id="body"s] { fill: blue; }', map)).toEqual({
      css: '[id="flux-svg-id-1"] { fill: blue; }',
      unrewritable: false,
    });
    expect(rewriteSvgStylesheetIds('[id="body"i] { fill: blue; }', map).unrewritable).toBe(true);
    expect(rewriteSvgStylesheetIds('[id=\\62 ody] { fill: blue; }', map)).toEqual({
      css: '[id="flux-svg-id-1"] { fill: blue; }',
      unrewritable: false,
    });
    expect(rewriteSvgStylesheetIds('[/*c*/id="body" /* ] */] { fill: blue; }', map)).toEqual({
      css: '[id="flux-svg-id-1"] { fill: blue; }',
      unrewritable: false,
    });
    expect(rewriteSvgStylesheetIds('[\\69 d="body"] { fill: blue; }', map)).toEqual({
      css: '[id="flux-svg-id-1"] { fill: blue; }',
      unrewritable: false,
    });
    expect(rewriteSvgStylesheetIds('rect { clip-path: url("#\\66 orms"); }', map)).toEqual({
      css: 'rect { clip-path: url("#flux-svg-id-2"); }',
      unrewritable: false,
    });
    expect(rewriteSvgStylesheetIds('rect { clip-path: url(#forms', map).unrewritable).toBe(true);
    expect(rewriteSvgStylesheetIds('[id=body!] { fill: blue; }', map)).toEqual({
      css: '[id=body!] { fill: blue; }',
      unrewritable: false,
    });
  });

  test('WH-F09: strips author-supplied data-invalid-image-source while preserving sanitizer-generated sentinel', () => {
    const spoofed = sanitizeDocumentHTML('<img src="pic.png" data-invalid-image-source="true" alt="ok">');
    expect(spoofed).not.toContain('data-invalid-image-source');
    expect(spoofed).toContain('src="pic.png"');

    const invalidSrcset = sanitizeDocumentHTML('<img srcset="javascript:alert(1) 1x">');
    expect(invalidSrcset).toContain('data-invalid-image-source="true"');
  });

  test('WH-F10: sanitizeMathOutput strips MathML external href, background/poster, CSS escapes & image-set, and reports xlink:href links', () => {
    const mml = sanitizeMathOutput('<math><mi href="https://evil.example/phish">x</mi><mi href="#eq1">y</mi></math>');
    expect(mml.html).not.toContain('evil.example');
    expect(mml.links).toContain('#eq1');

    const svgLink = sanitizeMathOutput('<svg><a xlink:href="#missing"><text>1</text></a></svg>');
    expect(svgLink.links).toContain('#missing');
    expect(svgLink.html).toContain('href="#missing"');

    const bg = sanitizeMathOutput('<math><mtext><table background="https://evil.example/p.png"><tr><td>x</td></tr></table></mtext></math>');
    expect(bg.html).not.toContain('background=');
    expect(bg.blockedResources).toBe(true);

    const escapedStyle = sanitizeMathOutput('<span style="background-image: \\75 rl(\'https://evil.example/p.png\')">x</span>');
    expect(escapedStyle.html).not.toContain('style=');

    const imageSetStyle = sanitizeMathOutput('<span style="background-image: image-set(\'https://evil.example/p.png\' 1x)">x</span>');
    expect(imageSetStyle.html).not.toContain('style=');
  });

  test('WH-F11: direct unit contracts for helper exports', () => {
    expect(sanitizeSrcsetValue('ok.png 1x, javascript:alert(1) 2x')).toBe('ok.png 1x');
    expect(sanitizeSrcsetValue('javascript:alert(1) 1x')).toBeNull();
    expect(decodeLocalSVGFragmentId('#foo%20bar')).toBe('foo bar');
    expect(decodeLocalSVGFragmentId('https://example.com/#x')).toBeNull();
    expect(decodeLocalSVGFragmentId('#%E0%A4%A')).toBeNull();
    expect(SVG_ARIA_IDREF_ATTRS.has('aria-labelledby')).toBe(true);

    const frag = sanitizeDocumentFragment('<svg><a xlink:href="https://example.com/"><text>x</text></a></svg>');
    const anchor = frag.querySelector('a')!;
    expect(readAnchorHref(anchor)).toBe('https://example.com/');
  });
});
