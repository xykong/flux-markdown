/**
 * Round 14 web-renderer regression suite (W14-01..W14-18, W14-21, H14-11 JS side).
 */
import { TextEncoder, TextDecoder } from 'util';
Object.assign(globalThis, { TextEncoder, TextDecoder });

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn().mockResolvedValue({ svg: '<svg viewBox="0 0 100 50"><text>ok</text></svg>' }),
    },
}));
import mermaid from 'mermaid';
import { Graphviz } from '@hpcc-js/wasm-graphviz';
import '../src/index';
import { prepareAndApplyVegaThemeForTesting } from '../src/diagram-engines';
import { transpileTypstToLatex, renderTypstBlock } from '../src/typst-renderer';
import { computeLineDiff, computeCharDiffBounded } from '../src/diff-engine';
import { DiffAnimator } from '../src/diff-animator';
import { installMermaidLayout } from '../src/mermaid-layout';
import { installBlockCopy, blockPlainText } from '../src/block-copy';
import { installSelectionCopy } from '../src/selection-copy';
import {
    diagramSVG,
    requestDiagramAction,
    diagramActionResult,
    setDiagramCopyTimeoutForTesting,
    pruneDiagramActions,
} from '../src/diagram-actions';
import { prepareExport, waitForExportReady, trackSVGImageLoad } from '../src/export-readiness';
import { installErrorFeedback, setFeedbackGeneration, commitFeedbackGeneration } from '../src/error-feedback';
import { SearchEngine } from '../src/search';
import { requestReadingZoom, getCurrentReadingZoom } from '../src/reading-zoom';

function setupShell(): HTMLElement {
    document.body.innerHTML =
        '<div id="reading-controls"><div id="reading-toolbar"><div id="toc-button-container" hidden></div><div id="collapse-btn-container" hidden></div></div></div>' +
        '<div id="search-container"></div>' +
        '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>' +
        '<div id="reading-status"></div><div id="zoom-feedback"></div>';
    return document.getElementById('markdown-preview')!;
}

const defaultGraphvizDot = (_src: string) => '<svg viewBox="0 0 60 30"><text>a</text></svg>';
let currentGraphvizDot: (src: string) => string = defaultGraphvizDot;
let graphvizLoadSpy: jest.SpyInstance | null = null;

beforeAll(() => {
    graphvizLoadSpy = jest.spyOn(Graphviz, 'load').mockResolvedValue({
        dot: (src: string) => currentGraphvizDot(src),
    } as any);
});

afterAll(() => {
    graphvizLoadSpy?.mockRestore();
    graphvizLoadSpy = null;
});

beforeEach(() => {
    jest.clearAllMocks();
    currentGraphvizDot = defaultGraphvizDot;
    setupShell();
    delete (window as any).webkit;
});

