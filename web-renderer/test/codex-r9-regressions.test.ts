jest.mock('mermaid', () => ({
    initialize: jest.fn(),
    render: jest.fn(async (_id: string, code: string) => ({
        svg: `<svg viewBox="0 0 120 60" width="120" height="60"><text>${code.slice(0, 20)}</text></svg>`,
    })),
}));

import { TextEncoder, TextDecoder } from 'util';
if (typeof globalThis.TextEncoder === 'undefined') {
    Object.assign(globalThis, { TextEncoder, TextDecoder });
}
import MarkdownIt from 'markdown-it';
import '../src/index';
import { installMathSyntax } from '../src/math-syntax';
import { blockPlainText } from '../src/block-copy';
import { copySelectionWithFormat, selectedContent } from '../src/selection-content';
import { diagramSVG, canExportDiagramHost } from '../src/diagram-actions';
import { installSVGZoom } from '../src/svg-zoom';
import { registerDiagramZoom } from '../src/diagram-zoom-controls';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { SearchEngine } from '../src/search';
import { captureReadingState, restoreReadingState, resyncScrollPosition } from '../src/reading-state';
import { cancelPendingReadingZoom, getCurrentReadingZoom, requestPinchZoom, applyPinchZoom, setReadingZoom } from '../src/reading-zoom';
import { detectRtlContent } from '../src/rtl';
import { parseTSV, renderTSVTable } from '../src/tsv';
import { DiffAnimator } from '../src/diff-animator';
import { computeLineDiff } from '../src/diff-engine';
import { setFeedbackGeneration } from '../src/error-feedback';
import { HelpOverlay } from '../src/help-overlay';

