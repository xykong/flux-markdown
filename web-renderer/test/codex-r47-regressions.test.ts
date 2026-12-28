/**
 * @jest-environment jsdom
 */
import { TextEncoder, TextDecoder } from 'util';

jest.mock('@hpcc-js/wasm-graphviz', () => {
    const fs = jest.requireActual('fs') as typeof import('fs');
    const nodePath = jest.requireActual('path') as typeof import('path');
    const bundlePath = nodePath.resolve(__dirname, '../node_modules/@hpcc-js/wasm-graphviz/dist/index.js');
    const raw = fs.readFileSync(bundlePath, 'utf8');
    const body = raw.replace(
        /export\s*\{([^}]+)\}\s*;?\s*(?:\/\/#[^\n]*)?\s*$/,
        (_match, exportsList: string) => {
            const entries = exportsList.split(',').map(part => {
                const m = part.trim().match(/^(\S+)\s+as\s+(\S+)$/);
                return m ? `${JSON.stringify(m[2])}: ${m[1]}` : `${JSON.stringify(part.trim())}: ${part.trim()}`;
            });
            return `return { ${entries.join(', ')} };`;
        }
    );
    const mod = (new Function(body) as () => { Graphviz: { load: () => Promise<unknown> } })();
    return { Graphviz: mod.Graphviz };
});

import '../src/index';
import { extractGraphvizImageRefs } from '../src/diagram-engines';
import { transpileTypstToLatex } from '../src/typst-renderer';

