/**
 * Regression suite for all 15 web-renderer findings (W-F01..W-F15) plus render-driven
 * reading-state restoration automatic-origin propagation (Q-F01 / H-F02 renderer side).
 */
import { TextEncoder, TextDecoder } from 'util';

if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
}
if (typeof globalThis.TextDecoder === 'undefined') {
    (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
}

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
import {
    analyzeGraphvizImageRefs,
    extractGraphvizImageRefs,
    renderGraphvizDiagrams,
    renderVegaDiagrams,
    resetGraphvizWorkerForTesting,
} from '../src/diagram-engines';
import {
    setGraphvizWorkerImporterForTesting,
    resetGraphvizWorkerFactoryForTesting,
    type GraphvizWorkerLike,
} from '../src/graphviz-worker-factory';
import {
    setTypstMathEngineLoaderForTesting,
    transpileTypstToLatex,
} from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import {
    canExportDiagramHost,
    diagramSVG,
    diagramExportUnavailableReason,
    requestDiagramAction,
} from '../src/diagram-actions';
import { exportDocumentHTMLPackage } from '../src/html-export';
import {
    resetReadingHistory,
    restoreReadingState,
} from '../src/reading-state';
import { parseSVGLengthPx } from '../src/svg-image-layout';

const VALID_PNG_1X1 =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

function makePngDataUri(width: number, height: number): string {
    // Minimal PNG header + IHDR bytes sufficient for PNG dimension inspection.
    const buf = Buffer.alloc(33, 0);
    buf.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 0);
    buf.writeUInt32BE(13, 8);
    buf.write('IHDR', 12, 'ascii');
    buf.writeUInt32BE(width, 16);
    buf.writeUInt32BE(height, 20);
    buf[24] = 8;
    buf[25] = 6;
    return `data:image/png;base64,${buf.toString('base64')}`;
}

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="link-status-bar"></div>';
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-file-backed');
    window.__fluxLang = 'en';
    return document.getElementById('markdown-preview')!;
}

function normalizeMathMLTree(mathEl: Element): string {
    const walk = (el: Element): string => {
        const tag = el.localName.toLowerCase();
        const children = Array.from(el.children);
        if (children.length === 0) {
            return `<${tag}>${(el.textContent || '').trim()}</${tag}>`;
        }
        return `<${tag}>${children.map(walk).join('')}</${tag}>`;
    };
    return walk(mathEl);
}

