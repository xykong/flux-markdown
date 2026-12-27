const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
}));

let mathRenderOverride: ((sources: ReadonlyArray<{ id: string; payload: string }>) => Promise<{ items: Array<{ id: string; html: string }>; errors: never[]; css: string }>) | null = null;

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

jest.mock('../src/math-engine', () => {
    const actual = jest.requireActual('../src/math-engine');
    return {
        ...actual,
        renderMathSources: jest.fn((...args: Parameters<typeof actual.renderMathSources>) => {
            if (mathRenderOverride) return mathRenderOverride(args[0] as ReadonlyArray<{ id: string; payload: string }>);
            return actual.renderMathSources(...args);
        }),
    };
});

import '../src/index';
import { exportDocumentHTMLPackage, exportDocumentHTML } from '../src/html-export';
import { setReadingZoom } from '../src/reading-zoom';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { selectedContent } from '../src/selection-content';
import { findElementByAnchor } from '../src/anchor-navigation';

describe('Round 20 Codex audit regressions (W20-01..W20-18)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        mathRenderOverride = null;
        resetReadingGeometryProbeForTesting();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
        }));
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        document.body.innerHTML =
            '<div id="markdown-preview"></div>' +
            '<div id="toc-container"></div>' +
            '<div id="search-container"></div>' +
            '<div id="reading-controls"></div>' +
            '<div id="reading-status"></div>' +
            '<div id="collapse-btn-container"></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        delete (window as { webkit?: unknown }).webkit;
        document.documentElement.dataset.uiLanguage = 'en';
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        mathRenderOverride = null;
        resetReadingGeometryProbeForTesting();
    });

    test('W20-01: Closing Diagram Focus (and prepareExport closing Focus) retains Mermaid chart and export blocker after theme refresh wraps it in feedback region', async () => {
        const katexErrorSvg = (id: string) =>
            `<svg id="${id}" viewBox="0 0 160 80" width="160" height="80"><foreignObject width="160" height="80"><span class="katex-error">bad formula</span></foreignObject></svg>`;
        mermaidRenderMock.mockImplementation(async (id: string) => ({ svg: katexErrorSvg(id) }));

        await window.renderMarkdown('Before\n\n```mermaid\ngraph LR\nA-->B\n```\n\nAfter\n', {
            context: 'app',
            documentGeneration: 'gen-w20-01',
            showLineNumbers: false,
        });
        // Wait for MutationObserver to attach initial feedback region.
        await new Promise(r => setTimeout(r, 20));
        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.mermaid')!;
        expect(host).toBeTruthy();

        expect(openDiagramFocus(host)).toBe(true);
        expect(isDiagramFocusOpen()).toBe(true);

        // Switch theme while focused so replacement SVG triggers observer feedback wrapping inside stage.
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 30));

        // 1) Explicit close must return chart + owned feedback region to preview and keep blocker.
        expect(closeDiagramFocus()).toBe(true);
        expect(root.querySelectorAll('.mermaid')).toHaveLength(1);
        expect(root.contains(host)).toBe(true);
        const controlsOutsideSvg = root.querySelector('.error-feedback-controls');
        expect(controlsOutsideSvg).toBeTruthy();
        expect(host.querySelector('svg')?.contains(controlsOutsideSvg!)).toBe(false);
        const prep1 = await window.prepareExport();
        expect(prep1.status).toBe('mathematics');

        // 2) Opening Focus again and letting prepareExport() close Focus must also keep chart & blocker.
        expect(openDiagramFocus(host)).toBe(true);
        window.updateTheme('light');
        await new Promise(r => setTimeout(r, 30));
        const prep2 = await window.prepareExport();
        expect(isDiagramFocusOpen()).toBe(false);
        expect(root.querySelectorAll('.mermaid')).toHaveLength(1);
        expect(prep2.status).toBe('mathematics');
    });

    test('W20-02: waitForRenderComplete rejects promptly when invalidated even while obsolete math engine stays pending', async () => {
        let releaseEngine!: () => void;
        mathRenderOverride = async (sources) => new Promise(resolve => {
            releaseEngine = () => resolve({
                items: sources.map(s => ({ id: s.id, html: '<svg width="10" height="10"></svg>' })),
                errors: [],
                css: '',
            });
        });

        window.setFeedbackGeneration('gen-w20-02-a', { sameDocument: false });
        const renderPromise = window.renderMarkdown('Inline $x+1$.', {
            context: 'app',
            documentGeneration: 'gen-w20-02-a',
            showLineNumbers: false,
        });
        const waiter = window.waitForRenderComplete();

        // Invalidate with a new document without settling the hung engine.
        window.setFeedbackGeneration('gen-w20-02-b', { sameDocument: false });
        await expect(waiter).rejects.toThrow('Document changed during export');

        // A waiter started right after invalidation also rejects immediately.
        await expect(window.waitForRenderComplete()).rejects.toThrow('Document changed during export');

        // A fresh document with a healthy engine completes cleanly while stale engine is still pending.
        mathRenderOverride = async (sources) => ({
            items: sources.map(s => ({ id: s.id, html: '<svg width="10" height="10"></svg>' })),
            errors: [],
            css: '',
        });
        await window.renderMarkdown('Fresh $y+2$.', {
            context: 'app',
            documentGeneration: 'gen-w20-02-b',
            showLineNumbers: false,
        });
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();

        releaseEngine?.();
        await renderPromise;
    });

    test('W20-03: Overlapping same-document refresh preserves Find match index (3/3) while a newer query still resets', async () => {
        const opts = { context: 'app' as const, documentId: 'w20-03-doc', showLineNumbers: false };
        await window.renderMarkdown('hit hit hit', opts);

        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container .search-input')!;
        input.value = 'hit';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container .search-next-btn, #search-container button[data-action="next"], #search-container .search-nav-btn:nth-of-type(2)')
            ?? Array.from(document.querySelectorAll<HTMLButtonElement>('#search-container button')).find(b => /next/i.test(b.getAttribute('aria-label') || b.title || ''));
        expect(nextBtn).toBeTruthy();
        nextBtn!.click();
        nextBtn!.click();
        const counter = document.querySelector<HTMLElement>('#search-match-counter')!;
        expect(counter.textContent).toContain('3/3');

        // Overlap two same-document renders without awaiting the first.
        const p1 = window.renderMarkdown('hit hit hit', opts);
        const p2 = window.renderMarkdown('hit hit hit', opts);
        await Promise.all([p1, p2]);

        expect(counter.textContent).toContain('3/3');
        const spans = Array.from(document.querySelectorAll('#markdown-preview .search-highlight'));
        expect(spans).toHaveLength(3);
        expect(spans[2].classList.contains('search-highlight-active')).toBe(true);

        // User changing the query during an overlapping refresh wins over the prior index.
        const p3 = window.renderMarkdown('hit hit hit other', opts);
        input.value = 'other';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await p3;
        expect(counter.textContent).toContain('1/1');
    });

    test('W20-04: Deliberate scrolling during a held paused Follow commit is not undone on commit completion', async () => {
        let releaseMermaid!: () => void;
        mermaidRenderMock.mockImplementationOnce(async (id: string) => new Promise(resolve => {
            releaseMermaid = () => resolve({
                svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
            });
        }));

        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            documentId: 'w20-04-doc',
            documentGeneration: 'gen-w20-04',
        };
        await window.renderMarkdown('Warmup', opts);
        window.setQuickLookFollow(true);
        const base = 'Alpha paragraph\n\nBeta paragraph\n';
        await window.renderMarkdown(base, opts);

        const root = document.getElementById('markdown-preview')!;
        const p1 = root.querySelector('p')!;
        let simulatedScrollY = 400;
        Object.defineProperty(window, 'scrollY', { configurable: true, get: () => simulatedScrollY });
        window.scrollTo = jest.fn((xOrOpts: unknown, y?: number) => {
            if (typeof y === 'number') simulatedScrollY = y;
            else if (xOrOpts && typeof xOrOpts === 'object' && 'top' in xOrOpts) {
                simulatedScrollY = Number((xOrOpts as { top?: number }).top ?? simulatedScrollY);
            }
        }) as unknown as typeof window.scrollTo;
        window.scrollBy = jest.fn((xOrOpts: unknown, y?: number) => {
            if (typeof y === 'number') simulatedScrollY += y;
            else if (xOrOpts && typeof xOrOpts === 'object' && 'top' in xOrOpts) {
                simulatedScrollY += Number((xOrOpts as { top?: number }).top ?? 0);
            }
        }) as unknown as typeof window.scrollBy;

        p1.getBoundingClientRect = () => ({
            top: 450 - simulatedScrollY,
            bottom: 470 - simulatedScrollY,
            left: 0, right: 200, width: 200, height: 20, x: 0, y: 450 - simulatedScrollY,
            toJSON: () => ({}),
        } as DOMRect);

        // Pause Follow at scrollY = 400 (p1 top = 50).
        window.dispatchEvent(new Event('wheel'));

        // Append delayed diagram below retained prefix.
        const append = '\n```mermaid\ngraph LR\nA-->B\n```\n';
        const appendPromise = window.renderMarkdown(append, { ...opts, followAppendBase: base.length });
        await new Promise(r => setTimeout(r, 20));

        // Reader explicitly scrolls down by 120 during the held async diagram render.
        window.scrollReadingSurface(0, 120);
        window.dispatchEvent(new Event('scroll'));
        expect(simulatedScrollY).toBe(520);

        releaseMermaid();
        await appendPromise;

        // Scroll must stay at 520, not snap back to 400.
        expect(simulatedScrollY).toBe(520);
    });

    test('W20-05: Plain Follow append preserves zoom factor and viewport scroll on surviving Mermaid and SVG diagrams', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            documentId: 'w20-05-doc',
            documentGeneration: 'gen-w20-05',
            imageAssets: { svg1: 'data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSIyMDAiIGhlaWdodD0iMTAwIj48L3N2Zz4=' },
            imageAliases: { 'diagram.svg': 'svg1' },
        };
        await window.renderMarkdown('Warmup', opts);
        window.setQuickLookFollow(true);

        const base = '```mermaid\ngraph LR\nA-->B\n```\n\n![svg](diagram.svg)\n\nTail start.\n';
        await window.renderMarkdown(base, opts);

        const root = document.getElementById('markdown-preview')!;
        const mermaidHost = root.querySelector<HTMLElement>('.mermaid')!;
        const mermaidViewport = mermaidHost.querySelector<HTMLElement>('.mermaid-viewport')!;
        const zoomInMermaid = mermaidHost.querySelector<HTMLButtonElement>('.mermaid-tools button[data-diagram-zoom="in"], .mermaid-tools button:nth-of-type(3)')!;
        expect(zoomInMermaid).toBeTruthy();
        zoomInMermaid.click();
        mermaidViewport.scrollLeft = 42;
        const mermaidLabelBefore = mermaidHost.querySelector('.mermaid-tools .diagram-zoom-reset, .mermaid-tools button:nth-of-type(2)')?.textContent;
        expect(mermaidLabelBefore).toBe('125%');

        // Prepare standalone SVG image geometry so SVG zoom controls are ready.
        const svgHost = root.querySelector<HTMLElement>('.svg-image-diagram')!;
        const svgImg = svgHost.querySelector<HTMLImageElement>('img.svg-image')!;
        const svgViewport = svgHost.querySelector<HTMLElement>('.svg-image-viewport')!;
        Object.defineProperty(svgImg, 'naturalWidth', { configurable: true, get: () => 200 });
        Object.defineProperty(svgImg, 'naturalHeight', { configurable: true, get: () => 100 });
        svgImg.getBoundingClientRect = () => ({ width: 200, height: 100, top: 0, left: 0, right: 200, bottom: 100, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        svgImg.dispatchEvent(new Event('load'));
        const zoomInSvg = svgHost.querySelector<HTMLButtonElement>('.svg-image-tools button:nth-of-type(3)')!;
        zoomInSvg.click();
        svgViewport.scrollLeft = 33;
        expect(svgHost.querySelector('.svg-image-tools button:nth-of-type(2)')?.textContent).toBe('125%');

        // Append two plain paragraphs to the tail.
        const step1 = '\nAppended paragraph 1.\n';
        await window.renderMarkdown(step1, { ...opts, followAppendBase: base.length });
        const step2 = '\nAppended paragraph 2.\n';
        await window.renderMarkdown(step2, { ...opts, followAppendBase: base.length + step1.length });

        // Same diagram hosts survived with 125%, preserved scrollLeft, and single control bars.
        expect(root.querySelector('.mermaid')).toBe(mermaidHost);
        expect(mermaidHost.querySelectorAll('.mermaid-tools')).toHaveLength(1);
        expect(mermaidHost.querySelector('.mermaid-tools button:nth-of-type(2)')?.textContent).toBe('125%');
        expect(mermaidViewport.scrollLeft).toBe(42);

        expect(root.querySelector('.svg-image-diagram')).toBe(svgHost);
        expect(svgHost.querySelectorAll('.svg-image-tools')).toHaveLength(1);
        expect(svgHost.querySelector('.svg-image-tools button:nth-of-type(2)')?.textContent).toBe('125%');
        expect(svgViewport.scrollLeft).toBe(33);
    });

    test('W20-06: Retained Follow image error listener does not retain or re-read RenderOptions', async () => {
        let capabilityReads = 0;
        const baseOpts: Record<string, unknown> = {
            context: 'quicklook',
            followFile: true,
            showLineNumbers: false,
            documentId: 'w20-06-doc',
            documentGeneration: 'gen-w20-06',
            baseUrl: '/docs',
        };
        Object.defineProperty(baseOpts, 'canChooseImageFolder', {
            enumerable: true,
            get: () => {
                capabilityReads += 1;
                return true;
            },
        });

        await window.renderMarkdown('Warmup', baseOpts);
        window.setQuickLookFollow(true);
        const base = '![A](a.png)\n\nTail.\n';
        await window.renderMarkdown(base, baseOpts);

        const root = document.getElementById('markdown-preview')!;
        const img = root.querySelector<HTMLImageElement>('img')!;
        await window.renderMarkdown('\nMore tail.\n', {
            context: 'quicklook',
            followFile: true,
            showLineNumbers: false,
            documentId: 'w20-06-doc',
            documentGeneration: 'gen-w20-06',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            followAppendBase: base.length,
        });

        // Retained img error listener must NOT read options.canChooseImageFolder again, yet still mark folder recovery.
        capabilityReads = 0;
        img.dispatchEvent(new Event('error'));
        expect(capabilityReads).toBe(0);
        expect(img.dataset.chooseImageFolder).toBe('true');
        expect(img.classList.contains('image-load-failed')).toBe(true);
    });

    test('W20-07: Rejected decode for an obsolete image candidate does not block export of its loaded replacement', async () => {
        await window.renderMarkdown('![Resp](a.png)', {
            context: 'app',
            documentGeneration: 'gen-w20-07',
            showLineNumbers: false,
        });
        const root = document.getElementById('markdown-preview')!;
        const img = root.querySelector<HTMLImageElement>('img')!;

        // Simulate responsive image currently on zero-width candidate A with in-flight decode().
        let rejectDecodeA!: (err: Error) => void;
        let currentSrcVal = 'https://example.com/a.png';
        let naturalWidthVal = 0;
        let completeVal = true;
        Object.defineProperty(img, 'currentSrc', { configurable: true, get: () => currentSrcVal });
        Object.defineProperty(img, 'naturalWidth', { configurable: true, get: () => naturalWidthVal });
        Object.defineProperty(img, 'naturalHeight', { configurable: true, get: () => naturalWidthVal });
        Object.defineProperty(img, 'complete', { configurable: true, get: () => completeVal });
        img.decode = jest.fn(() => new Promise<void>((_, reject) => { rejectDecodeA = reject; }));

        const prepPromise = window.prepareExport();
        await new Promise(r => setTimeout(r, 10));

        // Switch candidate to loaded replacement B BEFORE A's decode rejects!
        currentSrcVal = 'https://example.com/b.png';
        naturalWidthVal = 64;
        completeVal = true;
        rejectDecodeA(new Error('stale decode failure for candidate A'));

        const res = await prepPromise;
        expect(res.status).toBe('ready');

        // Negative control: a broken replacement B that stays on B and rejects decode MUST fail.
        currentSrcVal = 'https://example.com/broken.png';
        naturalWidthVal = 0;
        completeVal = true;
        img.decode = jest.fn(() => Promise.reject(new Error('broken B')));
        const brokenRes = await window.prepareExport();
        expect(brokenRes.status).toBe('image');
    });

    test('W20-08: Printing preserves preview selection ending after an image in both forward and backward directions', async () => {
        await window.renderMarkdown('intro ![Chart](chart.png)', {
            context: 'app',
            showLineNumbers: false,
        });
        const root = document.getElementById('markdown-preview')!;
        const p = root.querySelector('p')!;
        const img = p.querySelector('img')!;
        expect(img).toBeTruthy();

        // Forward selection covering whole paragraph (text + trailing image).
        const fwd = document.createRange();
        fwd.selectNodeContents(p);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(fwd);
        expect(sel.getRangeAt(0).intersectsNode(img)).toBe(true);
        const mdBefore = selectedContent(root, sel.getRangeAt(0), 'markdown');
        const plainBefore = selectedContent(root, sel.getRangeAt(0), 'plain');

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));

        const afterFwd = sel.getRangeAt(0);
        expect(afterFwd.intersectsNode(img)).toBe(true);
        expect(selectedContent(root, afterFwd, 'markdown')).toBe(mdBefore);
        expect(selectedContent(root, afterFwd, 'plain')).toBe(plainBefore);
        expect(mdBefore).toContain('![Chart](chart.png)');
        expect(plainBefore).toContain('Chart');

        // Backward selection from end of paragraph (after image) back to start of text.
        if (typeof sel.setBaseAndExtent === 'function') {
            sel.setBaseAndExtent(p, p.childNodes.length, p, 0);
            window.dispatchEvent(new Event('beforeprint'));
            window.dispatchEvent(new Event('afterprint'));
            const afterBwd = sel.getRangeAt(0);
            expect(afterBwd.intersectsNode(img)).toBe(true);
            expect(selectedContent(root, afterBwd, 'markdown')).toBe(mdBefore);
        }
    });

    test('W20-09: Unmatched display $$ opener stops before blank-separated Setext headings (= and -) and preserves subsequent equation', async () => {
        for (const [underline, tag] of [['=======', 'h1'], ['-------', 'h2']] as const) {
            const md = `$$unclosed\n\nChapter\n${underline}\n\n$$\nx+1\n$$\n`;
            await window.renderMarkdown(md, { context: 'app', showLineNumbers: false });
            const root = document.getElementById('markdown-preview')!;
            const headings = Array.from(root.querySelectorAll(tag));
            expect(headings).toHaveLength(1);
            expect(headings[0].textContent?.trim()).toBe('Chapter');
            const mathBlocks = Array.from(root.querySelectorAll('.flux-math-source, .flux-math'));
            expect(mathBlocks).toHaveLength(1);
            expect(mathBlocks[0].textContent).toContain('x+1');
            expect(root.querySelector('p')?.textContent).toContain('$$unclosed');
        }
    });

    test('W20-10: Currency amount does not steal inline math inside ==mark== or ++ins++ while keeping $5 + x$ valid', async () => {
        mathRenderOverride = async (sources) => ({
            items: sources.map(s => ({ id: s.id, html: `<svg data-tex="${s.payload}" width="10" height="10"></svg>` })),
            errors: [],
            css: '',
        });

        await window.renderMarkdown('Only $5 for ==$x$==.', { context: 'app', showLineNumbers: false });
        let root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('mark')).toBeTruthy();
        expect(root.querySelector('p')?.textContent).toContain('Only $5 for ');
        expect(root.querySelectorAll('mark svg[data-tex="x"]')).toHaveLength(1);

        await window.renderMarkdown('Only $5 for ++$x$++.', { context: 'app', showLineNumbers: false });
        root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('ins')).toBeTruthy();
        expect(root.querySelector('p')?.textContent).toContain('Only $5 for ');
        expect(root.querySelectorAll('ins svg[data-tex="x"]')).toHaveLength(1);

        // Positive control: single `+` and `=` operators inside math remain intact.
        await window.renderMarkdown('Equation $5 + x$ and $5 = y$.', { context: 'app', showLineNumbers: false });
        root = document.getElementById('markdown-preview')!;
        const payloads = Array.from(root.querySelectorAll('svg')).map(el => el.getAttribute('data-tex'));
        expect(payloads).toEqual(['5 + x', '5 = y']);
    });

    test('W20-11: Follow incremental update keeps writing direction consistent after retained image load failure', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            uiLanguage: 'ar',
            baseUrl: '/docs',
            renderVersion: 1,
            documentId: 'w20-11-doc',
            documentGeneration: 'gen-w20-11',
            showLineNumbers: false,
        };
        await window.renderMarkdown('Warmup', opts);
        window.setQuickLookFollow(true);

        const base = 'مرحبا\n\n![abcdefghijklmnopqrst](missing.png)\n\n123\n';
        await window.renderMarkdown(base, opts);
        const root = document.getElementById('markdown-preview')!;
        expect(root.getAttribute('dir')).toBe('ltr');

        const img = root.querySelector<HTMLImageElement>('img')!;
        img.dispatchEvent(new Event('error'));
        expect(img.classList.contains('image-load-failed')).toBe(true);

        const append = '\n456\n';
        await window.renderMarkdown(append, { ...opts, followAppendBase: base.length });
        // Retained img node stayed mounted and dir stayed ltr (matching fresh full render).
        expect(root.querySelector('img')).toBe(img);
        expect(root.getAttribute('dir')).toBe('ltr');
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('dir="ltr"');
    });

    test('W20-12: Queued pinch frame in Diagram Focus is cancelled by resetZoomAt(point) before animation frame runs', async () => {
        await window.renderMarkdown('```mermaid\ngraph LR\nA-->B\n```', {
            context: 'app',
            showLineNumbers: false,
        });
        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);

        const dialog = document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]')!;
        const svg = host.querySelector<SVGSVGElement>('svg')!;
        const viewport = host.querySelector<HTMLElement>('.mermaid-viewport')!;
        svg.getBoundingClientRect = () => ({ left: 10, top: 10, right: 210, bottom: 110, width: 200, height: 100, x: 10, y: 10, toJSON: () => ({}) } as DOMRect);
        viewport.getBoundingClientRect = () => ({ left: 0, top: 0, right: 400, bottom: 300, width: 400, height: 300, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        Object.defineProperty(viewport, 'offsetWidth', { configurable: true, get: () => 400 });
        document.elementFromPoint = jest.fn(() => svg);

        const rafQueue: FrameRequestCallback[] = [];
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            rafQueue.push(cb);
            return rafQueue.length;
        });

        const point = { x: 50, y: 50, gesture: 77 };
        window.requestPinchZoom(1, 0.5, point);
        window.resetZoomAt(point);
        // Drain held animation frames — the superseded 150% pinch must NOT apply!
        while (rafQueue.length) {
            rafQueue.shift()!(performance.now());
        }

        const resetBtn = dialog.querySelector<HTMLButtonElement>('.mermaid-tools button:nth-of-type(2)');
        expect(resetBtn?.textContent).toBe('100%');
    });

    test('W20-13: Mermaid host does not occupy public fragment IDs and never steals #mermaid-1-0 from heading', async () => {
        const nextGen = window.lastRenderStatus().generation + 1;
        const headingTitle = `Mermaid ${nextGen}.0`;
        const expectedSlug = `mermaid-${nextGen}-0`;
        const md = `\`\`\`mermaid\ngraph LR\nA-->B\n\`\`\`\n\n# ${headingTitle}\n\n[Jump](#${expectedSlug})\n`;
        await window.renderMarkdown(md, { context: 'app', showLineNumbers: false });

        const root = document.getElementById('markdown-preview')!;
        const mermaidHost = root.querySelector<HTMLElement>('.mermaid')!;
        const heading = root.querySelector<HTMLElement>('h1')!;
        expect(mermaidHost.id).toBe('');
        expect(heading.id).toBe(expectedSlug);
        expect(findElementByAnchor(expectedSlug)).toBe(heading);

        const exported = exportDocumentHTML();
        const doc = new DOMParser().parseFromString(exported, 'text/html');
        const matches = Array.from(doc.querySelectorAll(`[id="${expectedSlug}"]`));
        expect(matches).toHaveLength(1);
        expect(matches[0].tagName).toBe('H1');
    });

    test('W20-14: HTML export strips diff styling from top-level inline <svg> while preserving author paint and live diff class', async () => {
        const prev = '<svg viewBox="0 0 20 20" style="fill: blue;">\n<rect width="10" height="10"/>\n</svg>\n';
        const next = '<svg viewBox="0 0 20 20" style="fill: blue;">\n<rect width="15" height="10"/>\n</svg>\n';
        await window.renderMarkdown(next, { context: 'app', prevContent: prev, showLineNumbers: false });

        const root = document.getElementById('markdown-preview')!;
        const liveSvg = root.querySelector('svg')!;
        expect(liveSvg.classList.contains('render-diff-block-modified')).toBe(true);

        const html = exportDocumentHTML();
        const pkg = await exportDocumentHTMLPackage();
        for (const payload of [html, pkg.html]) {
            const doc = new DOMParser().parseFromString(payload, 'text/html');
            const exportedSvg = doc.querySelector('#markdown-preview svg')!;
            expect(exportedSvg.classList.contains('render-diff-block-modified')).toBe(false);
            expect(exportedSvg.getAttribute('style') || '').toContain('blue');
        }
        // Live view stays annotated.
        expect(liveSvg.classList.contains('render-diff-block-modified')).toBe(true);
    });

    test('W20-15: Copy as Markdown does not widen partial indented code selection inside numbered code block', async () => {
        await window.renderMarkdown('```text\n\n    x\n```\n', {
            context: 'app',
            showLineNumbers: true,
        });
        const root = document.getElementById('markdown-preview')!;
        const lines = Array.from(root.querySelectorAll('.code-line'));
        const xLine = lines[lines.length - 1];
        const textNode = xLine.firstChild as Text;
        expect(textNode.data).toBe('    x');

        // Select ONLY "x" (offsets 4..5) -> neither plain nor Markdown should restore leading spaces or blank line!
        const partial = document.createRange();
        partial.setStart(textNode, 4);
        partial.setEnd(textNode, 5);
        expect(selectedContent(root, partial, 'plain')).toBe('x');
        const partialMd = selectedContent(root, partial, 'markdown');
        expect(partialMd).not.toContain('    x');
        expect(partialMd).toContain('x');

        // Positive control: selecting entire code block keeps exact indentation & blank line in Markdown.
        const pre = root.querySelector('pre')!;
        const whole = document.createRange();
        whole.selectNodeContents(pre);
        expect(selectedContent(root, whole, 'markdown')).toContain('    x');
    });

    test('W20-16: Legacy WebKit readingRect does not apply #markdown-preview CSS zoom inside Diagram Focus', async () => {
        await window.renderMarkdown('![svg](diagram.svg)', {
            context: 'app',
            showLineNumbers: false,
            imageAssets: { svg1: 'data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHdpZHRoPSI4MDAiIGhlaWdodD0iMjAwIj48L3N2Zz4=' },
            imageAliases: { 'diagram.svg': 'svg1' },
        });
        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.svg-image-diagram')!;
        const img = host.querySelector<HTMLImageElement>('img.svg-image')!;
        Object.defineProperty(img, 'naturalWidth', { configurable: true, get: () => 800 });
        Object.defineProperty(img, 'naturalHeight', { configurable: true, get: () => 200 });

        // Stub legacy WebKit zoom-divided client rects for the geometry probe.
        const origGetBCR = Element.prototype.getBoundingClientRect;
        jest.spyOn(Element.prototype, 'getBoundingClientRect').mockImplementation(function (this: Element) {
            if (this instanceof HTMLElement && this.textContent === 'MMMM') {
                const z = parseFloat(this.style.getPropertyValue('zoom') || '1') || 1;
                return { width: 40 / z, height: 16 / z, top: 0, left: 0, right: 40 / z, bottom: 16 / z, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
            }
            if (this === img) {
                const w = parseFloat(img.style.width || '') || 800;
                return { width: w, height: 200, top: 0, left: 0, right: w, bottom: 200, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
            }
            return origGetBCR.call(this);
        });
        img.dispatchEvent(new Event('load'));

        setReadingZoom(2, undefined, { silent: true, skipScrollAnchor: true });
        expect(openDiagramFocus(host)).toBe(true);
        const stage = document.querySelector<HTMLElement>('#diagram-focus .focus-stage')!;
        Object.defineProperty(stage, 'clientWidth', { configurable: true, get: () => 432 });
        Object.defineProperty(stage, 'clientHeight', { configurable: true, get: () => 600 });

        const fitBtn = document.querySelector<HTMLButtonElement>('#diagram-focus .focus-toolbar button')!;
        fitBtn.click();

        // At 50% of 800px inside a 432px stage (432-32 = 400px), focused img width MUST be 400px, NOT 800px!
        expect(img.style.width).toBe('400px');
        closeDiagramFocus();
        expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('2');
    });

    test('W20-17: Empty headings receive localized, numbered accessible names in Contents across all 6 languages', async () => {
        const expectedPrefixes: Record<string, string> = {
            en: 'Untitled section',
            zh: '无标题章节',
            de: 'Unbenannter Abschnitt',
            fr: 'Section sans titre',
            es: 'Sección sin título',
            ar: 'قسم بلا عنوان',
        };
        for (const [lang, prefix] of Object.entries(expectedPrefixes)) {
            await window.renderMarkdown('#\n\n## Child\n\n#\n', {
                context: 'app',
                uiLanguage: lang,
                showLineNumbers: false,
            });
            const links = Array.from(document.querySelectorAll<HTMLAnchorElement>('#toc-container .toc-link'));
            expect(links).toHaveLength(3);
            expect(links[0].textContent).toBe(`${prefix} 1`);
            expect(links[0].getAttribute('aria-label')).toBe(`${prefix} 1`);
            expect(links[1].textContent).toBe('Child');
            expect(links[2].textContent).toBe(`${prefix} 2`);
            expect(links[2].getAttribute('aria-label')).toBe(`${prefix} 2`);
        }
    });

    test('W20-18: Help shortcut guide labels Cmd+F as opening search (not toggling) in all 6 languages', async () => {
        const expectedFirstLabel: Record<string, string> = {
            zh: '打开搜索',
            en: 'Open search',
            de: 'Suche öffnen',
            fr: 'Ouvrir la recherche',
            es: 'Abrir búsqueda',
            ar: 'فتح البحث',
        };
        for (const [lang, expected] of Object.entries(expectedFirstLabel)) {
            await window.renderMarkdown('Hello', { context: 'app', uiLanguage: lang, showLineNumbers: false });
            window.showHelp();
            const firstItem = document.querySelector('#help-overlay .shortcut-desc, #help-overlay .help-item-desc, #help-overlay .help-shortcut-label');
            const overlayText = document.querySelector('#help-overlay')?.textContent || '';
            expect(overlayText).toContain(expected);
            expect(overlayText).not.toMatch(/Open \/ close search|打开 \/ 关闭搜索|Suche öffnen \/ schließen|Ouvrir \/ fermer la recherche|Abrir \/ cerrar búsqueda|فتح \/ إغلاق البحث/);
            if (firstItem) expect(firstItem.textContent).toContain(expected);
            window.hideHelp();
        }
    });
});