function setupShellDOM(): void {
    document.body.innerHTML = `
        <div id="reading-controls"></div>
        <div id="toc-sidebar"><ul id="toc-list"></ul></div>
        <div id="markdown-preview"></div>
        <div id="search-container" style="display:none"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
}

const VALID_PNG_1X1 = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

describe('Web renderer audit regressions (c48bc442)', () => {
    beforeAll(() => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
        if (typeof Element.prototype.scrollTo !== 'function') {
            Element.prototype.scrollTo = jest.fn();
        }
        if (typeof Element.prototype.scrollIntoView !== 'function') {
            Element.prototype.scrollIntoView = jest.fn();
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
    });

    beforeEach(() => {
        jest.useRealTimers();
        setupShellDOM();
        window.resetDocumentSurface?.();
        setupShellDOM();
    });

    afterEach(() => {
        jest.useRealTimers();
        window.resetDocumentSurface?.();
    });

    test('F-01: Graphviz DOT parser ignores image= inside quoted and HTML labels while still extracting real image attributes and IMG tags', async () => {
        expect(extractGraphvizImageRefs('digraph { A [label="an image=foo.png text"]; }')).toEqual([]);
        expect(extractGraphvizImageRefs('digraph { A [label="escaped \\" image=foo.png"]; }')).toEqual([]);
        expect(extractGraphvizImageRefs('digraph { A [label=<an image=foo.png text>]; }')).toEqual([]);
        expect(extractGraphvizImageRefs('digraph { A [label=image, shape=box]; image [label="node"]; }')).toEqual([]);
        expect(extractGraphvizImageRefs('digraph { /* image="c.png" */ // image="d.png"\n# image="e.png"\nA [label="ok"]; }')).toEqual([]);

        // Real DOT image attributes and HTML <IMG SRC> tags still resolve cleanly.
        expect(extractGraphvizImageRefs('digraph { A [image="logo.png"]; }')).toEqual(['logo.png']);
        expect(extractGraphvizImageRefs('digraph { A ["image"="a" + "b.png"]; }')).toEqual(['ab.png']);
        expect(extractGraphvizImageRefs('digraph { A [label="x" IMAGE=bare.png]; }')).toEqual(['bare.png']);
        expect(extractGraphvizImageRefs('digraph { A [label=<<TABLE><TR><TD><IMG SRC="icon.png"/></TD></TR></TABLE>>]; }')).toEqual(['icon.png']);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```dot\ndigraph { A [label="an image=foo.png text"]; }\n```\n\n```dot\ndigraph { A [image="logo.png",label="",shape=none]; }\n```',
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: { 'logo.png': VALID_PNG_1X1 },
                documentId: 'r47-f01',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const diagrams = preview.querySelectorAll('.graphviz-diagram svg');
        expect(diagrams.length).toBe(2);
        expect(diagrams[0].textContent).toContain('an image=foo.png text');
        expect(diagrams[1].querySelector('image')).not.toBeNull();
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });

    test('F-02: Quick Look Typst transpiler supports underbrace and overbrace in script, 2-arg, and standalone forms without MathJax errors', async () => {
        expect(transpileTypstToLatex('underbrace(x)_text')).toContain('\\underbrace{x}');
        expect(transpileTypstToLatex('overbrace(x)^text')).toContain('\\overbrace{x}');
        expect(transpileTypstToLatex('underbrace(x, y)')).toContain('\\underbrace{x}_{y}');
        expect(transpileTypstToLatex('overbrace(x, y)')).toContain('\\overbrace{x}^{y}');
        expect(transpileTypstToLatex('underbrace(x)')).toBe('\\underbrace{x}');
        expect(transpileTypstToLatex('overbrace(x)')).toBe('\\overbrace{x}');
        expect(transpileTypstToLatex('math.underbrace(a + b)_(n "terms")')).toContain('\\underbrace{a + b}');

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```typst\nunderbrace(x)_text\n```\n\n```typst\noverbrace(x)^text\n```\n\n```typst\nunderbrace(a + b, "sum")\n```\n\n```typst\noverbrace(a + b)^("top")\n```',
            {
                context: 'quicklook',
                documentId: 'r47-f02',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelector('.math-error')).toBeNull();
        const blocks = preview.querySelectorAll('.typst-transpiled svg');
        expect(blocks.length).toBe(4);
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });

    test('F-03: Quick Look Typst transpiler supports mat(...) and vec(...) with quoted delim, multiple rows, aligned cells, and #none', async () => {
        const alignedMat = transpileTypstToLatex('mat(delim: "[", x & y, z & w)');
        expect(alignedMat).toContain('\\begin{bmatrix}');
        expect(alignedMat).toContain('\\end{bmatrix}');
        expect(transpileTypstToLatex('mat(delim: "[", 1, 2; 3, 4)')).toBe('\\begin{bmatrix} 1 & 2 \\\\ 3 & 4 \\end{bmatrix}');
        expect(transpileTypstToLatex('mat(delim: "{", a, b; c, d)')).toBe('\\begin{Bmatrix} a & b \\\\ c & d \\end{Bmatrix}');
        expect(transpileTypstToLatex('mat(delim: "|", a, b; c, d)')).toBe('\\begin{vmatrix} a & b \\\\ c & d \\end{vmatrix}');
        expect(transpileTypstToLatex('mat(delim: "||", a, b; c, d)')).toBe('\\begin{Vmatrix} a & b \\\\ c & d \\end{Vmatrix}');
        expect(transpileTypstToLatex('mat(delim: #none, 1, 2; 3, 4)')).toBe('\\begin{matrix} 1 & 2 \\\\ 3 & 4 \\end{matrix}');
        expect(transpileTypstToLatex('vec(delim: "[", a, b, c)')).toBe('\\begin{bmatrix} a \\\\ b \\\\ c \\end{bmatrix}');
        expect(() => transpileTypstToLatex('mat(delim: #eval(1), 1, 2)')).toThrow(/Unexpected delimiter/i);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```typst\nmat(delim: "[", x & y, z & w)\n```\n\n```typst\nmat(delim: "[", 1, 2; 3, 4)\n```\n\n```typst\nvec(delim: "[", u, v)\n```',
            {
                context: 'quicklook',
                documentId: 'r47-f03',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelectorAll('.typst-transpiled svg').length).toBe(3);
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });

    test('F-04: Quick Look Typst transpiler supports lr(size: ...) options while still rejecting unsupported scripting', async () => {
        const sized = transpileTypstToLatex('lr(size: #20pt, (x+x+x))');
        expect(sized).toContain('\\left(');
        expect(sized).toContain('\\right)');
        expect(sized).toContain('\\vphantom{\\rule[-10pt]{0pt}{20pt}}');
        expect(transpileTypstToLatex('lr((x+x+x), size: 150%)')).toContain('\\left(');
        expect(() => transpileTypstToLatex('lr(size: #eval(1), (x))')).toThrow(/does not support/i);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```typst\nlr(size: #20pt, (x+x+x))\n```\n\n```typst\nlr(size: 150%, [a / b])\n```',
            {
                context: 'quicklook',
                documentId: 'r47-f04',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelectorAll('.typst-transpiled svg').length).toBe(2);
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });

    test('F-05: Quick Look Typst transpiler preserves escaped delimiters in lr(...) as stretchable \\left/\\right delimiters', async () => {
        expect(transpileTypstToLatex('lr(\\{sum_(i=1)^n i\\})')).toBe('{\\left\\{ \\sum_{i = 1}^n i \\right\\}}');
        expect(transpileTypstToLatex('lr(\\[a / b\\])')).toBe('{\\left[ \\frac{a}{b} \\right]}');
        expect(transpileTypstToLatex('lr(\\|a / b\\|)')).toBe('{\\left| \\frac{a}{b} \\right|}');
        expect(transpileTypstToLatex('lr(\\|\\|a / b\\|\\|)')).toBe('{\\left\\| \\frac{a}{b} \\right\\|}');
        // Outside lr(...), escaped braces still render as literal text glyphs.
        expect(transpileTypstToLatex('\\{ x \\}')).toContain('\\text{\\{}');

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```typst\nlr(\\{sum_(i=1)^n i\\})\n```\n\n```typst\nlr(\\[a / b\\])\n```\n\n```typst\nlr(\\|a / b\\|)\n```',
            {
                context: 'quicklook',
                documentId: 'r47-f05',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.typst-error')).toBeNull();
        const svgs = preview.querySelectorAll('.typst-transpiled svg');
        expect(svgs.length).toBe(3);
        // Assistive MathML must contain real stretchy <mo>{</mo> / <mo>}</mo> rather than <mtext>{</mtext>.
        const mml = preview.querySelector('.typst-transpiled mjx-assistive-mml')!;
        expect(mml.querySelector('mtext')).toBeNull();
        expect(mml.textContent).toContain('{');
        expect(mml.textContent).toContain('}');
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });
});
