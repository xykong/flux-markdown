/**
 * @jest-environment jsdom
 */
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { renderFrontMatterHtmlDetailed } from '../src/frontmatter';
import { renderTypstViaTranspilation } from '../src/typst-renderer';
import { copySelectionWithFormat } from '../src/selection-content';
import { extractCodeElementText } from '../src/diagram-engines';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';

const mermaidRenderMock = jest.fn();
const mermaidInitializeMock = jest.fn();
jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mermaidInitializeMock(...args),
        render: (...args: unknown[]) => mermaidRenderMock(...args),
    },
}));

const graphvizDotMock = jest.fn();
jest.mock('@hpcc-js/wasm-graphviz', () => ({
    __esModule: true,
    Graphviz: {
        load: async () => ({
            dot: (src: string) => graphvizDotMock(src),
        }),
    },
}));

const vegaParseMock = jest.fn((spec: unknown) => spec);
const vegaToSvgMock = jest.fn(async () => '<svg viewBox="0 0 80 40" width="80" height="40"><rect width="80" height="40"/></svg>');
jest.mock('vega', () => ({
    __esModule: true,
    parse: (spec: unknown) => vegaParseMock(spec),
    View: class MockVegaView {
        constructor(_runtime: unknown, _opts?: unknown) {}
        renderer() { return this; }
        toSVG() { return vegaToSvgMock(); }
        finalize() {}
    },
}));

function buildShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar"></div>
            <div id="reading-directory" hidden></div>
        </div>
        <div id="search-container" style="display:none"></div>
        <main id="markdown-preview"></main>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-view-mode');
    document.documentElement.removeAttribute('data-document-format');
    document.documentElement.style.cssText = '';
    Object.defineProperty(window, 'scrollY', { value: 0, writable: true, configurable: true });
    Object.defineProperty(window, 'scrollX', { value: 0, writable: true, configurable: true });
}

function restoreDescriptor(target: object, prop: PropertyKey, desc: PropertyDescriptor | undefined): void {
    if (desc) {
        Object.defineProperty(target, prop, desc);
    } else {
        delete (target as Record<PropertyKey, unknown>)[prop];
    }
}