describe('Round 61 web-renderer regressions (W-F01..W-F15 + Q-F01/H-F02 automatic save)', () => {
    let errorFeedbackPost: jest.Mock;
    let diagramActionPost: jest.Mock;
    let readingJourneyPost: jest.Mock;

    beforeEach(() => {
        jest.useRealTimers();
        jest.clearAllMocks();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        setTypstMathEngineLoaderForTesting(null);
        resetReadingHistory();
        setupShellDOM();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        errorFeedbackPost = jest.fn();
        diagramActionPost = jest.fn();
        readingJourneyPost = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: errorFeedbackPost },
                diagramAction: { postMessage: diagramActionPost },
                readingJourney: { postMessage: readingJourneyPost },
            },
        };
    });

    afterEach(() => {
        jest.useRealTimers();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        setTypstMathEngineLoaderForTesting(null);
        resetReadingHistory();
        window.resetDocumentSurface?.();
    });

    // W-F01 (P1): Bracketed first script must NOT capture the opposite free script slot on the base
    test('W-F01: T^[a+b]_i matches T_i^[a+b] (msubsup) while T^([a+b]_i) stays explicitly nested', async () => {
        expect(transpileTypstToLatex('T^[a+b]_i')).toBe('T_i^{[a + b]}');
        expect(transpileTypstToLatex('T_[a+b]^i')).toBe('T_{[a + b]}^i');
        expect(transpileTypstToLatex('T^([a+b]_i)')).toBe('T^{[a + b]_i}');
        expect(transpileTypstToLatex('T^[a+b]^2')).toBe('T^{[a + b]^2}');

        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '```typst\nT^[a+b]_i\n```',
            '```typst\nT_i^[a+b]\n```',
            '```typst\nT_[a+b]^i\n```',
            '```typst\nT^i_[a+b]\n```',
            '```typst\nT^([a+b]_i)\n```',
        ].join('\n\n');
        await window.renderMarkdown(md, { context: 'quicklook', documentId: 'r61-wf01', documentGeneration: 'g1' });
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect((await window.prepareExport()).status).toBe('ready');

        const mmls = Array.from(preview.querySelectorAll('mjx-assistive-mml math'));
        expect(mmls).toHaveLength(5);

        // Both orders of sup+sub on T must produce identical MathML trees with top-level msubsup.
        expect(mmls[0].querySelector('msubsup')).not.toBeNull();
        expect(normalizeMathMLTree(mmls[0])).toBe(normalizeMathMLTree(mmls[1]));

        expect(mmls[2].querySelector('msubsup')).not.toBeNull();
        expect(normalizeMathMLTree(mmls[2])).toBe(normalizeMathMLTree(mmls[3]));

        // Explicit nested control keeps msup with nested msub and differs from T^[a+b]_i.
        expect(mmls[4].querySelector('msubsup')).toBeNull();
        expect(mmls[4].querySelector('msup msub')).not.toBeNull();
        expect(normalizeMathMLTree(mmls[4])).not.toBe(normalizeMathMLTree(mmls[0]));
    });

    // W-F02 (P1): Unicode prefix radicals keep their operands across fractions, scripts, and grouping
    test('W-F02: Unicode radicals (√, ∛, ∜) bind operands before fractions and scripts', async () => {
        expect(transpileTypstToLatex('1/√2')).toBe('\\frac{1}{\\sqrt{2}}');
        expect(transpileTypstToLatex('√2/3')).toBe('\\frac{\\sqrt{2}}{3}');
        expect(transpileTypstToLatex('√(2/3)')).toBe('\\sqrt{\\frac{2}{3}}');
        expect(transpileTypstToLatex('x^√2')).toBe('x^\\sqrt{2}');
        expect(transpileTypstToLatex('x^√2_i')).toBe('x_i^\\sqrt{2}');
        expect(transpileTypstToLatex('∛x+1')).toBe('\\sqrt[3]{x} + 1');
        expect(transpileTypstToLatex('∜x+1')).toBe('\\sqrt[4]{x} + 1');
        expect(transpileTypstToLatex('√x^2')).toBe('\\sqrt{x^2}');
        expect(transpileTypstToLatex('√√2')).toBe('\\sqrt{\\sqrt{2}}');
        expect(() => transpileTypstToLatex('1 + √')).toThrow(/expected operand/i);
        expect(() => transpileTypstToLatex('√-x')).toThrow(/unsupported operand/i);

        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '```typst\n1/√2\n```',
            '```typst\n√2/3\n```',
            '```typst\n√(2/3)\n```',
            '```typst\nx^√2\n```',
            '```typst\n∛x+1\n```',
        ].join('\n\n');
        await window.renderMarkdown(md, { context: 'quicklook', documentId: 'r61-wf02', documentGeneration: 'g1' });
        expect(preview.querySelector('.typst-error')).toBeNull();
        const mmls = Array.from(preview.querySelectorAll('mjx-assistive-mml math'));
        expect(mmls).toHaveLength(5);

        // 1/√2 -> mfrac with msqrt(2) inside denominator
        const mfrac1 = mmls[0].querySelector('mfrac');
        expect(mfrac1).not.toBeNull();
        expect(mfrac1!.children[0].textContent?.trim()).toBe('1');
        expect(mfrac1!.children[1].querySelector('msqrt')?.textContent?.trim() ?? mfrac1!.children[1].textContent?.trim()).toBe('2');
        expect(mfrac1!.children[1].localName === 'msqrt' || mfrac1!.children[1].querySelector('msqrt') !== null).toBe(true);

        // √2/3 -> mfrac with msqrt(2) inside numerator and 3 in denominator
        const mfrac2 = mmls[1].querySelector('mfrac');
        expect(mfrac2).not.toBeNull();
        expect(mfrac2!.children[0].localName === 'msqrt' || mfrac2!.children[0].querySelector('msqrt') !== null).toBe(true);
        expect(mfrac2!.children[1].textContent?.trim()).toBe('3');

        // √(2/3) -> msqrt containing mfrac(2, 3)
        expect(mmls[2].querySelector('msqrt mfrac')).not.toBeNull();

        // x^√2 -> msup with msqrt(2) as exponent
        const msup = mmls[3].querySelector('msup');
        expect(msup).not.toBeNull();
        expect(msup!.children[0].textContent?.trim()).toBe('x');
        expect(msup!.children[1].localName === 'msqrt' || msup!.children[1].querySelector('msqrt') !== null).toBe(true);
        expect(msup!.children[1].textContent?.trim()).toBe('2');

        // ∛x+1 -> mroot(x, 3) followed by + 1
        const mroot = mmls[4].querySelector('mroot');
        expect(mroot).not.toBeNull();
        expect(mroot!.children[0].textContent?.trim()).toBe('x');
        expect(mroot!.children[1].textContent?.trim()).toBe('3');
    });

    // W-F03 (P2): Relocated footnote definitions inside blockquotes or lists are excluded from partial copy and deduplicated on Select All
    test('W-F03: Copy as Markdown excludes unselected relocated footnote defs and keeps single owner on Select All', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const quoteMd = 'test[^x]\n\n> quote\n>\n> [^x]: separate body';
        await window.renderMarkdown(quoteMd, { context: 'app', documentId: 'r61-wf03-quote', documentGeneration: 'g1' });

        // Selecting only `quote` inside the blockquote must NOT leak `[^x]: separate body`.
        const quoteP = preview.querySelector('blockquote p')!;
        const partialRange = document.createRange();
        partialRange.selectNodeContents(quoteP);
        const partialCopy = selectedContent(preview, partialRange, 'markdown');
        expect(partialCopy).toBe('> quote');

        // Selecting the whole preview must include `[^x]: separate body` exactly ONCE without `> ` prefix.
        const fullRange = document.createRange();
        fullRange.selectNodeContents(preview);
        const fullCopy = selectedContent(preview, fullRange, 'markdown')!;
        expect(fullCopy.match(/\[\^x\]:/g)).toHaveLength(1);
        expect(fullCopy).not.toContain('> [^x]:');
        expect(fullCopy).toContain('> quote');
        expect(fullCopy).toContain('[^x]: separate body');

        // Re-rendering the full copy must preserve the exact block structure (no extra empty blockquote).
        await window.renderMarkdown(fullCopy, { context: 'app', documentId: 'r61-wf03-rerender', documentGeneration: 'g2' });
        const blockquotes = preview.querySelectorAll('blockquote');
        expect(blockquotes).toHaveLength(1);
        expect(blockquotes[0].textContent?.trim()).toBe('quote');
        expect(preview.querySelectorAll('li.footnote-item')).toHaveLength(1);

        // Nested list containing a relocated footnote definition
        const listMd = 'ref[^n]\n\n- outer\n  - inner\n  - [^n]: nested note';
        await window.renderMarkdown(listMd, { context: 'app', documentId: 'r61-wf03-list', documentGeneration: 'g3' });
        const outerUl = preview.querySelector('#markdown-preview > ul')!;
        const listRange = document.createRange();
        listRange.selectNodeContents(outerUl);
        const listPartial = selectedContent(preview, listRange, 'markdown')!;
        expect(listPartial).not.toContain('[^n]:');
        expect(listPartial).toContain('outer');
        expect(listPartial).toContain('inner');

        const listFullRange = document.createRange();
        listFullRange.selectNodeContents(preview);
        const listFull = selectedContent(preview, listFullRange, 'markdown')!;
        expect(listFull.match(/\[\^n\]:/g)).toHaveLength(1);
        expect(listFull).toContain('[^n]: nested note');
    });

    // W-F04 (P2): Shortcut reference `[x]: doc.md` never leaks into checked task items; tabs & uppercase X work
    test('W-F04: Task list markers strip before inline link resolution and honor tab separators and uppercase X', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '- [x] Task',
            '- [X] Upper',
            '- [x]\tTabTask',
            '- [ ] See [ref][x]',
            '',
            '[x]: doc.md',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', documentId: 'r61-wf04', documentGeneration: 'g1' });

        const items = Array.from(preview.querySelectorAll('li.task-list-item'));
        expect(items).toHaveLength(4);
        expect(preview.querySelector('ul.contains-task-list')).not.toBeNull();

        const checkboxes = items.map(li => li.querySelector<HTMLInputElement>('input.task-list-item-checkbox'));
        expect(checkboxes.map(cb => cb?.checked)).toEqual([true, true, true, false]);

        // No leaked shortcut link in the first three items; genuine link survives in item 4.
        expect(items[0].querySelector('a')).toBeNull();
        expect(items[0].textContent?.trim()).toBe('Task');
        expect(items[1].querySelector('a')).toBeNull();
        expect(items[1].textContent?.trim()).toBe('Upper');
        expect(items[2].querySelector('a')).toBeNull();
        expect(items[2].textContent?.trim()).toBe('TabTask');
        expect(items[3].querySelector('a')?.getAttribute('href')).toBe('doc.md');
        expect(items[3].querySelector('a')?.textContent).toBe('ref');

        const ul = preview.querySelector('ul')!;
        expect(blockPlainText(ul)).toBe('[x] Task\n[x] Upper\n[x] TabTask\n[ ] See ref');

        const range = document.createRange();
        range.selectNodeContents(ul);
        const copiedMd = selectedContent(preview, range, 'markdown')!;
        expect(copiedMd).not.toContain('[x](doc.md)');
        expect(copiedMd).toContain('[ref](doc.md)');
        expect(copiedMd).toContain('TabTask');
    });

    // W-F05 (P2): Flat and nested task lists run in O(n) with preserved list and item classes
    test('W-F05: Large flat and nested task lists render linearly without quadratic parent scans', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const buildFlat = (n: number) => Array.from({ length: n }, (_, idx) => `- [x] done ${idx}`).join('\n');

        const tSmall0 = Date.now();
        await window.renderMarkdown(buildFlat(200), { context: 'app', documentId: 'r61-wf05-a', documentGeneration: 'g1' });
        const tSmall = Math.max(1, Date.now() - tSmall0);
        expect(preview.querySelectorAll('ul.contains-task-list')).toHaveLength(1);
        expect(preview.querySelectorAll('li.task-list-item')).toHaveLength(200);

        const tLarge0 = Date.now();
        await window.renderMarkdown(buildFlat(1200), { context: 'app', documentId: 'r61-wf05-b', documentGeneration: 'g2' });
        const tLarge = Date.now() - tLarge0;
        expect(preview.querySelectorAll('ul.contains-task-list')).toHaveLength(1);
        expect(preview.querySelectorAll('li.task-list-item')).toHaveLength(1200);
        // Should remain fast (well below quadratic blowup) even on 1,200 items.
        expect(tLarge).toBeLessThan(Math.max(4000, tSmall * 25));

        // Nested task + non-task lists keep exact class placement.
        const nestedMd = [
            '- [x] parent task',
            '  - [ ] nested task',
            '  - plain item',
            '    - plain nested child',
        ].join('\n');
        await window.renderMarkdown(nestedMd, { context: 'app', documentId: 'r61-wf05-c', documentGeneration: 'g3' });
        const allUls = Array.from(preview.querySelectorAll('ul'));
        expect(allUls).toHaveLength(3);
        expect(allUls[0].classList.contains('contains-task-list')).toBe(true);
        expect(allUls[1].classList.contains('contains-task-list')).toBe(true);
        expect(allUls[2].classList.contains('contains-task-list')).toBe(false);
    });

    // W-F06 (P2): Base64 SVG and PNG data URIs carry true image dimensions to Graphviz (not 48x48 fallback)
    test('W-F06: Graphviz reads real dimensions from Base64 SVG and non-square PNG data URIs', async () => {
        const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" width="260" height="20"><rect width="260" height="20" fill="#2563eb"/></svg>';
        const svgBase64Uri = `data:image/svg+xml;base64,${Buffer.from(svgMarkup, 'utf8').toString('base64')}`;
        const svgEncodedUri = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svgMarkup)}`;
        const pngBase64Uri = makePngDataUri(240, 40);

        const capturedRequests: Array<{ images?: Array<{ path: string; width: string; height: string }> }> = [];
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = [
            '<pre class="hljs"><code class="language-dot">digraph { a [image="b64.svg" label="" shape=none]; b [image="pct.svg" label="" shape=none]; c [image="wide.png" label="" shape=none]; }</code></pre>',
        ].join('');
        const assetMap: Record<string, string> = {
            'b64.svg': svgBase64Uri,
            'pct.svg': svgEncodedUri,
            'wide.png': pngBase64Uri,
        };
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            resolveImage: (src) => ({ resolved: assetMap[src] ?? src, isSupported: true }),
            dotExecutor: (_src, _fmt, opts) => {
                capturedRequests.push(opts ?? {});
                return '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="80"><image href="b64.svg" width="260" height="20"/><image href="pct.svg" width="260" height="20"/><image href="wide.png" width="240" height="40"/></svg>';
            },
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        expect(capturedRequests).toHaveLength(1);
        const imgs = capturedRequests[0].images ?? [];
        const byPath = new Map(imgs.map(i => [i.path, i]));
        expect(byPath.get('b64.svg')).toEqual({ path: 'b64.svg', width: '260px', height: '20px' });
        expect(byPath.get('pct.svg')).toEqual({ path: 'pct.svg', width: '260px', height: '20px' });
        expect(byPath.get('wide.png')).toEqual({ path: 'wide.png', width: '240px', height: '40px' });

        // End-to-end real Graphviz WASM geometry parity between Base64 and percent-encoded SVG via imageAliases/imageAssets
        await window.renderMarkdown(
            '```dot\ndigraph { A [image="a.svg" label="" shape=none]; B [image="b.svg" label="" shape=none]; A -> B; }\n```',
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageAliases: { 'a.svg': 'k-b64', 'b.svg': 'k-pct' },
                imageAssets: { 'k-b64': svgBase64Uri, 'k-pct': svgEncodedUri },
                documentId: 'r61-wf06-wasm',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const renderedImgs = Array.from(preview.querySelectorAll('.graphviz-diagram svg image'));
        expect(renderedImgs).toHaveLength(2);
        const w0 = parseSVGLengthPx(renderedImgs[0].getAttribute('width'));
        const h0 = parseSVGLengthPx(renderedImgs[0].getAttribute('height'));
        const w1 = parseSVGLengthPx(renderedImgs[1].getAttribute('width'));
        const h1 = parseSVGLengthPx(renderedImgs[1].getAttribute('height'));
        expect(w0).toBeCloseTo(w1!, 2);
        expect(h0).toBeCloseTo(h1!, 2);
        expect(w0!).toBeGreaterThan(h0! * 5);
    });

    // W-F07 (P2): DOT angle-delimited image filenames (`image=<d.svg>`) and escaped newline continuations (`"e\\\nf.svg"`)
    test('W-F07: Graphviz extracts angle-delimited and line-continued DOT image filenames cleanly', async () => {
        expect(extractGraphvizImageRefs('digraph { a [image=<d.svg> label="" shape=none] }')).toEqual(['d.svg']);
        expect(extractGraphvizImageRefs('digraph { a [image="e\\\nf.svg" label="" shape=none] }')).toEqual(['ef.svg']);
        expect(extractGraphvizImageRefs('digraph { a [image="e\\\r\nf.svg" label="" shape=none] }')).toEqual(['ef.svg']);

        const preview = document.getElementById('markdown-preview')!;
        const svgTiny = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="32" height="16"><rect width="32" height="16" fill="green"/></svg>');
        await window.renderMarkdown(
            [
                '```dot',
                'digraph { a [image=<d.svg> label="" shape=none] }',
                '```',
                '',
                '```dot',
                'digraph { a [image="e\\',
                'f.svg" label="" shape=none] }',
                '```',
            ].join('\n'),
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: { 'd.svg': svgTiny, 'ef.svg': svgTiny },
                documentId: 'r61-wf07',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        expect(preview.querySelectorAll('.graphviz-diagram svg image')).toHaveLength(2);
        expect((await window.prepareExport()).status).toBe('ready');
    });

    // W-F08 (P2): Cleared or unused DOT image defaults must NOT reject valid graphs; inherited defaults remain required
    test('W-F08: Graphviz distinguishes candidate defaults from effective required images', async () => {
        const cleared = analyzeGraphvizImageRefs('digraph { node [image="default.svg"]; a[image=""]; a -> a }');
        expect(cleared.candidateRefs).toEqual(['default.svg']);
        expect(cleared.requiredRefs).toEqual([]);

        const unused = analyzeGraphvizImageRefs('digraph { node [image="unused.svg"]; }');
        expect(unused.candidateRefs).toEqual(['unused.svg']);
        expect(unused.requiredRefs).toEqual([]);

        const inherited = analyzeGraphvizImageRefs('digraph { node [image="default.svg"]; a[image=""]; b; a -> b }');
        expect(inherited.requiredRefs).toEqual(['default.svg']);

        const preview = document.getElementById('markdown-preview')!;
        const svgDefault = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="24" height="24" fill="blue"/></svg>');
        await window.renderMarkdown(
            [
                '```dot',
                'digraph { node [image="default.svg"]; a[image=""]; a -> a }',
                '```',
                '',
                '```dot',
                'digraph { node [image="unused.svg"]; }',
                '```',
                '',
                '```dot',
                'digraph { node [image="default.svg"]; a[image=""]; b; a -> b }',
                '```',
            ].join('\n'),
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: { 'default.svg': svgDefault, 'unused.svg': svgDefault },
                documentId: 'r61-wf08',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        expect(preview.querySelectorAll('.graphviz-diagram')).toHaveLength(3);
        // Only the 3rd diagram has a node inheriting default.svg -> 1 rendered <image>.
        expect(preview.querySelectorAll('.graphviz-diagram svg image')).toHaveLength(1);
        expect((await window.prepareExport()).status).toBe('ready');

        // Control: when a genuinely required inherited image is omitted by layout, error is still surfaced.
        preview.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { node [image="default.svg"]; a[image=""]; b; a -> b }</code></pre>';
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            dotExecutor: () => '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="44"><text>b</text></svg>',
        });
        expect(preview.querySelector('.graphviz-error')).not.toBeNull();
        expect(preview.querySelector('.graphviz-error-message')?.textContent).toContain('default.svg');
    });

    // W-F09 (P2): SVG ID renaming updates <style> #id selectors, CSS url(#id), and ARIA ID refs while preserving hex colors
    test('W-F09: SVG export rewrites stylesheet #id selectors, local CSS url(#id), and aria-labelledby while keeping hex colors', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const svgStyled = [
            '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50" aria-labelledby="title">',
            '  <title id="title">Blue logo</title>',
            '  <defs><clipPath id="forms"><rect width="100" height="50"/></clipPath></defs>',
            '  <style>#body { display: inline; fill: #abc; clip-path: url(#forms); }</style>',
            '  <rect id="body" display="none" width="100" height="50"/>',
            '</svg>',
        ].join('\n');
        const svgUnrewritable = [
            '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50">',
            '  <style>[id^="body"] { display: inline; fill: blue; }</style>',
            '  <rect id="body" display="none" width="100" height="50"/>',
            '</svg>',
        ].join('\n');

        const b64Styled = Buffer.from(svgStyled, 'utf8').toString('base64');
        const b64Unrewritable = Buffer.from(svgUnrewritable, 'utf8').toString('base64');
        await window.renderMarkdown(
            `![Styled](data:image/svg+xml;base64,${b64Styled})\n\n![Unrewritable](data:image/svg+xml;base64,${b64Unrewritable})`,
            { context: 'app', documentId: 'r61-wf09', documentGeneration: 'g1' }
        );
        const imgs = Array.from(preview.querySelectorAll('img'));
        expect(imgs).toHaveLength(2);
        for (const img of imgs) {
            Object.defineProperty(img, 'complete', { value: true, configurable: true });
            Object.defineProperty(img, 'naturalWidth', { value: 100, configurable: true });
            Object.defineProperty(img, 'naturalHeight', { value: 50, configurable: true });
            img.dispatchEvent(new Event('load'));
        }
        const [styledHost, unrewritableHost] = Array.from(preview.querySelectorAll('.svg-image-diagram'));
        expect(canExportDiagramHost(styledHost)).toBe(true);
        expect(diagramExportUnavailableReason(unrewritableHost)).not.toBeNull();
        expect(() => diagramSVG(unrewritableHost)).toThrow();

        const serialized = diagramSVG(styledHost);
        const doc = new DOMParser().parseFromString(serialized, 'image/svg+xml');
        const rootSvg = doc.documentElement;
        const titleId = doc.querySelector('title')?.getAttribute('id') || '';
        const rectId = doc.querySelector('rect[display="none"]')?.getAttribute('id') || '';
        const clipId = doc.querySelector('clipPath')?.getAttribute('id') || '';
        expect(titleId).toMatch(/^flux-svg-id-/);
        expect(rectId).toMatch(/^flux-svg-id-/);
        expect(clipId).toMatch(/^flux-svg-id-/);
        expect(rootSvg.getAttribute('aria-labelledby')).toBe(titleId);
        const styleText = doc.querySelector('style')?.textContent || '';
        expect(styleText).toContain(`#${rectId}`);
        expect(styleText).toContain(`url(#${clipId})`);
        expect(styleText).toContain('#abc');
        expect(styleText).not.toContain('#body');

        // Verify posted SVG for copy, png, and svg actions.
        for (const action of ['copy', 'png', 'svg'] as const) {
            diagramActionPost.mockClear();
            requestDiagramAction(styledHost, action);
            expect(diagramActionPost).toHaveBeenCalledTimes(1);
            const posted = diagramActionPost.mock.calls[0][0];
            expect(posted.action).toBe(action);
            const postedDoc = new DOMParser().parseFromString(posted.svg, 'image/svg+xml');
            const pTitleId = postedDoc.querySelector('title')?.getAttribute('id') || '';
            const pRectId = postedDoc.querySelector('rect[display="none"]')?.getAttribute('id') || '';
            const pClipId = postedDoc.querySelector('clipPath')?.getAttribute('id') || '';
            expect(pTitleId).toMatch(/^flux-svg-id-/);
            expect(pRectId).toMatch(/^flux-svg-id-/);
            expect(pClipId).toMatch(/^flux-svg-id-/);
            expect(postedDoc.documentElement.getAttribute('aria-labelledby')).toBe(pTitleId);
            const pStyle = postedDoc.querySelector('style')?.textContent || '';
            expect(pStyle).toContain(`#${pRectId}`);
            expect(pStyle).toContain(`url(#${pClipId})`);
            expect(pStyle).toContain('#abc');
            window.diagramActionResult(posted.id, posted.generation, action === 'copy' ? 'copied' : 'saved', action);
        }
    });

    // W-F10 (P2): Percent-encoded local SVG fragments survive sanitization and HTML package export
    test('W-F10: Percent-encoded local SVG <use> fragments resolve once while invalid/cyclic/ambiguous targets are dropped', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '<svg id="s-encoded" width="20" height="20"><defs><rect id="矩形" width="20" height="20"/></defs><use href="#%E7%9F%A9%E5%BD%A2"/></svg>',
            '<svg id="s-literal" width="20" height="20"><defs><rect id="矩形" width="20" height="20"/></defs><use href="#矩形"/></svg>',
            '<svg id="s-pct" width="20" height="20"><defs><rect id="a%b" width="20" height="20"/></defs><use href="#a%25b"/></svg>',
            '<svg id="s-nested" width="20" height="20"><defs><rect id="矩形" width="20" height="20"/><use id="层" href="#%E7%9F%A9%E5%BD%A2"/></defs><use href="#%E5%B1%82"/></svg>',
            '<svg id="s-malformed" width="20" height="20"><defs><rect id="x" width="20" height="20"/></defs><use href="#%ZZ"/></svg>',
            '<svg id="s-ambig" width="20" height="20"><defs><rect id="矩形" width="20" height="20"/><rect id="矩形" width="10" height="10"/></defs><use href="#%E7%9F%A9%E5%BD%A2"/></svg>',
            '<svg id="s-cycle" width="20" height="20"><defs><use id="环" href="#%E7%8E%AF"/></defs><use href="#%E7%8E%AF"/></svg>',
        ].join('\n\n');
        await window.renderMarkdown(md, { context: 'app', documentId: 'r61-wf10', documentGeneration: 'g1' });

        expect(preview.querySelector('#s-encoded use')?.getAttribute('href')).toBe('#%E7%9F%A9%E5%BD%A2');
        expect(preview.querySelector('#s-literal use')?.getAttribute('href')).toBe('#矩形');
        expect(preview.querySelector('#s-pct use')?.getAttribute('href')).toBe('#a%25b');
        expect(preview.querySelectorAll('#s-nested use')).toHaveLength(2);
        expect(preview.querySelector('#s-malformed use')).toBeNull();
        expect(preview.querySelector('#s-ambig use')).toBeNull();
        expect(preview.querySelector('#s-cycle use')).toBeNull();

        const pkg = await exportDocumentHTMLPackage();
        const pkgDoc = new DOMParser().parseFromString(pkg.html, 'text/html');
        expect(pkgDoc.querySelector('#s-encoded use')?.getAttribute('href')).toBe('#%E7%9F%A9%E5%BD%A2');
        expect(pkgDoc.querySelector('#s-pct use')?.getAttribute('href')).toBe('#a%25b');
        expect(pkgDoc.querySelector('#s-malformed use')).toBeNull();
    });

    // W-F11 (P2): Pending scroll restoration return frame must NOT undo an intervening explicit host jump
    test('W-F11: Explicit navigateDocumentPosition invalidates pending restoration nudge return frame', async () => {
        const preview = document.getElementById('markdown-preview')!;
        let simY = 0;
        let nextFrameId = 1;
        const frameQueue = new Map<number, FrameRequestCallback>();
        const origRaf = window.requestAnimationFrame;
        const origCancel = window.cancelAnimationFrame;

        Object.defineProperty(window, 'scrollY', { get: () => simY, configurable: true });
        Object.defineProperty(window, 'scrollX', { get: () => 0, configurable: true });
        window.scrollTo = jest.fn((arg1: unknown, arg2?: unknown) => {
            if (typeof arg1 === 'object' && arg1 !== null && 'top' in arg1) {
                simY = Number((arg1 as { top: number }).top);
            } else if (typeof arg2 === 'number') {
                simY = arg2;
            }
        });
        window.scrollBy = jest.fn((arg1: unknown, arg2?: unknown) => {
            if (typeof arg1 === 'object' && arg1 !== null && 'top' in arg1) {
                simY += Number((arg1 as { top: number }).top);
            } else if (typeof arg2 === 'number') {
                simY += arg2;
            }
        });
        window.requestAnimationFrame = ((cb: FrameRequestCallback) => {
            const id = nextFrameId++;
            frameQueue.set(id, cb);
            return id;
        }) as typeof window.requestAnimationFrame;
        window.cancelAnimationFrame = ((id: number) => {
            frameQueue.delete(id);
        }) as typeof window.cancelAnimationFrame;

        const drainOneFrame = (): boolean => {
            const first = frameQueue.entries().next();
            if (first.done) return false;
            const [id, cb] = first.value;
            frameQueue.delete(id);
            cb(performance.now());
            return true;
        };

        try {
            await window.renderMarkdown('# Start\n\nBody\n\n# End\n\nTail', {
                context: 'app',
                documentId: 'r61-wf11',
                documentGeneration: 'g1',
            });
            const startH = preview.querySelector('#start') as HTMLElement;
            const endH = preview.querySelector('#end') as HTMLElement;
            expect(startH).not.toBeNull();
            expect(endH).not.toBeNull();
            startH.getBoundingClientRect = () => ({ top: 200 - simY, bottom: 230 - simY, left: 0, right: 600, width: 600, height: 30, x: 0, y: 200 - simY, toJSON: () => ({}) });
            startH.getClientRects = () => [{ top: 200 - simY, bottom: 230 - simY, left: 0, right: 600, width: 600, height: 30, x: 0, y: 200 - simY, toJSON: () => ({}) }] as unknown as DOMRectList;
            endH.getBoundingClientRect = () => ({ top: 950 - simY, bottom: 980 - simY, left: 0, right: 600, width: 600, height: 30, x: 0, y: 950 - simY, toJSON: () => ({}) });
            endH.scrollIntoView = jest.fn(() => { simY = 950; });
            preview.getBoundingClientRect = () => ({ top: 0, bottom: 1400, left: 0, right: 600, width: 600, height: 1400, x: 0, y: 0, toJSON: () => ({}) });
            endH.getClientRects = () => [{ top: 950 - simY, bottom: 980 - simY, left: 0, right: 600, width: 600, height: 30, x: 0, y: 950 - simY, toJSON: () => ({}) }] as unknown as DOMRectList;

            // Clear any startup frames before exercising restore + jump.
            frameQueue.clear();
            restoreReadingState({ id: 'start', hash: '', index: 0, top: 0, scrollY: 200, zoom: 1, mode: 'preview' });
            expect(simY).toBe(200);
            expect(drainOneFrame()).toBe(true); // outer frame -> schedules inner
            expect(drainOneFrame()).toBe(true); // inner frame -> resyncScrollPosition nudges 200 -> 199
            expect(simY).toBe(199);

            // Host explicit jump arrives before the return frame!
            expect(window.navigateDocumentPosition({ anchor: 'end' })).toBe(true);
            expect(simY).toBe(950);
            window.dispatchEvent(new Event('scroll'));

            // Drain any remaining frames: Y MUST stay at 950, never snapping back to 200.
            while (drainOneFrame()) { /* drain */ }
            expect(simY).toBe(950);

            // Control: without an explicit jump, the nudge's own scroll event still allows return to 200.
            simY = 0;
            frameQueue.clear();
            restoreReadingState({ id: 'start', hash: '', index: 0, top: 0, scrollY: 200, zoom: 1, mode: 'preview' });
            expect(simY).toBe(200);
            expect(drainOneFrame()).toBe(true);
            expect(drainOneFrame()).toBe(true);
            expect(simY).toBe(199);
            window.dispatchEvent(new Event('scroll')); // nudge's own programmatic scroll
            expect(drainOneFrame()).toBe(true);
            expect(simY).toBe(200);
        } finally {
            window.requestAnimationFrame = origRaf;
            window.cancelAnimationFrame = origCancel;
        }
    });

    // W-F12 (P2): Graphviz and Vega deadlines offer localized timeout guidance and Retry (not openDocument)
    test('W-F12: Graphviz and Vega timeouts route to timeout guidance and recoveryAction retry while syntax errors keep openDocument', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // 1. Graphviz timeout via hanging worker
        class HangingGraphvizWorker implements GraphvizWorkerLike {
            terminated = false;
            postMessage(): void { /* never replies */ }
            terminate(): void { this.terminated = true; }
            addEventListener(): void {}
            removeEventListener(): void {}
        }
        const worker = new HangingGraphvizWorker();
        await window.renderMarkdown('```dot\ndigraph { a -> b }\n```', {
            context: 'app',
            isFileBacked: true,
            documentId: 'r61-wf12-gv',
            documentGeneration: 'g1',
        });
        // Replace with fresh pre to drive renderGraphvizDiagrams directly with a short 25ms timeout on the committed generation
        preview.innerHTML = '<pre class="hljs" data-source-line="1" data-source-line-end="3"><code class="language-dot">digraph { a -> b }</code></pre>';
        errorFeedbackPost.mockClear();
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            workerFactory: () => worker,
            timeoutMs: 25,
        });
        const gvTimeoutErr = preview.querySelector('.graphviz-error.graphviz-timeout-error');
        expect(gvTimeoutErr).not.toBeNull();
        expect(gvTimeoutErr!.getAttribute('data-graphviz-failure')).toBe('timeout');
        expect(gvTimeoutErr!.querySelector('.graphviz-error-guidance')?.textContent).toMatch(/did not finish rendering in time/i);
        expect(worker.terminated).toBe(true);
        await new Promise(r => setTimeout(r, 20));
        const gvRecoverBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(gvRecoverBtn).not.toBeNull();
        expect(gvRecoverBtn!.textContent).toMatch(/try again/i);
        gvRecoverBtn!.click();
        const gvRecoverCall = errorFeedbackPost.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'graphviz');
        expect(gvRecoverCall?.[0]?.recoveryAction).toBe('retry');

        // 2. Vega-Lite timeout via hanging view.toSVG()
        preview.innerHTML = '<pre class="hljs" data-source-line="1" data-source-line-end="3"><code class="language-vega-lite">{"mark":"text","data":{"values":[{"t":"hi"}]},"encoding":{"text":{"field":"t"}}}</code></pre>';
        errorFeedbackPost.mockClear();
        const vegaLiteReal = await import('vega-lite');
        const vegaReal = await import('vega');
        const hangingVegaMod = {
            ...vegaReal,
            View: class HangingView {
                toSVG(): Promise<string> { return new Promise(() => {}); }
                finalize(): void {}
            },
        } as unknown as typeof import('vega');
        await renderVegaDiagrams([preview], 'light', () => true, () => {}, preview, false, undefined, {
            timeoutMs: 40,
            loadVega: async () => hangingVegaMod,
            loadVegaLite: async () => vegaLiteReal,
        });
        const vegaTimeoutErr = preview.querySelector('.vega-error.vega-timeout-error');
        expect(vegaTimeoutErr).not.toBeNull();
        expect(vegaTimeoutErr!.getAttribute('data-vega-failure')).toBe('timeout');
        expect(vegaTimeoutErr!.querySelector('.vega-error-guidance')?.textContent).toMatch(/did not finish rendering in time/i);
        await new Promise(r => setTimeout(r, 20));
        const vegaRecoverBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(vegaRecoverBtn).not.toBeNull();
        expect(vegaRecoverBtn!.textContent).toMatch(/try again/i);
        vegaRecoverBtn!.click();
        const vegaRecoverCall = errorFeedbackPost.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'vega');
        expect(vegaRecoverCall?.[0]?.recoveryAction).toBe('retry');

        // 3. Control: actual Vega syntax error keeps `openDocument`
        preview.innerHTML = '<pre class="hljs" data-source-line="1" data-source-line-end="3"><code class="language-vega">{not valid json</code></pre>';
        errorFeedbackPost.mockClear();
        await renderVegaDiagrams([preview], 'light', () => true, () => {}, preview, false, undefined, {
            loadVega: async () => vegaReal,
        });
        expect(preview.querySelector('.vega-error')).not.toBeNull();
        expect(preview.querySelector('.vega-timeout-error')).toBeNull();
        await new Promise(r => setTimeout(r, 20));
        preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.click();
        const vegaSyntaxRecover = errorFeedbackPost.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'vega');
        expect(vegaSyntaxRecover?.[0]?.recoveryAction).toBe('openDocument');

        // 4. Control: superseded/aborted Graphviz work stays silent
        preview.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { a -> b }</code></pre>';
        const ac = new AbortController();
        setTimeout(() => ac.abort(), 10);
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            workerFactory: () => new HangingGraphvizWorker(),
            signal: ac.signal,
            timeoutMs: 500,
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
    });

    // W-F13 (P2): Rejected inner ./math-engine import inside Typst transpilation emits moduleUnavailable + retry
    test('W-F13: Inner Typst math-engine import failure classifies as moduleUnavailable retry and recovers on retry', async () => {
        const preview = document.getElementById('markdown-preview')!;
        setTypstMathEngineLoaderForTesting(() => Promise.reject(new Error('network chunk failed')));
        errorFeedbackPost.mockClear();

        await window.renderMarkdown('```typst\na/b\n```', {
            context: 'quicklook',
            isFileBacked: true,
            documentId: 'r61-wf13',
            documentGeneration: 'g1',
        });
        const errEl = preview.querySelector('.typst-error.module-load-error');
        expect(errEl).not.toBeNull();
        await new Promise(r => setTimeout(r, 20));
        const recoverBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        expect(recoverBtn!.textContent).toMatch(/try again/i);
        recoverBtn!.click();
        const recoverCall = errorFeedbackPost.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'typst');
        expect(recoverCall?.[0]?.reason).toBe('moduleUnavailable');
        expect(recoverCall?.[0]?.recoveryAction).toBe('retry');

        // Second generation with loader restored renders cleanly.
        setTypstMathEngineLoaderForTesting(null);
        await window.renderMarkdown('```typst\na/b\n```', {
            context: 'quicklook',
            isFileBacked: true,
            documentId: 'r61-wf13',
            documentGeneration: 'g2',
        });
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelector('mjx-assistive-mml mfrac')).not.toBeNull();

        // Control: actual syntax error stays on source-edit path (`operationFailed` + `openDocument`).
        errorFeedbackPost.mockClear();
        await window.renderMarkdown('```typst\nx^\n```', {
            context: 'quicklook',
            isFileBacked: true,
            documentId: 'r61-wf13-syntax',
            documentGeneration: 'g3',
        });
        expect(preview.querySelector('.typst-error')).not.toBeNull();
        expect(preview.querySelector('.typst-error.module-load-error')).toBeNull();
        await new Promise(r => setTimeout(r, 20));
        preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.click();
        const syntaxCall = errorFeedbackPost.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'typst');
        expect(syntaxCall?.[0]?.reason).toBe('operationFailed');
        expect(syntaxCall?.[0]?.recoveryAction).toBe('openDocument');
    });

    // W-F14 (P2): Typst SVG mounting scans reserved document IDs once per pass (O(1) scans, not O(N))
    test('W-F14: Multiple Typst formulas perform bounded reserved-ID root scans and preserve unique SVG IDs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const buildDoc = (n: number) =>
            Array.from({ length: n }, (_, idx) => `# Section ${idx + 1}\n\n\`\`\`typst\na/b\n\`\`\``).join('\n\n');

        const measureReservedScans = async (n: number, gen: string): Promise<number> => {
            let reservedIdQueries = 0;
            const origQsa = preview.querySelectorAll.bind(preview);
            const spy = jest.spyOn(preview, 'querySelectorAll').mockImplementation(((selector: string) => {
                if (selector === '[id]' || selector === '[data-heading-slug]' || selector === '[data-heading-unicode-slug]') {
                    reservedIdQueries++;
                }
                return origQsa(selector);
            }) as typeof preview.querySelectorAll);
            try {
                await window.renderMarkdown(buildDoc(n), {
                    context: 'quicklook',
                    documentId: `r61-wf14-${n}`,
                    documentGeneration: gen,
                });
            } finally {
                spy.mockRestore();
            }
            return reservedIdQueries;
        };

        const scans8 = await measureReservedScans(8, 'g1');
        const scans24 = await measureReservedScans(24, 'g2');
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelectorAll('.typst-math-block svg')).toHaveLength(24);
        // Reserved-ID root scan count stays constant (3 selectors once per pass) instead of growing linearly with N.
        expect(scans8).toBeLessThanOrEqual(6);
        expect(scans24).toBe(scans8);

        // Verify all surviving SVG element IDs across the 24 formulas are globally unique and don't collide with headings.
        const allIds = Array.from(preview.querySelectorAll('[id]')).map(el => el.getAttribute('id')!);
        expect(new Set(allIds).size).toBe(allIds.length);
    });

    // W-F15 (P3): Reconstructed custom callout headings escape literal HTML tags and ampersands
    test('W-F15: Reconstructed GitHub alert custom titles escape <, >, and & so copy round-trips cleanly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = '> [!TIP] Custom &lt;client&gt; &amp; Co\n> See [docs][d]\n\n[d]: /docs';
        await window.renderMarkdown(md, { context: 'app', documentId: 'r61-wf15', documentGeneration: 'g1' });

        const alert = preview.querySelector('.markdown-alert-tip')!;
        expect(alert.querySelector('.markdown-alert-title')?.textContent?.trim()).toBe('Custom <client> & Co');

        const range = document.createRange();
        range.selectNodeContents(alert);
        const copied = selectedContent(preview, range, 'markdown')!;
        expect(copied).toBe('> [!TIP] Custom &lt;client&gt; &amp; Co\n> See [docs](/docs)');

        await window.renderMarkdown(copied, { context: 'app', documentId: 'r61-wf15-rerender', documentGeneration: 'g2' });
        const rerendered = preview.querySelector('.markdown-alert-tip')!;
        expect(rerendered.querySelector('.markdown-alert-title')?.textContent?.trim()).toBe('Custom <client> & Co');
        expect(rerendered.querySelector('a[href="/docs"]')?.textContent).toBe('docs');
    });

    // Q-F01 / H-F02 renderer half: render-driven viewport preservation emits ONLY automatic saves
    test('Q-F01 & H-F02: Settings refresh and Preview-to-Source render-driven restores never emit unmarked user saves', async () => {
        const md = '# Top\n\n' + Array.from({ length: 40 }, (_, i) => `Paragraph ${i + 1}`).join('\n\n');
        readingJourneyPost.mockClear();

        await window.renderMarkdown(md, {
            context: 'quicklook',
            documentId: 'r61-qf01',
            documentGeneration: 'g1',
            showLineNumbers: true,
        });
        // Re-render same document with changed settings (no user input).
        await window.renderMarkdown(md, {
            context: 'quicklook',
            documentId: 'r61-qf01',
            documentGeneration: 'g2',
            showLineNumbers: false,
        });
        // Switch Preview -> Source on the same document (no user input).
        await window.renderSource(md, 'github', undefined, {
            context: 'app',
            documentId: 'r61-qf01',
            documentGeneration: 'g3',
        });

        const saveMessages = readingJourneyPost.mock.calls
            .map(c => c[0])
            .filter(msg => msg?.action === 'save');
        expect(saveMessages.length).toBeGreaterThan(0);
        for (const msg of saveMessages) {
            expect(msg.automatic).toBe(true);
        }
    });
});