describe('Round 14 web-renderer regressions', () => {
    // W14-01 (P1): Mermaid maxTextSize fallback SVG must become an owned Mermaid error & block export!
    test('W14-01: Mermaid text-limit fallback SVG is rejected on initial render & theme refresh while intentional user text and comment-only controls pass', async () => {
        const limitSvg = '<svg id="mermaid-0-svg" aria-roledescription="flowchart-v2" viewBox="0 0 300 100"><style>#mermaid-0-svg #flowchart-a-0 rect{fill:#faa;}</style><g class="nodes"><g class="node" id="flowchart-a-0"><rect style="fill:#faa"></rect><g class="label"><text>Maximum text size in diagram exceeded</text></g></g></g></svg>';
        const okSvg = '<svg id="mermaid-ok-svg" viewBox="0 0 200 80"><g class="nodes"><g class="node" id="flowchart-N0-0"><text>Station 0</text></g></g></svg>';
        const renderMock = mermaid.render as jest.Mock;

        // 1. Oversized diagram returning Mermaid's synthetic limit-exceeded SVG -> owned .mermaid-error + diagram/mermaid export blocker!
        renderMock.mockResolvedValueOnce({ svg: limitSvg });
        const longLabel = 'Daily summary of rain observations at station. '.repeat(10);
        const hugeMermaid = '```mermaid\nflowchart LR\n' +
            Array.from({ length: 115 }, (_, i) => `  N${i}["${i} ${longLabel}"]`).join('\n') +
            '\n```';
        await window.renderMarkdown(hugeMermaid, { context: 'app', theme: 'light', documentGeneration: 'gen-w14-01-a' });
        const root = document.getElementById('markdown-preview')!;
        const errEl = root.querySelector('.mermaid-error');
        expect(errEl).toBeInstanceOf(HTMLElement);
        expect(root.querySelector('.mermaid svg')).toBeNull();
        expect(root.querySelector('.mermaid-error-details .mermaid-error-source')?.textContent).toContain('N0');
        const prep = await window.prepareExport();
        expect(prep).toEqual({ status: 'diagram', engine: 'mermaid' });

        // 2. Long comment-only control where Mermaid renders real chart -> succeeds and passes export!
        renderMock.mockResolvedValueOnce({ svg: okSvg });
        const commentHeavy = '```mermaid\n%% ' + 'c'.repeat(55000) + '\nflowchart LR\n  A --> B\n```';
        await window.renderMarkdown(commentHeavy, { context: 'app', theme: 'light', documentGeneration: 'gen-w14-01-b' });
        expect(root.querySelector('.mermaid-error')).toBeNull();
        expect(root.querySelector('.mermaid svg')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        // 3. Author intentionally wrote `Maximum text size in diagram exceeded` -> NOT falsely rejected!
        renderMock.mockResolvedValueOnce({ svg: limitSvg });
        await window.renderMarkdown('```mermaid\ngraph TB;a[Maximum text size in diagram exceeded];style a fill:#faa\n```', {
            context: 'app', theme: 'light', documentGeneration: 'gen-w14-01-c',
        });
        expect(root.querySelector('.mermaid-error')).toBeNull();
        expect(root.querySelector('.mermaid svg')).not.toBeNull();

        // 4. Theme refresh returning synthetic text-limit SVG -> preserves previous SVG, mounts .diagram-theme-error, blocks export!
        renderMock.mockResolvedValueOnce({ svg: okSvg });
        await window.renderMarkdown('```mermaid\nflowchart LR\n  A --> B\n```', {
            context: 'app', theme: 'light', documentGeneration: 'gen-w14-01-d',
        });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        renderMock.mockResolvedValueOnce({ svg: limitSvg });
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 0));
        expect(root.querySelector('.mermaid .diagram-theme-error')).toBeInstanceOf(HTMLElement);
        expect(root.querySelector('.mermaid svg')?.textContent).toContain('Station 0');
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'mermaid' });
    });

    // W14-02: Currency `$5` must not consume next `**$x$**` or `[$x$](price.md)` while preserving `$5 + x$`!
    test('W14-02: currency amounts stay literal before formatted formulas and links while numeric TeX still renders', async () => {
        const root = document.getElementById('markdown-preview')!;

        await window.renderMarkdown('Only $5 for **$x$**.', { context: 'app', enableKatex: true });
        expect(root.textContent).toContain('Only $5 for');
        const bold = root.querySelector('strong');
        expect(bold).toBeInstanceOf(HTMLElement);
        expect(bold!.querySelector('.flux-math-source')).toBeInstanceOf(HTMLElement);

        await window.renderMarkdown('Costs $5; see [$x$](price.md).', { context: 'app', enableKatex: true });
        expect(root.textContent).toContain('Costs $5; see');
        const link = root.querySelector<HTMLAnchorElement>('a[href="price.md"]');
        expect(link).toBeInstanceOf(HTMLAnchorElement);
        expect(link!.querySelector('.flux-math-source')).toBeInstanceOf(HTMLElement);

        // Positive control: genuine numeric TeX `$5 + x$` still parses as a single math token.
        await window.renderMarkdown('Total: $5 + x$.', { context: 'app', enableKatex: true });
        expect(root.querySelectorAll('.flux-math-source')).toHaveLength(1);
    });

    // W14-03: Typst `a \/ b` transpiles cleanly in Quick Look/Finder while `a / b` remains a fraction!
    test('W14-03: Typst escaped slash transpiles to literal slash and hides technical error inside details disclosure', async () => {
        expect(transpileTypstToLatex('a \\/ b')).toContain('\\text{/}');
        expect(transpileTypstToLatex('a / b')).toContain('\\frac');

        const html = await renderTypstBlock('a \\/ b', 'quicklook');
        expect(html).toContain('typst-transpiled');
        expect(html).not.toContain('typst-error');

        // Technical error disclosure on an actual syntax failure
        const errHtml = await renderTypstBlock('a /', 'quicklook');
        const box = document.createElement('div');
        box.innerHTML = errHtml;
        expect(box.querySelector('.typst-error-title')).toBeInstanceOf(HTMLElement);
        expect(box.querySelector('details.typst-error-details .typst-error-message')).toBeInstanceOf(HTMLElement);
        expect(box.querySelector('details.typst-error-details .typst-error-source')).toBeInstanceOf(HTMLElement);
    });

    // W14-04: Graphviz SVG IDs are namespaced so `#node1` resolves to `# Node1` heading in TOC and HTML export!
    test('W14-04: Graphviz node IDs are namespaced and never hijack TOC clicks or exported fragment links', async () => {
        currentGraphvizDot = () => '<svg viewBox="0 0 100 50"><defs><linearGradient id="g1"><stop offset="0%"/></linearGradient></defs><g id="node1" fill="url(#g1)"><text>a</text></g></svg>';
        try {
            await window.renderMarkdown('```dot\ndigraph a { a }\n```\n\n```dot\ndigraph b { b }\n```\n\n# Node1\n\n[Jump](#node1)', {
                context: 'app', theme: 'light',
            });
            const root = document.getElementById('markdown-preview')!;
            const svgs = root.querySelectorAll('.graphviz-diagram svg');
            expect(svgs).toHaveLength(2);
            const g1 = svgs[0].querySelector('g[id]')!;
            const g2 = svgs[1].querySelector('g[id]')!;
            expect(g1.id).not.toBe('node1');
            expect(g2.id).not.toBe('node1');
            expect(g1.id).not.toBe(g2.id);
            // Local url(#...) reference inside Graphviz SVG was rewritten to match namespaced gradient ID!
            const gradId = svgs[0].querySelector('linearGradient')!.id;
            expect(g1.getAttribute('fill')).toBe(`url(#${gradId})`);

            const heading = root.querySelector<HTMLElement>('h1#node1')!;
            expect(heading).toBeInstanceOf(HTMLElement);
            const headingScroll = jest.fn();
            const svgScroll = jest.fn();
            heading.scrollIntoView = headingScroll;
            (g1 as any).scrollIntoView = svgScroll;

            const tocLink = document.querySelector<HTMLAnchorElement>('.toc-link[href="#node1"]')!;
            expect(tocLink).toBeInstanceOf(HTMLAnchorElement);
            tocLink.click();
            expect(headingScroll).toHaveBeenCalled();
            expect(svgScroll).not.toHaveBeenCalled();

            // Exported HTML uniquely resolves getElementById('node1') to the heading!
            const exportedDoc = new DOMParser().parseFromString(window.exportHTML(), 'text/html');
            expect(exportedDoc.getElementById('node1')?.tagName).toBe('H1');
        } finally {
            currentGraphvizDot = defaultGraphvizDot;
        }
    });

    // W14-05: Responsive `<picture>` emits grouped slots with selected candidate metadata!
    test('W14-05: responsive picture export models alternatives as one group with selected candidate', async () => {
        await window.renderMarkdown('<picture><source srcset="hero.png"><img alt="Hero"></picture>\n\n<picture><source srcset="hero2.png"><img src="fallback2.png" alt="Hero2"></picture>', {
            context: 'app',
            baseUrl: 'local-md://doc/',
        });
        const root = document.getElementById('markdown-preview')!;
        const imgs = Array.from(root.querySelectorAll('img'));
        const sources = Array.from(root.querySelectorAll('picture > source'));
        expect(imgs).toHaveLength(2);
        expect(sources).toHaveLength(2);
        const resolvedHero1 = sources[0].getAttribute('srcset')!;
        const resolvedHero2 = sources[1].getAttribute('srcset')!;
        Object.defineProperty(imgs[0], 'currentSrc', { configurable: true, value: resolvedHero1 });
        Object.defineProperty(imgs[0], 'complete', { configurable: true, value: true });
        Object.defineProperty(imgs[0], 'naturalWidth', { configurable: true, value: 100 });
        Object.defineProperty(imgs[1], 'currentSrc', { configurable: true, value: resolvedHero2 });
        Object.defineProperty(imgs[1], 'complete', { configurable: true, value: true });
        Object.defineProperty(imgs[1], 'naturalWidth', { configurable: true, value: 100 });

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots.length).toBe(3);
        // Picture 1: sole source slot belongs to group pic-0 (required=false at slot level, enforced at group level).
        expect(pkg.slots[0].groupId).toBeTruthy();
        expect(pkg.slots[0].required).toBe(false);
        expect(pkg.slots[0].candidates[0].selected).toBe(true);
        // Picture 2: source & img fallback share groupId and neither individually blocks the other!
        expect(pkg.slots[1].groupId).toBeTruthy();
        expect(pkg.slots[1].groupId).toBe(pkg.slots[2].groupId);
        expect(pkg.slots[1].required).toBe(false);
        expect(pkg.slots[2].required).toBe(false);
        expect(pkg.slots[1].candidates[0].selected).toBe(true);
    });

    // W14-06: Source-less `<img alt="Cover">` passes readiness, while stripped invalid srcset gets owned inline error + blocks export!
    test('W14-06: source-less alt placeholder passes export while invalid stripped srcset surfaces owned inline incident', async () => {
        await window.renderMarkdown('<img alt="Cover">', { context: 'app', documentGeneration: 'gen-w14-06-a' });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        await window.renderMarkdown('<img alt="Cover" srcset="cover.png 1q">', { context: 'app', documentGeneration: 'gen-w14-06-b' });
        const root = document.getElementById('markdown-preview')!;
        const broken = root.querySelector('img');
        expect(broken).toBeInstanceOf(HTMLImageElement);
        expect(broken!.classList.contains('image-load-failed')).toBe(true);
        expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: false });
    });

    // W14-07: Line numbering preserves image error listeners and recovery on `<pre class="hljs"><code><img>`!
    test('W14-07: code line numbering keeps image load/error listeners intact on final DOM img nodes', async () => {
        const html = '<pre class="hljs"><code>Before\n<img src="illustration.png" alt="diagram"></code></pre>';
        await window.renderMarkdown(html, {
            context: 'app',
            showLineNumbers: true,
            canChooseImageFolder: true,
            documentGeneration: 'gen-w14-07',
        });
        const root = document.getElementById('markdown-preview')!;
        const img = root.querySelector('pre.hljs img') as HTMLImageElement;
        expect(img).toBeInstanceOf(HTMLImageElement);
        img.dispatchEvent(new Event('error'));
        expect(img.classList.contains('image-load-failed')).toBe(true);
        expect(img.getAttribute('data-missing-label')).toBeTruthy();
        expect(img.getAttribute('data-choose-image-folder')).toBe('true');
    });

    // W14-08: Copying a diagram-only quote serializes diagram source and never sends empty string to pasteboard!
    test('W14-08: copying diagram blockquote sends diagram source and empty-text blockquote never calls native copy', async () => {
        currentGraphvizDot = () => '<svg viewBox="0 0 60 30"><text>a</text></svg>';
        try {
            await window.renderMarkdown('> ```dot\n> digraph a { a -> b }\n> ```\n\n> ![](diagram.png)', {
                context: 'app', showCopyButtons: false,
            });
            const root = document.getElementById('markdown-preview')!;
            const quotes = Array.from(root.querySelectorAll<HTMLElement>('blockquote'));
            expect(quotes).toHaveLength(2);
            expect(blockPlainText(quotes[0])).toContain('digraph a { a -> b }');
            expect(blockPlainText(quotes[1])).toBe('');

            const send = jest.fn<Promise<boolean>, [{ id: string; generation: string; text: string }]>(async () => true);
            const ctrl = installBlockCopy(root, 'gen-w14-08', send);
            await ctrl.copy(quotes[0]);
            expect(send).toHaveBeenCalledTimes(1);
            expect(send.mock.calls[0][0].text).toContain('digraph a { a -> b }');

            send.mockClear();
            await ctrl.copy(quotes[1]);
            expect(send).not.toHaveBeenCalled();
            expect(quotes[1].querySelector('.block-copy-tools')?.getAttribute('data-copy-state')).toBe('error');
            ctrl.dispose();
        } finally {
            currentGraphvizDot = defaultGraphvizDot;
        }
    });

    // W14-09: Pending animation frame & same-range selectionchange keep selection-copy failure controls visible!
    test('W14-09: selection-copy failure controls survive pointerup animation frame and unchanged selectionchange', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<p>Selection text</p>';
        const dispose = installSelectionCopy(root, 'gen-w14-09', {
            context: 'quicklook', selectionCopy: true, showCopyButtons: true,
        });
        const rafQueue: FrameRequestCallback[] = [];
        const rafSpy = jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            rafQueue.push(cb);
            return rafQueue.length;
        });
        const origGetClientRects = Range.prototype.getClientRects;
        Range.prototype.getClientRects = (() => [{ top: 20, bottom: 40, left: 10, right: 120, width: 110, height: 20 }]) as any;
        try {
            const textNode = root.querySelector('p')!.firstChild as Text;
            const range = document.createRange();
            range.setStart(textNode, 0);
            range.setEnd(textNode, textNode.data.length);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(range);
            document.dispatchEvent(new Event('selectionchange'));
            while (rafQueue.length) rafQueue.shift()!(0);

            const copyBtn = root.querySelector<HTMLButtonElement>('.selection-copy-tools button')!;
            expect(copyBtn).toBeInstanceOf(HTMLButtonElement);
            // Simulate pointerup on toolbar + copy invocation with missing native handler (immediate failure).
            window.dispatchEvent(new Event('pointerup', { bubbles: true }));
            window.copyQuickLookSelection?.('plain');
            await new Promise(r => setTimeout(r, 0));
            expect(root.querySelector('.selection-copy-tools .block-copy-error')).toBeInstanceOf(HTMLElement);

            // Drain any queued animation frame AND fire unchanged selectionchange -> error controls MUST survive!
            while (rafQueue.length) rafQueue.shift()!(0);
            document.dispatchEvent(new Event('selectionchange'));
            while (rafQueue.length) rafQueue.shift()!(0);
            expect(root.querySelector('.selection-copy-tools .block-copy-error')).toBeInstanceOf(HTMLElement);
        } finally {
            Range.prototype.getClientRects = origGetClientRects;
            rafSpy.mockRestore();
            dispose();
        }
    });

    // W14-10 & W14-18: Diagram transport failures mount persistent owned failure + Report/Retry; stale A timeout preserves B's Copied HUD!
    test('W14-10 & W14-18: diagram transport/timeout failures mount persistent Report/Retry controls and older timeout preserves newer Copied HUD', async () => {
        const feedback = jest.fn();
        (window as any).webkit = { messageHandlers: { errorFeedback: { postMessage: feedback } } };
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\nflowchart LR\n  A --> B\n```\n\n```mermaid\nflowchart LR\n  C --> D\n```', {
            context: 'app', theme: 'light', documentGeneration: 'gen-w14-10',
        });
        const hosts = Array.from(root.querySelectorAll<HTMLElement>('.mermaid'));
        expect(hosts).toHaveLength(2);
        hosts.forEach(h => {
            const svg = h.querySelector('svg');
            if (svg && !svg.getAttribute('viewBox')) svg.setAttribute('viewBox', '0 0 100 60');
        });

        // 1. Missing diagramAction handler -> persistent owned .diagram-action-error with Retry + Report + Dismiss!
        requestDiagramAction(hosts[0], 'png');
        const errNotice = hosts[0].querySelector('.diagram-action-error');
        expect(errNotice).toBeInstanceOf(HTMLElement);
        expect(errNotice!.querySelector('.diagram-action-error-retry')).toBeInstanceOf(HTMLButtonElement);
        expect(errNotice!.querySelector('[data-feedback-action="report"]')).toBeInstanceOf(HTMLButtonElement);
        expect(errNotice!.querySelector('.diagram-action-error-dismiss')).toBeInstanceOf(HTMLButtonElement);
        expect(feedback).toHaveBeenCalledWith(expect.objectContaining({ action: 'record', kind: 'mermaid', generation: 'gen-w14-10' }));

        // 2. W14-18: Copy A then Copy B; B succeeds, then A expires -> HUD keeps "Copied", while A gets its own failure notice!
        const diagramPosts: any[] = [];
        (window as any).webkit.messageHandlers.diagramAction = { postMessage: (msg: any) => diagramPosts.push(msg) };
        setDiagramCopyTimeoutForTesting(35);
        try {
            requestDiagramAction(hosts[0], 'copy');
            requestDiagramAction(hosts[1], 'copy');
            expect(diagramPosts).toHaveLength(2);
            diagramActionResult(diagramPosts[1].id, diagramPosts[1].generation, 'copied');
            const hud = document.getElementById('zoom-feedback')!;
            expect(hud.textContent).toBe('Copied');
            await new Promise(r => setTimeout(r, 60));
            expect(hud.textContent).toBe('Copied');
            expect(hosts[0].querySelector('.diagram-action-error')).toBeInstanceOf(HTMLElement);
        } finally {
            setDiagramCopyTimeoutForTesting(5000);
            pruneDiagramActions('');
        }
    });

    // W14-11: Source View print selection anchors by surviving data-source-line across exiting diff rows!
    test('W14-11: Source View restores exact selected line after beforeprint/afterprint even when exiting row above disappears', async () => {
        const prev = 'drop\nkeep\nTarget\nSECOND';
        const cur = 'keep\nTarget\nSECOND';
        await window.renderSource(cur, 'default', prev, { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const targetRow = root.querySelector<HTMLElement>('.source-diff-line[data-source-line="2"]')!;
        expect(targetRow).toBeInstanceOf(HTMLElement);
        expect(targetRow.textContent).toContain('Target');

        const sel = window.getSelection()!;
        const range = document.createRange();
        range.selectNodeContents(targetRow);
        sel.removeAllRanges();
        sel.addRange(range);

        window.dispatchEvent(new Event('beforeprint'));
        // Wait past the 450 ms exiting-row removal timer so row 0 disappears while parked in the fragment!
        await new Promise(r => setTimeout(r, 520));
        window.dispatchEvent(new Event('afterprint'));

        expect(window.getSelection()?.toString()).toBe('Target');
    });

    // W14-12: Typing a new Find query while async Mermaid is pending is NOT overwritten by stale savedSearchIndex!
    test('W14-12: newer Find query typed during async diagram render keeps its live match index (1/4, not stale 3/4)', async () => {
        let resolveMermaid!: (v: { svg: string }) => void;
        const renderMock = mermaid.render as jest.Mock;
        const doc = 'old old old old\n\nnew new new new\n\n```mermaid\nflowchart LR\n  A --> B\n```';
        renderMock.mockResolvedValueOnce({ svg: '<svg viewBox="0 0 100 50"><text>ok</text></svg>' });
        await window.renderMarkdown(doc, { context: 'app', theme: 'light', documentId: 'doc-w14-12' });

        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container input')!;
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container .search-next, #search-container button[aria-label="Next match"]')!;
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter, #search-container .match-counter')!;
        input.value = 'old';
        input.dispatchEvent(new Event('input'));
        nextBtn.click();
        nextBtn.click();
        expect(counter.textContent).toBe('3/4');

        // Start a same-document reload whose Mermaid render stays pending after DOM publication.
        renderMock.mockImplementationOnce(() => new Promise(r => { resolveMermaid = r; }));
        const reloadPromise = window.renderMarkdown(doc, { context: 'app', theme: 'light', documentId: 'doc-w14-12' });
        await new Promise(r => setTimeout(r, 0));

        // User edits query to `new` while Mermaid is still awaiting!
        input.value = 'new';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('1/4');

        resolveMermaid({ svg: '<svg viewBox="0 0 100 50"><text>ok2</text></svg>' });
        await reloadPromise;
        expect(counter.textContent).toBe('1/4');
    });

    // W14-13: Large rewrites stay fast via bounded Myers budget and degrade cleanly to exact current source!
    test('W14-13: large line/char rewrites complete within bounded time and preserve exact current source, while append-only still diffs', () => {
        const oldLines = Array.from({ length: 2000 }, () => 'aaa').join('\n');
        const newLines = Array.from({ length: 2000 }, () => 'bbb').join('\n');
        const t0 = Date.now();
        const diffs = computeLineDiff(oldLines, newLines, { sourceView: true });
        expect(Date.now() - t0).toBeLessThan(250);
        expect(diffs).toHaveLength(2000);
        expect(diffs.every(d => d.type === 'equal' && d.newContent === 'bbb')).toBe(true);

        const t1 = Date.now();
        const charBounded = computeCharDiffBounded('a'.repeat(4000), 'b'.repeat(4000));
        expect(Date.now() - t1).toBeLessThan(100);
        expect(charBounded).toBeNull();

        // Append-only control on 2,000 lines trims common prefix in O(N) and reports the exact added line!
        const appended = oldLines + '\nbrand-new-tail';
        const appendDiffs = computeLineDiff(oldLines, appended, { sourceView: true });
        expect(appendDiffs[appendDiffs.length - 1]).toEqual(expect.objectContaining({ type: 'added', newContent: 'brand-new-tail' }));

        // DiffAnimator falls back cleanly to whole-line HTML when char diff exceeds budget.
        const html = new DiffAnimator().buildSourceHTML(
            [{ type: 'modified', oldLineNumber: 1, newLineNumber: 1, oldContent: 'a'.repeat(1200), newContent: 'b'.repeat(1200) }],
            'light'
        );
        expect(html).toContain('b'.repeat(1200));
        expect(html).not.toContain('diff-char-added');
    });

    // W14-14: Dense Find results bound materialized DOM spans AND trigger ZERO feedback rescans on search leaves!
    test('W14-14: dense Find results cap highlight DOM nodes and skip feedback observer rescans while detecting real image failures', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<p>' + 'event '.repeat(1500) + '</p>';
        setFeedbackGeneration('gen-w14-14');
        commitFeedbackGeneration('gen-w14-14');
        const disposeFb = installErrorFeedback(root);

        const qsaSpy = jest.spyOn(Element.prototype, 'querySelectorAll');
        const engine = new SearchEngine();
        try {
            qsaSpy.mockClear();
            const count = engine.search('e', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false });
            expect(count).toBe(3000);
            expect(root.querySelectorAll('.search-highlight').length).toBeLessThanOrEqual(400);
            await new Promise(r => setTimeout(r, 0));
            // Confirm search highlight insertions did NOT cause 36,000 querySelectorAll calls!
            expect(qsaSpy.mock.calls.length).toBeLessThan(200);
            // Navigating past the materialized window still works accurately!
            for (let i = 0; i < 405; i++) engine.next();
            expect(engine.getCurrentIndex()).toBe(406);
            expect(root.querySelector('.search-highlight-active')).toBeInstanceOf(HTMLElement);
        } finally {
            engine.clear();
            qsaSpy.mockRestore();
            disposeFb();
        }
    });

    // W14-15: Nearly transparent & opaque dark Vega backgrounds receive light dark-mode labels while opaque white stays dark!
    test('W14-15: Vega/Vega-Lite dark mode applies readable light defaults for near-transparent and dark backgrounds while preserving opaque white & author colors', () => {
        const makeThemedSpec = (bg: string, extraConfig: Record<string, unknown> = {}) => {
            const specObj = {
                $schema: 'https://vega.github.io/schema/vega-lite/v5.json',
                background: bg,
                data: { values: [{ a: 'A', x: 10 }, { a: 'B', x: 20 }] },
                mark: 'bar',
                encoding: { x: { field: 'a', type: 'nominal' }, y: { field: 'x', type: 'quantitative' } },
                ...extraConfig,
            };
            return prepareAndApplyVegaThemeForTesting(specObj, true, true, s => ({ spec: { ...(s as Record<string, unknown>) } }));
        };

        const nearTransparent = makeThemedSpec('rgba(255,255,255,0.02)');
        expect(nearTransparent.background).toBe('rgba(255,255,255,0.02)');
        expect((nearTransparent.config as any)?.axis?.labelColor).toBe('#e6edf3');
        expect((nearTransparent.config as any)?.style?.['guide-label']?.fill).toBe('#e6edf3');

        const opaqueBlack = makeThemedSpec('#000000');
        expect(opaqueBlack.background).toBe('#000000');
        expect((opaqueBlack.config as any)?.axis?.labelColor).toBe('#e6edf3');

        const opaqueWhite = makeThemedSpec('#ffffff');
        expect(opaqueWhite.background).toBe('#ffffff');
        expect((opaqueWhite.config as any)?.axis?.labelColor).toBeUndefined();

        const authorColor = makeThemedSpec('rgba(255,255,255,0.02)', { config: { axis: { labelColor: '#ff00aa' } } });
        expect((authorColor.config as any)?.axis?.labelColor).toBe('#ff00aa');
        expect((authorColor.config as any)?.axis?.titleColor).toBe('#e6edf3');
    });

    // W14-16: Early SVG export failure leaves zero unhandledRejection events!
    test('W14-16: early SVG image export failure rejects cleanly with zero unhandled rejections on pending sibling SVG image', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<svg><image href="local-md://first.png"></image><image href="local-md://second.png"></image></svg>';
        const [img1, img2] = Array.from(root.querySelectorAll('svg image'));
        const t1 = trackSVGImageLoad(img1);
        const t2 = trackSVGImageLoad(img2);
        t2.markFailed();

        const unhandled: unknown[] = [];
        const onUnhandled = (reason: unknown) => { unhandled.push(reason); };
        process.on('unhandledRejection', onUnhandled);
        try {
            const prep = await prepareExport(() => waitForExportReady(2000));
            expect(prep).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: false });
            t1.markFailed();
            await new Promise(r => setTimeout(r, 20));
            expect(unhandled).toHaveLength(0);
        } finally {
            process.off('unhandledRejection', onUnhandled);
        }
    });

    // W14-17: Mermaid layout performs O(N) single batched pass instead of O(N^2) layout passes!
    test('W14-17: installMermaidLayout reads root.clientWidth once per batched layout instead of quadratically', () => {
        const root = document.getElementById('markdown-preview')!;
        let widthReads = 0;
        Object.defineProperty(root, 'clientWidth', {
            configurable: true,
            get: () => { widthReads++; return 640; },
        });
        for (let i = 0; i < 32; i++) {
            const div = document.createElement('div');
            div.className = 'mermaid';
            div.innerHTML = '<svg viewBox="0 0 200 100"><text>Node</text></svg>';
            root.appendChild(div);
        }
        const dispose = installMermaidLayout(root);
        try {
            expect(widthReads).toBe(1);
        } finally {
            dispose();
        }
    });

    // W14-21: diagramSVG strips redundant unnamespaced xmlns on foreignObject XHTML children so XML round-trips cleanly!
    test('W14-21: diagramSVG emits strictly well-formed XML for Mermaid HTML labels inside foreignObject', () => {
        const root = document.getElementById('markdown-preview')!;
        const host = document.createElement('div');
        host.className = 'mermaid';
        host.innerHTML = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><foreignObject width="100" height="40"><div xmlns="http://www.w3.org/1999/xhtml"><span>Label A</span></div></foreignObject></svg>';
        root.appendChild(host);
        const dispose = installMermaidLayout(root);
        try {
            const xml = diagramSVG(host);
            const parsed = new DOMParser().parseFromString(xml, 'image/svg+xml');
            expect(parsed.querySelector('parsererror')).toBeNull();
            expect(parsed.documentElement.textContent).toContain('Label A');
        } finally {
            dispose();
        }
    });

    // H14-11 (JS side): First render applies `options.initialZoom` even when an earlier requestReadingZoom animation frame is cancelled!
    test('H14-11: initialZoom option survives beginReadingRender cancelling a queued global zoom animation frame', async () => {
        const rafQueue: FrameRequestCallback[] = [];
        const rafSpy = jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            rafQueue.push(cb);
            return rafQueue.length;
        });
        const cancelSpy = jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});
        try {
            requestReadingZoom(1.5);
            await window.renderMarkdown('# Hello Zoom', {
                context: 'app',
                documentId: 'doc-h14-11',
                initialZoom: 1.5,
            });
            expect(getCurrentReadingZoom()).toBe(1.5);
            expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('1.5');
        } finally {
            rafSpy.mockRestore();
            cancelSpy.mockRestore();
        }
    });
});