describe('Web Renderer R42 regressions (F-01..F-14)', () => {
    let origScrollIntoViewDesc: PropertyDescriptor | undefined;
    let origScrollToDesc: PropertyDescriptor | undefined;
    let origWebkitDesc: PropertyDescriptor | undefined;

    beforeAll(async () => {
        if (typeof DOMRect === 'undefined') {
            (globalThis as unknown as { DOMRect: unknown }).DOMRect = class {
                x: number; y: number; width: number; height: number;
                top: number; left: number; right: number; bottom: number;
                constructor(x = 0, y = 0, width = 0, height = 0) {
                    this.x = x; this.y = y; this.width = width; this.height = height;
                    this.left = x; this.top = y; this.right = x + width; this.bottom = y + height;
                }
            };
        }
        buildShellDOM();
        await import('../src/index');
    });

    beforeEach(() => {
        // R43 F-20: Snapshot property descriptors before every case so manual assignments to
        // scrollIntoView, scrollTo, or webkit never leak across tests.
        origScrollIntoViewDesc = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollIntoView');
        origScrollToDesc = Object.getOwnPropertyDescriptor(window, 'scrollTo');
        origWebkitDesc = Object.getOwnPropertyDescriptor(window, 'webkit');
        mermaidRenderMock.mockReset();
        mermaidInitializeMock.mockReset();
        graphvizDotMock.mockReset();
        vegaParseMock.mockClear();
        vegaToSvgMock.mockClear();
        mermaidRenderMock.mockImplementation(async (id: string, code: string) => ({
            svg: `<svg id="${id}" data-code="${code.replace(/"/g, '&quot;')}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
        }));
        graphvizDotMock.mockImplementation((src: string) =>
            `<svg data-dot="${src.replace(/"/g, '&quot;')}" viewBox="0 0 100 50" width="100" height="50"><text>${src.replace(/</g, '&lt;')}</text></svg>`
        );
        resetReadingGeometryProbeForTesting();
        window.resetDocumentSurface?.();
        buildShellDOM();
    });

    afterEach(() => {
        window.resetDocumentSurface?.();
        jest.restoreAllMocks();
        restoreDescriptor(Element.prototype, 'scrollIntoView', origScrollIntoViewDesc);
        restoreDescriptor(window, 'scrollTo', origScrollToDesc);
        restoreDescriptor(window, 'webkit', origWebkitDesc);
    });

    test('F-01: <br> inside raw HTML diagram code preserves line breaks while keeping escaped &lt;br&gt; literal', async () => {
        const probe = document.createElement('code');
        probe.innerHTML = 'digraph A { a -> b<br>c -> d; label="&lt;br&gt;" }';
        expect(extractCodeElementText(probe)).toBe('digraph A { a -> b\nc -> d; label="<br>" }');

        const doc = '<pre class="hljs"><code class="language-dot">digraph A { a -&gt; b<br>c -&gt; d }</code></pre>\n\n'
            + '<pre><code class="language-mermaid">graph TD<br>A --&gt; B</code></pre>';
        await window.renderMarkdown(doc, { context: 'app', showLineNumbers: true });
        expect(graphvizDotMock).toHaveBeenCalledTimes(1);
        expect(graphvizDotMock.mock.calls[0][0]).toBe('digraph A { a -> b\nc -> d }');
        expect(mermaidRenderMock).toHaveBeenCalledTimes(1);
        expect(mermaidRenderMock.mock.calls[0][1]).toBe('graph TD\nA --> B');
    });

    test('F-02: diagram conversion preserves authored pre/code IDs and skips explicitly hidden source blocks', async () => {
        const doc = [
            '[diagram](#graph) [source](#code-anchor)',
            '',
            '<pre id="graph" dir="rtl" class="hljs"><code id="code-anchor" class="language-dot">digraph A { a -&gt; b }</code></pre>',
            '',
            '<pre id="hidden-gv" hidden aria-hidden="true" dir="rtl" class="hljs"><code class="language-dot">digraph H { x -&gt; y }</code></pre>',
            '',
            '<pre id="m-anchor"><code id="m-code" class="language-mermaid">graph TD\nA --&gt; B</code></pre>',
            '',
            '<pre id="hidden-mm" hidden aria-hidden="true"><code class="language-mermaid">graph TD\nH --&gt; I</code></pre>',
            '',
            '<pre id="v-anchor" class="hljs"><code id="v-code" class="language-vega">{"width":50}</code></pre>',
            '',
            '<pre id="hidden-vg" hidden aria-hidden="true" class="hljs"><code class="language-vega">{"width":50}</code></pre>',
        ].join('\n');

        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;

        // Visible Graphviz, Mermaid, and Vega converted with BOTH authored IDs preserved and unique
        expect(preview.querySelectorAll('#graph')).toHaveLength(1);
        expect(preview.querySelector('#graph')?.classList.contains('graphviz-diagram')).toBe(true);
        expect(preview.querySelector('#graph')?.getAttribute('dir')).toBe('rtl');
        expect(preview.querySelectorAll('#code-anchor')).toHaveLength(1);

        expect(preview.querySelectorAll('#m-anchor')).toHaveLength(1);
        expect(preview.querySelector('#m-anchor')?.classList.contains('mermaid')).toBe(true);
        expect(preview.querySelectorAll('#m-code')).toHaveLength(1);

        expect(preview.querySelectorAll('#v-anchor')).toHaveLength(1);
        expect(preview.querySelector('#v-anchor')?.classList.contains('vega-diagram')).toBe(true);
        expect(preview.querySelectorAll('#v-code')).toHaveLength(1);

        // Explicitly hidden source blocks stay unrendered and hidden!
        for (const hid of ['hidden-gv', 'hidden-mm', 'hidden-vg']) {
            const el = preview.querySelector(`#${hid}`);
            expect(el?.tagName).toBe('PRE');
            expect(el?.hasAttribute('hidden')).toBe(true);
            expect(el?.getAttribute('aria-hidden')).toBe('true');
        }
        expect(graphvizDotMock).toHaveBeenCalledTimes(1);
        expect(mermaidRenderMock).toHaveBeenCalledTimes(1);
        expect(vegaToSvgMock).toHaveBeenCalledTimes(1);

        // Navigation succeeds to both pre and code IDs
        const scrollSpy = jest.fn();
        Element.prototype.scrollIntoView = scrollSpy;
        expect(window.navigateDocumentPosition({ anchor: 'graph' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'code-anchor' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'm-code' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'v-code' })).toBe(true);

        // Exported HTML retains authored IDs and keeps hidden source blocks hidden
        const exported = window.exportHTML();
        expect(exported).toContain('id="graph"');
        expect(exported).toContain('id="code-anchor"');
        expect(exported).toContain('id="hidden-gv"');
    });

    test('F-03: TSV Preview line jump requires exact mounted row and returns false for omitted rows', async () => {
        const rows = Array.from({ length: 1002 }, (_, i) => `r${i + 1}\tx`).join('\n');
        await window.renderMarkdown(rows, { context: 'app', format: 'tsv' });
        const scrollSpy = jest.fn();
        Element.prototype.scrollIntoView = scrollSpy;

        expect(window.navigateDocumentPosition({ line: 1000 })).toBe(true);
        expect(scrollSpy).toHaveBeenCalledTimes(1);

        scrollSpy.mockClear();
        expect(window.navigateDocumentPosition({ line: 1002 })).toBe(false);
        expect(scrollSpy).not.toHaveBeenCalled();

        // In Source view, row 1002 IS present and jumps accurately
        const winScroll = jest.fn();
        window.scrollTo = winScroll as unknown as typeof window.scrollTo;
        await window.renderSource(rows, 'light', undefined, { context: 'app', format: 'tsv' });
        expect(window.navigateDocumentPosition({ line: 1002 })).toBe(true);
    });

    test('F-04: TSV Source jumps apply readingRect under legacy CSS zoom and subtract --reading-scroll-top inset', async () => {
        const rows = Array.from({ length: 40 }, (_, i) => `row${i + 1}\tval${i + 1}`).join('\n');
        await window.renderSource(rows, 'light', undefined, { context: 'app', format: 'tsv' });

        const preview = document.getElementById('markdown-preview')!;
        const pre = preview.querySelector<HTMLPreElement>('pre[data-tsv-source="true"]')!;
        preview.style.setProperty('zoom', '2');
        document.documentElement.style.setProperty('--zoom-scale', '2');
        document.documentElement.style.setProperty('--reading-scroll-top', '80px');

        // Simulate legacy WebKit where client rects ignore zoom=2 (unscaled width/top)
        const origCreateRange = document.createRange.bind(document);
        jest.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockImplementation(function (this: HTMLElement) {
            if (this === preview) return new DOMRect(0, 0, 600, 1200);
            if (this === pre) return new DOMRect(0, 0, 600, 1000);
            // Probe span width stays 40 even at zoom=2 -> legacy mode detected
            return new DOMRect(0, 0, 40, 16);
        });
        jest.spyOn(document, 'createRange').mockImplementation(() => {
            const r = origCreateRange();
            r.getBoundingClientRect = () => {
                if (r.commonAncestorContainer === preview || pre.contains(r.commonAncestorContainer)) {
                    return new DOMRect(0, 400, 200, 16);
                }
                return new DOMRect(0, 0, 40, 16);
            };
            return r;
        });

        const scrollCalls: Array<{ top: number; left: number }> = [];
        window.scrollTo = ((arg1: unknown, arg2?: unknown) => {
            if (typeof arg1 === 'object' && arg1 !== null) {
                const o = arg1 as { top?: number; left?: number };
                scrollCalls.push({ top: o.top ?? 0, left: o.left ?? 0 });
            } else {
                scrollCalls.push({ left: Number(arg1), top: Number(arg2) });
            }
        }) as unknown as typeof window.scrollTo;

        resetReadingGeometryProbeForTesting();
        expect(window.navigateDocumentPosition({ line: 10 })).toBe(true);
        // Raw top 400 * zoom 2 = 800, minus 80px reading-scroll-top inset = 720
        expect(scrollCalls[scrollCalls.length - 1]?.top).toBe(720);
    });

    test('F-05: provably inactive <picture><source media="not all"> does not suppress local or remote recovery', async () => {
        // Local fallback + inactive remote source -> Choose Image Folder… / local
        const localDoc = '<picture><source media="not all" srcset="https://example.org/never.png"><img alt="Cover" src="cover.png"></picture>';
        await window.renderMarkdown(localDoc, {
            context: 'app',
            isFileBacked: true,
            canChooseImageFolder: true,
            documentGeneration: 'r42-f05-local',
        });
        const preview = document.getElementById('markdown-preview')!;
        const img1 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img1, 'currentSrc', { value: '', configurable: true });
        img1.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(img1.dataset.imageProvenance).toBe('local');
        expect(img1.dataset.chooseImageFolder).toBe('true');
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Choose Image Folder…');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'local',
            canChooseImageFolder: true,
        });

        // Reversed: remote fallback + inactive local source -> Try Again / remote
        const remoteDoc = '<picture><source media="not all" srcset="never.png"><img alt="Cover" src="https://example.org/cover.png"></picture>';
        await window.renderMarkdown(remoteDoc, {
            context: 'app',
            isFileBacked: true,
            canChooseImageFolder: true,
            documentGeneration: 'r42-f05-remote',
        });
        const img2 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img2, 'currentSrc', { value: '', configurable: true });
        img2.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(img2.dataset.imageProvenance).toBe('remote');
        expect(img2.dataset.chooseImageFolder).toBeUndefined();
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Try Again');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'remote',
            canChooseImageFolder: false,
        });
    });

    test('F-06: Typst transpiler maps all four squiggly arrows and bare ~ to verified MathJax glyphs without errors', async () => {
        const cases: Array<[string, string]> = [
            ['x ~~> y', '⟿'],
            ['x <~~ y', '⬳'],
            ['x <~ y', '⇜'],
            ['x ~> y', '⇝'],
            ['x ~ y', '∼'],
        ];
        for (const [src, glyph] of cases) {
            const html = await renderTypstViaTranspilation(src);
            expect(html).not.toContain('merror');
            const tpl = document.createElement('template');
            tpl.innerHTML = html;
            const assistive = tpl.content.querySelector('mjx-assistive-mml')?.textContent ?? '';
            expect(assistive).toContain(glyph);
        }
    });

    test('F-07: parenthesized prices ($5) do not steal the following inline formula while ($5+x$) stays math', () => {
        const check = (input: string) => {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'r42-f07');
            md.render(input);
            return sources.map(s => s.raw);
        };
        expect(check('Regular ($5), total=$x$.')).toEqual(['$x$']);
        expect(check('单价($5)，体积为$x$。')).toEqual(['$x$']);
        expect(check('单价（$5），体积为$x$。')).toEqual(['$x$']);
        expect(check('Parenthesized equation ($5+x$) stays math.')).toEqual(['$5+x$']);
        expect(check('Adjacent $a$ and $b$.')).toEqual(['$a$', '$b$']);
    });

    test('F-08: stray display $$ opener stops before blank-separated indented code and HTML blocks', () => {
        const parse = (src: string) => {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'r42-f08');
            const html = md.render(src);
            return { html, raws: sources.map(s => s.raw) };
        };

        const indentedCode = parse('$$\n\n    console.log(42)\n\n$$\nx\n$$');
        expect(indentedCode.html).toContain('<pre><code>console.log(42)');
        expect(indentedCode.raws).toEqual(['$$\nx\n$$']);

        const htmlBlock = parse('$$\n\n<div>Notes</div>\n\n$$\nx\n$$');
        expect(htmlBlock.html).toContain('<div>Notes</div>');
        expect(htmlBlock.raws).toEqual(['$$\nx\n$$']);

        // Valid single indented equation & balanced adjacent equations stay math!
        const singleIndented = parse('$$\n\n    x + y\n\n$$');
        expect(singleIndented.raws).toEqual(['$$\n\n    x + y\n\n$$']);
        const adjacent = parse('$$\na\n$$\n\n$$\nb\n$$');
        expect(adjacent.raws).toEqual(['$$\na\n$$', '$$\nb\n$$']);
    });

    test('F-09: inline MathML explicit IDs reserve heading anchor namespace across root and nested elements', async () => {
        const doc = [
            '# eq',
            '',
            '[see](#eq)',
            '',
            'Here is <math id="eq"><mi>x</mi></math> and <math><mrow id="inner-eq"><mi>y</mi></mrow></math>.',
            '',
            '# inner-eq',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const headings = Array.from(preview.querySelectorAll('h1'));
        expect(headings[0].id).toBe('eq-2');
        expect(headings[1].id).toBe('inner-eq-2');
        expect(preview.querySelectorAll('[id="eq"]')).toHaveLength(1);
        expect(preview.querySelectorAll('[id="inner-eq"]')).toHaveLength(1);

        const exported = window.exportHTML();
        const docParsed = new DOMParser().parseFromString(exported, 'text/html');
        expect(docParsed.querySelectorAll('[id="eq"]')).toHaveLength(1);
        expect(docParsed.querySelectorAll('[id="inner-eq"]')).toHaveLength(1);
    });

    test('F-10 & F-11: partial Copy as Markdown preserves literal block-boundary text and adjacent emphasis runs cleanly', async () => {
        const copyMarkdownFromSelection = (root: HTMLElement): string => {
            const store = new Map<string, string>();
            const ev = {
                clipboardData: {
                    setData: (type: string, val: string) => { store.set(type, val); },
                    getData: (type: string) => store.get(type) ?? '',
                },
                preventDefault: jest.fn(),
            } as unknown as ClipboardEvent;
            expect(copySelectionWithFormat(ev, root, 'markdown')).toBe(true);
            return store.get('text/plain') ?? '';
        };
        const selectTextSubstring = (el: HTMLElement, sub: string) => {
            const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
            let node: Text | null;
            while ((node = walker.nextNode() as Text | null)) {
                const idx = (node.nodeValue || '').indexOf(sub);
                if (idx >= 0) {
                    const range = document.createRange();
                    range.setStart(node, idx);
                    range.setEnd(node, idx + sub.length);
                    const sel = window.getSelection()!;
                    sel.removeAllRanges();
                    sel.addRange(range);
                    return sel;
                }
            }
            throw new Error(`Substring not found: ${sub}`);
        };

        const preview = document.getElementById('markdown-preview')!;
        for (const [doc, target] of [
            ['start [check item] end', '[check item]'],
            ['start 7) Follow up end', '7) Follow up'],
            ['start ## end', '##'],
        ] as const) {
            await window.renderMarkdown(doc, { context: 'app' });
            const p = preview.querySelector('p')!;
            selectTextSubstring(p, target);
            const copied = copyMarkdownFromSelection(preview);
            // Round-trip through full renderer!
            await window.renderMarkdown(copied, { context: 'app' });
            expect(preview.querySelector('.flux-math')).toBeNull();
            expect(preview.querySelector('ol')).toBeNull();
            expect(preview.querySelector('h2')).toBeNull();
            expect(preview.querySelector('p')?.textContent).toBe(target);
        }

        // F-11: Adjacent equivalent emphasis runs (**foo**__bar__ and *one*_two_)
        await window.renderMarkdown('start **foo**__bar__ end', { context: 'app' });
        const pStrong = preview.querySelector('p')!;
        const strongs = pStrong.querySelectorAll('strong');
        const rangeStrong = document.createRange();
        rangeStrong.setStartBefore(strongs[0]);
        rangeStrong.setEndAfter(strongs[1]);
        const selStrong = window.getSelection()!;
        selStrong.removeAllRanges();
        selStrong.addRange(rangeStrong);
        const copiedStrong = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copiedStrong, { context: 'app' });
        expect(preview.querySelector('strong')?.textContent).toBe('foobar');
        expect(preview.textContent).not.toContain('*');

        await window.renderMarkdown('start *one*_two_ end', { context: 'app' });
        const pEm = preview.querySelector('p')!;
        const ems = pEm.querySelectorAll('em');
        const rangeEm = document.createRange();
        rangeEm.setStartBefore(ems[0]);
        rangeEm.setEndAfter(ems[1]);
        const selEm = window.getSelection()!;
        selEm.removeAllRanges();
        selEm.addRange(rangeEm);
        const copiedEm = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copiedEm, { context: 'app' });
        expect(preview.querySelector('em')?.textContent).toBe('onetwo');
        expect(preview.textContent).not.toContain('*');
    });

    test('F-12: HTML export ignores trailing <source> after <img> inside <picture>', async () => {
        const doc = '<picture><img alt="Cover" src="cover.png"><source srcset="cover.png 1x, https://example.org/unreachable.png 2x"></picture>';
        await window.renderMarkdown(doc, { context: 'app', baseUrl: '/tmp/docs' });
        const preview = document.getElementById('markdown-preview')!;
        const img = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img, 'complete', { value: true, configurable: true });
        Object.defineProperty(img, 'naturalWidth', { value: 100, configurable: true });
        Object.defineProperty(img, 'currentSrc', { value: img.src, configurable: true });

        // Synchronous exportHTML must reject (trailing <source> cannot supply a remote fallback!)
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        // exportHTMLPackage must require the local img slot in its responsive group!
        const pkg = await window.exportHTMLPackage();
        const imgSlot = pkg.slots.find(s => s.attribute === 'src');
        expect(imgSlot?.groupId).toBe('pic-0');
    });

    test('F-13: truncated non-object YAML front matter never ends with a lone high surrogate', () => {
        const scalar = 'a'.repeat(65535) + '😀';
        const res = renderFrontMatterHtmlDetailed(scalar);
        expect(res.truncated).toBe(true);
        const tpl = document.createElement('template');
        tpl.innerHTML = res.html;
        const text = tpl.content.querySelector('code')?.textContent ?? '';
        for (let i = 0; i < text.length; i++) {
            const cu = text.charCodeAt(i);
            if (cu >= 0xd800 && cu <= 0xdbff) {
                const next = i + 1 < text.length ? text.charCodeAt(i + 1) : 0;
                expect(next >= 0xdc00 && next <= 0xdfff).toBe(true);
            }
        }
    });

    test('F-14: re-importing reading-state on the same document disposes prior listeners and prevents duplicate bridge posts', async () => {
        const posted: Array<Record<string, unknown>> = [];
        window.webkit = {
            messageHandlers: {
                readingJourney: { postMessage: (msg: unknown) => posted.push(msg as Record<string, unknown>) },
            },
        };
        document.documentElement.dataset.context = 'app';
        await window.renderMarkdown('# One\n\nBody', {
            context: 'app',
            documentId: 'doc-f14-old',
            documentGeneration: 'gen-f14-old',
        });

        // R43 F-19: Use distinct replacement document/generation identities and commit its
        // error-feedback generation so replacement listeners MUST fire exactly once (never 0).
        await jest.isolateModulesAsync(async () => {
            const ef2 = await import('../src/error-feedback');
            const rs2 = await import('../src/reading-state');
            ef2.beginPendingFeedbackGeneration('gen-f14-new');
            ef2.commitFeedbackGeneration('gen-f14-new');
            rs2.beginReadingRender('doc-f14-new');
            rs2.commitReadingSurface();
            rs2.finishReadingRender(undefined);
        });

        posted.length = 0;
        window.dispatchEvent(new Event('pagehide'));
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '[', metaKey: true, cancelable: true }));
        const saves = posted.filter(m => m.action === 'save');
        const navs = posted.filter(m => m.action === 'navigate');
        expect(saves).toHaveLength(1);
        expect(saves[0].documentId).toBe('doc-f14-new');
        expect(saves[0].generation).toBe('gen-f14-new');
        expect(navs).toHaveLength(1);
        expect(navs[0].documentId).toBe('doc-f14-new');
        expect(navs[0].generation).toBe('gen-f14-new');
        expect(navs[0].direction).toBe(-1);
    });
});