function setupShell(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar">
                <div id="reading-status"></div>
                <div id="toc-button-container"></div>
                <div id="collapse-btn-container"></div>
            </div>
        </div>
        <div id="reading-layout">
            <div id="toc-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
        </div>
        <div id="search-container"></div>
        <div id="zoom-feedback"></div>
    `;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            domCommitted: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
        },
    };
    window.__fluxLang = 'en';
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-code-theme');
    document.documentElement.removeAttribute('data-can-open-in-host-app');
    document.documentElement.removeAttribute('data-line-numbers-relative');
    return document.getElementById('markdown-preview')!;
}

function makeClipboardEvent(target: EventTarget): { event: ClipboardEvent; data: Map<string, string>; isPrevented: () => boolean } {
    const data = new Map<string, string>();
    let prevented = false;
    const event = {
        target,
        clipboardData: {
            setData: (type: string, value: string) => { data.set(type, value); },
            getData: (type: string) => data.get(type) ?? '',
        },
        preventDefault: () => { prevented = true; },
    } as unknown as ClipboardEvent;
    return { event, data, isPrevented: () => prevented };
}

describe('Round 9 Web Renderer Regressions (W9-01..W9-32, Q9-09, Q9-10)', () => {
    beforeEach(() => {
        jest.useRealTimers();
        setupShell();
        window.resetDocumentSurface();
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        cancelPendingReadingZoom();
        jest.useRealTimers();
    });

    test('W9-01: export readiness does not credit candidate B with candidate A decode (already-complete and load branches)', async () => {
        // Branch 1: already-complete zero-width image switches candidate mid-decode.
        await window.renderMarkdown('![x](a.png)', { baseUrl: '/docs' });
        const preview = document.getElementById('markdown-preview')!;
        const img = preview.querySelector('img')!;
        let candidate = 'local-md:///docs/a.png';
        let resolveFirstDecode!: () => void;
        let decodeCalls = 0;
        Object.defineProperty(img, 'complete', { get: () => true, configurable: true });
        Object.defineProperty(img, 'naturalWidth', { get: () => 0, configurable: true });
        Object.defineProperty(img, 'naturalHeight', { get: () => 0, configurable: true });
        Object.defineProperty(img, 'currentSrc', { get: () => candidate, configurable: true });
        img.decode = jest.fn(() => {
            decodeCalls++;
            if (decodeCalls === 1) {
                return new Promise<void>(resolve => { resolveFirstDecode = resolve; });
            }
            return Promise.reject(new Error('candidate B failed to decode'));
        });

        const prepPromise = window.prepareExport();
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(decodeCalls).toBe(1);
        // Switch candidate A -> B before A's decode continuation runs.
        candidate = 'local-md:///docs/b.png';
        resolveFirstDecode();

        const prepResult = await prepPromise;
        expect(decodeCalls).toBe(2);
        expect(prepResult).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: false });

        // Branch 2: pending load event switches candidate mid-decode.
        await window.renderMarkdown('![y](c.png)', { baseUrl: '/docs' });
        const img2 = preview.querySelector('img')!;
        let complete2 = false;
        let candidate2 = 'local-md:///docs/c.png';
        let resolveLoadDecode!: () => void;
        let decodeCalls2 = 0;
        Object.defineProperty(img2, 'complete', { get: () => complete2, configurable: true });
        Object.defineProperty(img2, 'naturalWidth', { get: () => 0, configurable: true });
        Object.defineProperty(img2, 'naturalHeight', { get: () => 0, configurable: true });
        Object.defineProperty(img2, 'currentSrc', { get: () => candidate2, configurable: true });
        img2.decode = jest.fn(() => {
            decodeCalls2++;
            if (decodeCalls2 === 1) {
                return new Promise<void>(resolve => { resolveLoadDecode = resolve; });
            }
            return Promise.reject(new Error('candidate D failed'));
        });

        const prepPromise2 = window.prepareExport();
        await new Promise(resolve => setTimeout(resolve, 0));
        complete2 = true;
        img2.dispatchEvent(new Event('load'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(decodeCalls2).toBe(1);
        candidate2 = 'local-md:///docs/d.png';
        resolveLoadDecode();

        const prepResult2 = await prepPromise2;
        expect(decodeCalls2).toBe(2);
        expect(prepResult2).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: false });
    });

    test('W9-02: Follow invalidates reuse when mixed imageAliases/imageAssets and fallback imageData bytes change', async () => {
        const pngData = 'data:image/png;base64,iVBORw0KGgo=';
        const gifData = 'data:image/gif;base64,R0lGODlhAQABAAAAACw=';
        const baseDoc = '![a](a.png)\n\nTail';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w9-02',
            imageAliases: { 'b.png': 'asset-b' },
            imageAssets: { 'asset-b': pngData },
            imageData: { 'a.png': pngData },
        };
        await window.renderMarkdown(baseDoc, baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, baseOpts);

        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('img')?.getAttribute('src')).toBe(pngData);

        const appendResult = await window.renderMarkdown('!', {
            ...baseOpts,
            followAppendBase: baseDoc.length,
            imageData: { 'a.png': gifData },
        });
        expect(appendResult).toEqual({ needsFullRender: true });

        await window.renderMarkdown(baseDoc + '!', {
            ...baseOpts,
            imageData: { 'a.png': gifData },
        });
        expect(preview.querySelector('img')?.getAttribute('src')).toBe(gifData);
    });

    test('W9-22: Follow compares renderVersion symmetrically (defined->absent and absent->defined)', async () => {
        const baseDoc = '![a](a.png)\n\nTail';
        const common = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w9-22',
            baseUrl: '/docs',
        };
        // Defined -> absent
        await window.renderMarkdown(baseDoc, { ...common, renderVersion: 12 });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, { ...common, renderVersion: 12 });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('img')?.getAttribute('src')).toBe('local-md:///docs/a.png?v=12');

        const cleared = await window.renderMarkdown('!', { ...common, followAppendBase: baseDoc.length });
        expect(cleared).toEqual({ needsFullRender: true });

        // Absent -> defined
        await window.renderMarkdown(baseDoc, common);
        expect(preview.querySelector('img')?.getAttribute('src')).toBe('local-md:///docs/a.png');

        const added = await window.renderMarkdown('!', { ...common, renderVersion: 13, followAppendBase: baseDoc.length });
        expect(added).toEqual({ needsFullRender: true });
    });

    test('W9-03: unclosed display math does not swallow intervening headings or a later independent equation, and same-line double equations do not merge', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('\\[unclosed\n\n# Heading\n\n\\[x\\]');
        expect(preview.querySelector('h1')?.textContent).toBe('Heading');
        expect(preview.querySelector('.math-error')).toBeNull();
        expect(preview.querySelectorAll('.flux-math').length).toBe(1);

        await window.renderMarkdown('$$unclosed\n\n# Heading Two\n\n$$x$$');
        expect(preview.querySelector('h1')?.textContent).toBe('Heading Two');
        expect(preview.querySelector('.math-error')).toBeNull();
        expect(preview.querySelectorAll('.flux-math').length).toBe(1);

        // Same-line multi-formula must not merge into one broken display payload `a$$ plus $$b`.
        const md = new MarkdownIt();
        const sources = installMathSyntax(md, 'w9-03');
        md.parse('$$a$$ plus $$b$$', {});
        expect(sources.some(s => s.payload.includes('plus'))).toBe(false);

        // Isolated `$$` terminator remains valid.
        const multiSources = installMathSyntax(new MarkdownIt(), 'w9-03-multi');
        const mdMulti = new MarkdownIt();
        const ms = installMathSyntax(mdMulti, 'w9-03-m');
        mdMulti.parse('$$\nx + 1\n$$', {});
        expect(ms).toHaveLength(1);
        expect(ms[0].payload.trim()).toBe('x + 1');
        expect(multiSources).toHaveLength(0);
    });

    test('W9-04: inline \\( inside link label respects label boundary and code spans while keeping bracketed TeX', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('[see \\(north](path.md) then \\(x\\)');
        const link = preview.querySelector<HTMLAnchorElement>('a[href="path.md"]');
        expect(link).not.toBeNull();
        expect(link?.textContent).toBe('see (north');
        expect(preview.querySelector('.math-error')).toBeNull();
        expect(preview.querySelectorAll('.flux-math')).toHaveLength(1);

        await window.renderMarkdown('[Section \\(A](path.md) and `\\)`');
        expect(preview.querySelector('a[href="path.md"]')).not.toBeNull();
        expect(preview.querySelector('code')?.textContent).toBe('\\)');
        expect(preview.querySelector('.math-error')).toBeNull();

        // Valid bracketed TeX inside a link label still renders as math.
        await window.renderMarkdown('[interval \\([a, b]\\)](path.md)');
        expect(preview.querySelector('a[href="path.md"] .flux-math')).not.toBeNull();
        expect(preview.querySelector('.math-error')).toBeNull();
    });

    test('W9-20: dense inline formulas track link depth incrementally in O(n) character reads', () => {
        const measureReads = (count: number): number => {
            const md = new MarkdownIt();
            installMathSyntax(md, 'w9-20');
            const raw = '$x$ '.repeat(count);
            let reads = 0;
            const trackedSrc = new Proxy(new String(raw), {
                get(target, prop, receiver) {
                    if (typeof prop === 'string' && /^\d+$/.test(prop)) {
                        reads++;
                        return raw[Number(prop)];
                    }
                    const val = Reflect.get(target, prop, receiver);
                    return typeof val === 'function' ? val.bind(raw) : val;
                },
            }) as unknown as string;

            const rule = (md.inline.ruler as unknown as { __rules__: Array<{ name: string; fn: (state: unknown, silent: boolean) => boolean }> })
                .__rules__.find(r => r.name === 'flux_math_inline')!.fn;
            const state = { src: trackedSrc, pos: 0, posMax: raw.length, tokens: [] as unknown[] };
            for (let i = 0; i < count; i++) {
                state.pos = i * 4;
                expect(rule(state, true)).toBe(true);
            }
            return reads;
        };

        const reads200 = measureReads(200);
        const reads400 = measureReads(400);
        // Linear scaling: doubling formulas should roughly double reads (well below 2.5x, not ~4x quadratic).
        expect(reads400 / reads200).toBeLessThan(2.5);
        expect(reads400).toBeLessThan(10_000);
    });

    test('W9-05: Markdown copy preserves reference link destinations inside named footnotes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('one[^n]\n\n[^n]: [docs][d]\n\n[d]: docs.md');
        const range = document.createRange();
        range.selectNodeContents(preview);
        const md = selectedContent(preview, range, 'markdown');
        expect(md).toContain('one[^n]');
        expect(md).toContain('[^n]: [docs](docs.md)');
    });

    test('W9-06: inline footnote conversion preserves raw TeX source when mixed with reference links', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Link [docs][d] and ^[test $x^2$].\n\n[d]: docs.md');
        const range = document.createRange();
        range.selectNodeContents(preview);
        const md = selectedContent(preview, range, 'markdown');
        expect(md).toContain('[docs](docs.md)');
        expect(md).toContain('^[test $x^2$]');
    });

    test('W9-07: copying nested Graphviz and Typst diagrams retains fenced language and source', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('> Before\n>\n> ~~~dot\n> digraph {A -> B}\n> ~~~\n>\n> After');
        const gv = preview.querySelector('.graphviz-diagram')!;
        expect(gv).not.toBeNull();
        const gvRange = document.createRange();
        gvRange.selectNode(gv);
        const gvMd = selectedContent(preview, gvRange, 'markdown');
        expect(gvMd).toContain('```dot');
        expect(gvMd).toContain('digraph {A -> B}');

        await window.renderMarkdown('> Before\n>\n> ~~~typst\n> x^2\n> ~~~\n>\n> After', { context: 'quicklook', enableTypst: true });
        const typstBlock = preview.querySelector('blockquote > div')!;
        expect(typstBlock).not.toBeNull();
        const typstRange = document.createRange();
        typstRange.selectNode(typstBlock);
        const typstMd = selectedContent(preview, typstRange, 'markdown');
        expect(typstMd).toContain('```typst');
        expect(typstMd).toContain('x^2');
    });

    test('W9-08: plain-text copy does not duplicate nested YAML front matter rows', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('---\nouter:\n  a: 1\n  b:\n    c: 2\n---\n\nbody');
        const range = document.createRange();
        range.selectNodeContents(preview);
        const selectedPlain = selectedContent(preview, range, 'plain')!;
        const blockPlain = blockPlainText(preview);

        expect(selectedPlain).toBe(blockPlain);
        expect(selectedPlain.match(/\ba\t1\b/g)).toHaveLength(1);
        expect(selectedPlain.match(/\bc\t2\b/g)).toHaveLength(1);
        expect(selectedPlain).toContain('body');
    });

    test('W9-09: copying mixed HTML <pre> preserves all text and inline <code> spans without truncating', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<pre>Run <code>hello</code> and <code>world</code>.</pre>', { showCopyButtons: true });
        const pre = preview.querySelector('pre')!;
        expect(blockPlainText(pre)).toBe('Run hello and world.');

        const range = document.createRange();
        range.selectNodeContents(pre);
        expect(selectedContent(preview, range, 'plain')).toBe('Run hello and world.');
    });

    test('W9-10: source selection containing only deleted diff text cancels native copy instead of falling through', () => {
        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('good\nfoo', 'default', 'goods\nfoo', { context: 'app' });
        const removed = preview.querySelector('.diff-char-removed')!;
        expect(removed).not.toBeNull();
        const range = document.createRange();
        range.selectNodeContents(removed);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const { event, data, isPrevented } = makeClipboardEvent(removed);
        expect(copySelectionWithFormat(event, preview, 'plain-text')).toBe(true);
        expect(isPrevented()).toBe(true);
        expect(data.has('text/plain')).toBe(false);
    });

    test('W9-11: normalized SVG export uses view fragment dimensions for both #<id> and #svgView(viewBox(...))', async () => {
        const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100" width="200" height="100"><view id="detail" viewBox="40 0 50 100"/><rect width="200" height="100"/></svg>';
        const dataUrl = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svgMarkup);

        for (const md of ['![alt](x.svg#detail)', '![alt](x.svg#svgView(viewBox(40,0,50,100)))']) {
            await window.renderMarkdown(md, { imageData: { 'x.svg': dataUrl } });
            const preview = document.getElementById('markdown-preview')!;
            const host = preview.querySelector('.svg-image-diagram')!;
            expect(host).not.toBeNull();
            expect(canExportDiagramHost(host)).toBe(true);
            const exported = diagramSVG(host);
            const parsed = new DOMParser().parseFromString(exported, 'image/svg+xml').documentElement;
            expect(parsed.getAttribute('viewBox')).toBe('40 0 50 100');
            expect(parsed.getAttribute('width')).toBe('50');
            expect(parsed.getAttribute('height')).toBe('100');
            expect(parsed.getAttribute('style')).toContain('width: 50px');
            expect(parsed.getAttribute('style')).toContain('height: 100px');
        }
    });

    test('W9-12: dark Vega-Lite treats equivalent CSS zero-alpha backgrounds as transparent', async () => {
        const vegaLiteMock = await import('vega-lite');
        const compileSpy = jest.spyOn(vegaLiteMock, 'compile');
        for (const bg of ['rgba(0,0,0,0%)', 'rgba(0, 0, 0, .0)', 'rgba(0 0 0 / 0%)', 'hsla(0, 0%, 0%, 0%)', '#00000000']) {
            compileSpy.mockClear();
            const spec = JSON.stringify({
                background: bg,
                data: { values: [{ label: 'Example' }] },
                mark: 'text',
                encoding: { text: { field: 'label' } },
            });
            await window.renderMarkdown('```vega-lite\n' + spec + '\n```', { theme: 'dark' });
            expect(compileSpy).toHaveBeenCalledTimes(1);
            const passedSpec = compileSpy.mock.calls[0][0] as { config?: { text?: { color?: string } } };
            expect(passedSpec.config?.text?.color).toBe('#e6edf3');
        }

        // Opaque background must NOT inject dark foreground text defaults.
        compileSpy.mockClear();
        const opaqueSpec = JSON.stringify({
            background: 'rgba(255,255,255,100%)',
            data: { values: [{ label: 'Example' }] },
            mark: 'text',
            encoding: { text: { field: 'label' } },
        });
        await window.renderMarkdown('```vega-lite\n' + opaqueSpec + '\n```', { theme: 'dark' });
        const passedOpaque = compileSpy.mock.calls[0][0] as { config?: { text?: { color?: string } } };
        expect(passedOpaque.config?.text?.color).toBeUndefined();
        compileSpy.mockRestore();
    });

    test('W9-13: footnote IDs avoid collisions with headings named Fn1 / Fnref1 in live DOM and HTML export', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Fn1\n\n# Fnref1\n\nBody[^x] and again[^x]\n\n[^x]: note');
        const headings = Array.from(preview.querySelectorAll('h1'));
        expect(headings.map(h => h.id)).toEqual(['fn1', 'fnref1']);

        const fnItem = preview.querySelector<HTMLElement>('section.footnotes li.footnote-item')!;
        expect(fnItem.id).not.toBe('fn1');
        const refLinks = Array.from(preview.querySelectorAll<HTMLAnchorElement>('sup.footnote-ref > a'));
        expect(refLinks).toHaveLength(2);
        expect(refLinks.every(a => a.getAttribute('href') === `#${fnItem.id}`)).toBe(true);
        expect(refLinks[0].id).not.toBe('fnref1');

        const backrefs = Array.from(preview.querySelectorAll<HTMLAnchorElement>('section.footnotes a.footnote-backref'));
        expect(backrefs[0].getAttribute('href')).toBe(`#${refLinks[0].id}`);

        // Exported HTML has zero duplicate IDs and matching targets.
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        const doc = new DOMParser().parseFromString(pkg.html, 'text/html');
        const ids = Array.from(doc.querySelectorAll('[id]')).map(el => el.id);
        expect(new Set(ids).size).toBe(ids.length);
        expect(doc.getElementById(fnItem.id)?.tagName).toBe('LI');
        expect(doc.getElementById('fn1')?.tagName).toBe('H1');
    });

    test('W9-14: active Find highlight does not corrupt paragraph fingerprint for reading restoration', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('alphabet\n\nNext', { documentId: 'doc-w9-14' });
        const cleanSnap = captureReadingState();

        const engine = new SearchEngine();
        expect(engine.search('pha', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);
        const highlightedSnap = captureReadingState();
        expect(highlightedSnap.hash).toBe(cleanSnap.hash);

        engine.clear();
        await window.renderMarkdown('Inserted\n\nalphabet\n\nNext', { documentId: 'doc-w9-14-v2' });
        const ps = Array.from(preview.querySelectorAll<HTMLElement>('p'));
        const tops = [100, 200, 300];
        ps.forEach((p, idx) => {
            p.getBoundingClientRect = () => ({ top: tops[idx], bottom: tops[idx] + 20, left: 0, right: 300, width: 300, height: 20, x: 0, y: tops[idx], toJSON: () => ({}) } as DOMRect);
            p.getClientRects = () => ([{ width: 300, height: 20 }] as unknown as DOMRectList);
        });
        const scrollBySpy = jest.spyOn(window, 'scrollBy').mockImplementation(() => {});
        restoreReadingState({ ...highlightedSnap, top: 0 });
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 200 }));
        scrollBySpy.mockRestore();
    });

    test('W9-15: TOC keeps overlay open and does not set aria-current when jumping to an author-hidden heading fails', async () => {
        Object.defineProperty(window, 'innerWidth', { value: 600, configurable: true });
        await window.renderMarkdown('# Visible\n\n<div hidden>\n\n## Secret\n\n</div>', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        preview.getBoundingClientRect = () => ({ top: 0, bottom: 500, left: 0, right: 500, width: 500, height: 500, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        const h1 = preview.querySelector<HTMLElement>('h1')!;
        const h2 = preview.querySelector<HTMLElement>('h2')!;
        h1.getClientRects = () => ([{ width: 200, height: 24 }] as unknown as DOMRectList);
        h2.getClientRects = () => ([] as unknown as DOMRectList);

        const toggleBtn = document.querySelector<HTMLButtonElement>('.toc-toggle')!;
        toggleBtn.click();
        expect(document.querySelector('.toc-nav')?.classList.contains('visible')).toBe(true);

        const secretLink = Array.from(document.querySelectorAll<HTMLAnchorElement>('.toc-link')).find(a => a.textContent === 'Secret')!;
        secretLink.click();
        expect(document.querySelector('.toc-nav')?.classList.contains('visible')).toBe(true);
        expect(secretLink.getAttribute('aria-current')).toBeNull();
    });

    test('W9-16: diagram pinch replacing a queued document zoom clears the cancelled body zoom level', () => {
        const preview = document.getElementById('markdown-preview')!;
        setReadingZoom(1);
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        viewport.appendChild(svg);
        host.appendChild(viewport);
        preview.appendChild(host);
        svg.getBoundingClientRect = () => ({ left: 0, top: 0, right: 200, bottom: 200, width: 200, height: 200, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        viewport.getBoundingClientRect = svg.getBoundingClientRect;
        let factor = 1;
        registerDiagramZoom(host, {
            get factor() { return factor; },
            setFactor: (next: number) => { factor = next; },
            setReady: () => {},
            setExportAvailable: () => {},
            registerExportButton: () => {},
            unregisterExportButton: () => {},
            dispose: () => {},
            element: document.createElement('div'),
        });

        const queuedFrames: FrameRequestCallback[] = [];
        const origRAF = window.requestAnimationFrame;
        const origElementFromPoint = document.elementFromPoint;
        document.elementFromPoint = () => svg;
        window.requestAnimationFrame = (cb: FrameRequestCallback) => { queuedFrames.push(cb); return queuedFrames.length; };
        try {
            window.requestZoomLevel(1.5);
            expect(getCurrentReadingZoom()).toBe(1.5);
            requestPinchZoom(1, 0.5, { x: 50, y: 50, gesture: 7, finished: true });
            expect(getCurrentReadingZoom()).toBe(1);
            queuedFrames.forEach(cb => cb(16));
            expect(factor).toBeCloseTo(1.5, 5);
            expect(getCurrentReadingZoom()).toBe(1);
            expect(window.stepReadingZoom(0.1)).toBeCloseTo(1.1, 5);

            // Immediate pinch also clears any pending queued body zoom level.
            window.requestZoomLevel(2.0);
            applyPinchZoom(1, 0.2, { x: 50, y: 50, gesture: 8, finished: true });
            expect(getCurrentReadingZoom()).toBe(1);
        } finally {
            window.requestAnimationFrame = origRAF;
            document.elementFromPoint = origElementFromPoint;
        }
    });

    test('W9-17: direct modal-to-modal handoffs do not wake waitForSearchAvailable early', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        viewport.appendChild(svg);
        host.appendChild(viewport);
        preview.appendChild(host);
        registerDiagramZoom(host, {
            factor: 1,
            setFactor: () => {},
            setReady: () => {},
            setExportAvailable: () => {},
            registerExportButton: () => {},
            unregisterExportButton: () => {},
            dispose: () => {},
            element: document.createElement('div'),
        });

        expect(openDiagramFocus(host)).toBe(true);
        let resolved: boolean | undefined;
        const waitPromise = window.waitForSearchAvailable(1000).then(v => { resolved = v; return v; });

        // Direct handoff: Diagram Focus -> Help.
        window.showHelp();
        await Promise.resolve();
        await Promise.resolve();
        expect(window.isSearchBlockedByOverlay()).toBe(true);
        expect(resolved).toBeUndefined();

        // Reverse handoff: Help -> Diagram Focus.
        expect(openDiagramFocus(host)).toBe(true);
        await Promise.resolve();
        await Promise.resolve();
        expect(isDiagramFocusOpen()).toBe(true);
        expect(resolved).toBeUndefined();

        // Finally close modal -> waiter wakes with true.
        closeDiagramFocus({ restoreState: false });
        expect(await waitPromise).toBe(true);
    });

    test('W9-18: unsupported MathML image resource displays localized explanation hint in all 6 languages', async () => {
        const cases: Array<[string, string]> = [
            ['en', 'image resource'],
            ['zh-Hans', '图片资源'],
            ['de', 'Bildressource'],
            ['fr', 'image non prise'],
            ['es', 'imagen que'],
            ['ar', 'صورة'],
        ];
        for (const [lang, expectedHint] of cases) {
            await window.renderMarkdown(
                '<math xmlns="http://www.w3.org/1998/Math/MathML"><mglyph src="glyph.png" alt="g"/></math>',
                { context: 'app', uiLanguage: lang, documentGeneration: `gen-${lang}` }
            );
            await new Promise(resolve => setTimeout(resolve, 0));
            const hint = document.querySelector('#markdown-preview .error-feedback-hint');
            expect(hint?.textContent).toContain(expectedHint);
            expect(hint?.getAttribute('role')).toBe('note');
        }
    });

    test('W9-19: two broken images inside one link stack distinct named control rows without overlapping', async () => {
        setFeedbackGeneration('gen-w9-19');
        await window.renderMarkdown('[![alpha](a.png) ![beta](b.png)](doc.md)', {
            context: 'app',
            canChooseImageFolder: true,
            documentGeneration: 'gen-w9-19',
        });
        const imgs = Array.from(document.querySelectorAll<HTMLImageElement>('#markdown-preview img'));
        expect(imgs).toHaveLength(2);
        imgs.forEach(img => img.dispatchEvent(new Event('error')));
        await new Promise(resolve => setTimeout(resolve, 0));

        const region = imgs[0].closest('.error-feedback-region')!;
        expect(region.classList.contains('error-feedback-region-multi')).toBe(true);
        const groups = Array.from(region.querySelectorAll<HTMLElement>(':scope > .error-feedback-controls'));
        expect(groups).toHaveLength(2);
        expect(groups.map(g => g.getAttribute('aria-label'))).toEqual(['alpha', 'beta']);
        expect(groups.every(g => g.getAttribute('role') === 'group')).toBe(true);

        // When first image recovers, region drops back to single-row mode cleanly.
        imgs[0].dispatchEvent(new Event('load'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(region.classList.contains('error-feedback-region-multi')).toBe(false);
        expect(region.querySelectorAll(':scope > .error-feedback-controls')).toHaveLength(1);
    });

    test('W9-21: Unicode regex zero-length search makes bounded forward progress across HTML, SVG, and math', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('😀 here\n\n<svg><text>😀 svg</text></svg>\n\n$x + \\text{😀}$');
        const engine = new SearchEngine();
        // Zero-length Unicode regex matches must terminate cleanly without hanging in V8/jsdom.
        expect(engine.search('^', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false })).toBe(0);
        expect(engine.search('$', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false })).toBe(0);
        expect(engine.search('😀', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false })).toBeGreaterThanOrEqual(2);
        engine.clear();
        expect(preview.querySelectorAll('.search-highlight')).toHaveLength(0);
    });

    test('W9-23: deletion immediately before a blank line attaches marker to next mapped block or trailing end', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('A\n\nC', { prevContent: 'A\nB\n\nC' });
        const markers = preview.querySelectorAll('.render-diff-deleted-marker');
        expect(markers).toHaveLength(1);
        expect(markers[0].nextElementSibling?.textContent).toBe('C');

        // Deletion followed only by trailing blank lines falls back to a trailing marker.
        const trailingContainer = document.createElement('div');
        trailingContainer.innerHTML = '<p data-source-line="1" data-source-line-end="1">A</p>';
        new DiffAnimator().annotateRenderDOM(trailingContainer, computeLineDiff('A\nB\n\n', 'A\n\n'));
        expect(trailingContainer.querySelectorAll('.render-diff-deleted-marker')).toHaveLength(1);
    });

    test('W9-24: heading named "HLJS override theme" does not hijack or lose code highlight stylesheet', async () => {
        await window.renderMarkdown('# HLJS override theme\n\n```js\nconst x = 1;\n```', { codeHighlightTheme: 'default' });
        const heading = document.querySelector('#markdown-preview h1')!;
        expect(heading.id).toBe('heading-hljs-override-theme');
        expect(heading.getAttribute('data-heading-slug')).toBe('hljs-override-theme');

        await window.renderMarkdown('# HLJS override theme\n\n```js\nconst x = 1;\n```', { codeHighlightTheme: 'monokai' });
        const styleEl = document.head.querySelector('style#hljs-override-theme');
        expect(styleEl).not.toBeNull();
        expect(styleEl?.textContent).toContain('monokai');
    });

    test('W9-25: compound equation references scroll the complete enclosing formula, not just inner SVG label', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('\\[x=1\\tag{A}\\label{x}\\]\n\n\\[y=2\\tag{B}\\label{y}\\]\n\n\\(\\eqref{x}+\\eqref{y}\\)');
        const compoundLinks = Array.from(preview.querySelectorAll<HTMLAnchorElement>('.math-reference-links a'));
        expect(compoundLinks).toHaveLength(2);

        const formulas = Array.from(preview.querySelectorAll<HTMLElement>('.flux-math-source'));
        const formula0Spy = jest.fn();
        formulas[0].scrollIntoView = formula0Spy;
        const targetId = decodeURIComponent((compoundLinks[0].getAttribute('href') || '').slice(1));
        const innerTarget = document.getElementById(targetId)!;
        expect(innerTarget).not.toBeNull();
        const innerSpy = jest.fn();
        (innerTarget as HTMLElement).scrollIntoView = innerSpy;

        compoundLinks[0].click();
        expect(formula0Spy).toHaveBeenCalledTimes(1);
        expect(innerSpy).not.toHaveBeenCalled();
    });

    test('W9-26: first-run help tip cancels pending mount when Help or Diagram Focus opens', () => {
        jest.useFakeTimers();
        localStorage.removeItem('fluxmd-help-shown-v1');
        const overlay = new HelpOverlay();
        overlay.show();
        jest.advanceTimersByTime(2000);
        expect(document.getElementById('help-toast')).toBeNull();
        overlay.dispose();

        // Also test when Diagram Focus is active when timer fires.
        localStorage.removeItem('fluxmd-help-shown-v1');
        const preview = document.getElementById('markdown-preview')!;
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        viewport.appendChild(document.createElementNS('http://www.w3.org/2000/svg', 'svg'));
        host.appendChild(viewport);
        preview.appendChild(host);
        registerDiagramZoom(host, {
            factor: 1,
            setFactor: () => {},
            setReady: () => {},
            setExportAvailable: () => {},
            registerExportButton: () => {},
            unregisterExportButton: () => {},
            dispose: () => {},
            element: document.createElement('div'),
        });
        const overlay2 = new HelpOverlay();
        expect(openDiagramFocus(host)).toBe(true);
        jest.advanceTimersByTime(2000);
        expect(document.getElementById('help-toast')).toBeNull();
        closeDiagramFocus({ restoreState: false });
        overlay2.dispose();
    });

    test('W9-27: asynchronous programmatic scroll event does not cancel resyncScrollPosition return frame', () => {
        let currentY = 200;
        let currentX = 0;
        Object.defineProperty(window, 'scrollY', { get: () => currentY, configurable: true });
        Object.defineProperty(window, 'scrollX', { get: () => currentX, configurable: true });
        const scrollToSpy = jest.spyOn(window, 'scrollTo').mockImplementation((opts?: ScrollToOptions | number, y?: number) => {
            if (typeof opts === 'object' && opts !== null) {
                if (typeof opts.top === 'number') currentY = opts.top;
                if (typeof opts.left === 'number') currentX = opts.left;
            } else if (typeof opts === 'number') {
                currentX = opts;
                if (typeof y === 'number') currentY = y;
            }
        });
        const frames = new Map<number, FrameRequestCallback>();
        let nextFrameId = 1;
        const origRAF = window.requestAnimationFrame;
        const origCAF = window.cancelAnimationFrame;
        window.requestAnimationFrame = (cb: FrameRequestCallback) => { const id = nextFrameId++; frames.set(id, cb); return id; };
        window.cancelAnimationFrame = (id: number) => { frames.delete(id); };
        const drainFrames = (ts: number) => {
            const batch = Array.from(frames.values());
            frames.clear();
            batch.forEach(cb => cb(ts));
        };
        try {
            resyncScrollPosition();
            expect(currentY).toBe(199);
            // Deliver the matching async scroll notification BEFORE the return frame fires.
            window.dispatchEvent(new Event('scroll'));
            drainFrames(16);
            expect(currentY).toBe(200);

            // Genuine user displacement before the return frame still cancels the return.
            resyncScrollPosition();
            expect(currentY).toBe(199);
            currentY = 450;
            window.dispatchEvent(new Event('scroll'));
            drainFrames(32);
            expect(currentY).toBe(450);
        } finally {
            window.requestAnimationFrame = origRAF;
            window.cancelAnimationFrame = origCAF;
            scrollToSpy.mockRestore();
        }
    });

    test('W9-28: idle and invalidated renderer reject prepareExport, while rendered blank document succeeds', async () => {
        // Freshly loaded idle renderer (generation 0, status 'idle').
        await jest.isolateModulesAsync(async () => {
            setupShell();
            await import('../src/index');
            expect(window.lastRenderStatus().status).toBe('idle');
            expect(window.lastRenderStatus().generation).toBe(0);
            await expect(window.prepareExport()).rejects.toThrow('did not complete');
            const pkgIdle = await window.exportHTMLPackage();
            expect(pkgIdle.status).toBe('failed');
            expect(pkgIdle.error).toBe('render-not-completed');
        });

        // Invalidated renderer also rejects prepareExport.
        setupShell();
        window.resetDocumentSurface();
        await expect(window.prepareExport()).rejects.toThrow();

        // Successfully rendered blank document passes BOTH prepareExport and exportHTMLPackage.
        await window.renderMarkdown('');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const pkgAfter = await window.exportHTMLPackage();
        expect(pkgAfter.status).toBe('ok');
    });

    test('W9-29: late SVG load preserves standalone intrinsic max-width cap across resize, zoom, and reset', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('![x](asset.svg)\n\nInline ![y](asset.svg)', { baseUrl: '/docs' });
        const imgs = Array.from(preview.querySelectorAll<HTMLImageElement>('img'));
        expect(imgs).toHaveLength(2);
        for (const img of imgs) {
            Object.defineProperty(img, 'naturalWidth', { value: 300, configurable: true });
            img.getBoundingClientRect = () => ({ width: 300, height: 150, top: 0, left: 0, right: 300, bottom: 150, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
            img.dispatchEvent(new Event('load'));
        }
        // Standalone SVG keeps intrinsic cap just like inline SVG.
        expect(imgs[0].style.maxWidth).toBe('min(100%, 300px)');
        expect(imgs[1].style.maxWidth).toBe('min(100%, 300px)');

        // Resize preserves cap at 100% zoom.
        window.dispatchEvent(new Event('resize'));
        expect(imgs[0].style.maxWidth).toBe('min(100%, 300px)');

        // Zoom in removes cap temporarily; reset restores intrinsic cap.
        const zoomIn = preview.querySelector<HTMLButtonElement>('.svg-image-tools [data-diagram-zoom="in"]')!;
        const reset = preview.querySelector<HTMLButtonElement>('.svg-image-tools [data-diagram-zoom="reset"]')!;
        zoomIn.click();
        expect(imgs[0].style.maxWidth).toBe('none');
        reset.click();
        expect(imgs[0].style.maxWidth).toBe('min(100%, 300px)');
    });

    test('W9-30: Arabic-Indic digits, marks, and punctuation alone do not reverse direction to RTL', async () => {
        expect(detectRtlContent('ID ١٢٣٤٥٦٧٨٩٠')).toBe(false);
        expect(detectRtlContent('١٢٣٤٥٦٧٨٩٠')).toBe(false);
        expect(detectRtlContent('،؛؟\u064E\u064F')).toBe(false);
        expect(detectRtlContent('مرحبا بالعالم')).toBe(true);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('ID ١٢٣٤٥٦٧٨٩٠');
        expect(preview.getAttribute('dir')).toBeNull();
    });

    test('W9-31: 500 KiB TSV preview limit enforces UTF-8 bytes for ASCII, CJK, and supplementary chars', () => {
        const cjkOver = 'x\n' + '表'.repeat(180000); // 540,002 UTF-8 bytes > 512,000
        const resOver = parseTSV(cjkOver);
        expect(resOver.truncated).toBe(true);
        expect(resOver.rows).toEqual([['x']]);
        const rendered = renderTSVTable(cjkOver);
        expect(rendered.element.querySelector('.tsv-truncated')).not.toBeNull();

        const cjkExact = 'x\n' + '表'.repeat(170666); // 2 + 511,998 = 512,000 UTF-8 bytes
        const resExact = parseTSV(cjkExact);
        expect(resExact.truncated).toBe(false);
        expect(resExact.rows).toHaveLength(2);

        const emojiOver = 'x\n' + '😀'.repeat(128000); // 2 + 512,000 = 512,002 UTF-8 bytes
        const resEmojiOver = parseTSV(emojiOver);
        expect(resEmojiOver.truncated).toBe(true);
        expect(resEmojiOver.rows).toEqual([['x']]);

        const emojiFit = 'x\n' + '😀'.repeat(127999); // 2 + 511,996 = 511,998 UTF-8 bytes
        const resEmojiFit = parseTSV(emojiFit);
        expect(resEmojiFit.truncated).toBe(false);
        expect(resEmojiFit.rows).toHaveLength(2);
    });

    test('Q9-09 & Q9-10 renderer hooks: relative line numbers for bounded Follow and Reveal in Finder for oversized Quick Look docs', async () => {
        await window.renderMarkdown('Paragraph\n\n![missing](missing.png)', {
            context: 'quicklook',
            showLineNumbers: true,
            sourceLineStart: 0,
            sourceLineStartUnknown: true,
            canOpenInHostApp: false,
            documentGeneration: 'gen-q9-hooks',
        });
        expect(document.documentElement.getAttribute('data-line-numbers-relative')).toBe('true');
        expect(document.documentElement.getAttribute('data-can-open-in-host-app')).toBe('false');

        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        img.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        const recoverBtn = document.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn?.textContent).toBe('Reveal in Finder');

        // Source view also labels window-relative lines with `+`.
        window.renderSource('lineA\nlineB', 'default', undefined, {
            context: 'quicklook',
            showLineNumbers: true,
            sourceLineStart: 0,
            sourceLineStartUnknown: true,
        });
        const lineNums = Array.from(document.querySelectorAll('.source-diff-line-num')).map(el => el.textContent);
        expect(lineNums).toEqual(['+1', '+2']);
    });
});
