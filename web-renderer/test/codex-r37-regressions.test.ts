/**
 * Round 37 Web Renderer regression tests (WR-01..WR-10).
 */
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });

const mermaidRenderMock = jest.fn(async (id: string, code: string) => {
    if (code.includes('classDef search-highlight')) {
        return {
            svg: `<svg id="${id}" viewBox="0 0 220 60" width="220" height="60">` +
                `<style>.search-highlight>*{fill:#ff0000;stroke:#000000;}</style>` +
                `<g class="node default"><text x="10" y="20">Alpha</text></g>` +
                `<g class="node default search-highlight"><text x="110" y="20">Beta</text></g>` +
                `<g class="node default"><text x="170" y="20">FindMe</text></g>` +
                `</svg>`,
        };
    }
    return {
        svg: `<svg id="${id}" viewBox="0 0 100 40" width="100" height="40"><rect width="100" height="40"/></svg>`,
    };
});

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

import fs from 'fs';
import path from 'path';
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { diagramSVG } from '../src/diagram-actions';
import { selectedContent } from '../src/selection-content';
import { imageDataForSource } from '../src/image-source';
import { SearchEngine } from '../src/search';
import '../src/index';

function setupDom(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>
        <div id="markdown-preview"></div>
        <div id="search-container"></div>
        <div id="toc-container"></div>
        <div id="link-status-bar"></div>
    `;
    Element.prototype.scrollIntoView = jest.fn();
    window.scrollTo = jest.fn();
    window.scrollBy = jest.fn();
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            diagramAction: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
        },
    };
}

describe('Round 37 Web Renderer regressions (WR-01..WR-10)', () => {
    beforeEach(() => {
        setupDom();
        window.closeDiagramFocus?.({ restoreState: false });
        window.hideHelp?.();
        window.hideSearch?.();
        window.setQuickLookFollow?.(false);
        mermaidRenderMock.mockClear();
    });

    afterEach(() => {
        window.closeDiagramFocus?.({ restoreState: false });
        window.hideHelp?.();
        window.hideSearch?.();
        window.setQuickLookFollow?.(false);
    });

    test('WR-01: unit prices do not consume the opening delimiter of a following formula while division math stays valid', () => {
        const md1 = new MarkdownIt({ html: true });
        const src1 = installMathSyntax(md1, 'wr37-01-en');
        const html1 = md1.render('Plan: $5/month ($x$ per year).');
        expect(src1.map(s => s.payload)).toEqual(['x']);
        expect(html1).toContain('Plan: $5/month (');
        expect(html1).toContain(' per year).');

        const md2 = new MarkdownIt({ html: true });
        const src2 = installMathSyntax(md2, 'wr37-01-zh');
        const html2 = md2.render('费用为$5/月，折扣率为$x$。');
        expect(src2.map(s => s.payload)).toEqual(['x']);
        expect(html2).toContain('费用为$5/月，折扣率为');
        expect(html2).toContain('。');

        const md3 = new MarkdownIt({ html: true });
        const src3 = installMathSyntax(md3, 'wr37-01-paren-tight');
        const html3 = md3.render('Plan: $5/month($x$) and 费用为$5/月（$y$）。');
        expect(src3.map(s => s.payload)).toEqual(['x', 'y']);
        expect(html3).toContain('$5/month(');
        expect(html3).toContain('费用为$5/月（');

        // Positive math control: ratio division `$5/x$` and adjacent formula `$y$` remain valid formulas.
        const mdPos = new MarkdownIt({ html: true });
        const srcPos = installMathSyntax(mdPos, 'wr37-01-pos');
        mdPos.render('Ratio $5/x$ and $y$ plus $5/x + 1$.');
        expect(srcPos.map(s => s.payload)).toEqual(['5/x', 'y', '5/x + 1']);
    });

    test('WR-02: closing Diagram Focus normally after progressive render keeps restored readingState/initialZoom and saves 160%', async () => {
        const svgData = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50" viewBox="0 0 100 50"><rect width="100" height="50"/></svg>'
        );
        const markdown = `![chart](pic.svg)\n\n${'A'.repeat(25_000)}\n\nTail paragraph`;

        for (const mode of ['readingState', 'initialZoom'] as const) {
            setupDom();
            window.setZoomLevel(1.0);
            const readingJourneyBridge = jest.fn();
            window.webkit!.messageHandlers!.readingJourney = { postMessage: readingJourneyBridge };
            const root = document.getElementById('markdown-preview')!;

            const renderPromise = window.renderMarkdown(markdown, {
                context: 'app',
                progressive: true,
                documentId: `doc-wr02-${mode}`,
                documentGeneration: `gen-wr02-${mode}`,
                imageData: { 'pic.svg': svgData },
                ...(mode === 'readingState'
                    ? { readingState: { id: '', hash: '', index: 0, top: 0, scrollY: 0, zoom: 1.6, mode: 'preview' as const } }
                    : { initialZoom: 1.6 }),
            });

            const firstImg = root.querySelector('img.svg-image') as HTMLImageElement | null;
            expect(firstImg).not.toBeNull();
            Object.defineProperty(firstImg!, 'naturalWidth', { value: 100, configurable: true });
            Object.defineProperty(firstImg!, 'naturalHeight', { value: 50, configurable: true });
            Object.defineProperty(firstImg!, 'complete', { value: true, configurable: true });
            firstImg!.getBoundingClientRect = () => ({ width: 100, height: 50, top: 0, left: 0, right: 100, bottom: 50, x: 0, y: 0, toJSON() {} } as DOMRect);
            firstImg!.dispatchEvent(new Event('load'));

            const focusBtn = root.querySelector<HTMLButtonElement>('[data-diagram-action="focus"]');
            expect(focusBtn).not.toBeNull();
            focusBtn!.click();
            expect(document.querySelector('#diagram-focus')).not.toBeNull();

            await renderPromise;
            expect(window.getReadingZoom?.()).toBeCloseTo(1.6, 4);

            // Diagram-only zoom inside Focus remains independent of document reading zoom.
            window.stepReadingZoom(0.1);
            expect(window.getReadingZoom?.()).toBeCloseTo(1.6, 4);

            readingJourneyBridge.mockClear();
            // Normal close (restoreState defaults to true) must keep 160% zoom and emit 160% save payload.
            expect(window.closeDiagramFocus()).toBe(true);
            expect(window.getReadingZoom?.()).toBeCloseTo(1.6, 4);
            const savePayloads = readingJourneyBridge.mock.calls
                .map(c => c[0])
                .filter((msg: any) => msg && msg.action === 'save');
            expect(savePayloads.length).toBeGreaterThanOrEqual(1);
            expect(savePayloads[savePayloads.length - 1].state.zoom).toBeCloseTo(1.6, 4);
        }
    });

    test('WR-03: Copy as Markdown preserves generated GitHub alerts with resolved links and lists while leaving ordinary HTML untouched', async () => {
        const md = [
            '> [!IMPORTANT]',
            '> [OK][r]',
            '',
            '> [!WARNING]',
            '> - [First][r]',
            '> - Second item',
            '',
            '<div class="markdown-alert markdown-alert-note"><p class="markdown-alert-title">Note</p><p>Authored HTML</p></div>',
            '',
            '[r]: https://example.com',
        ].join('\n');

        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'gen-wr03' });
        const preview = document.getElementById('markdown-preview')!;
        const importantAlert = preview.querySelector('.markdown-alert-important')!;
        const warningAlert = preview.querySelector('.markdown-alert-warning')!;
        const authoredDiv = preview.querySelector('.markdown-alert-note')!;

        // Select the entire IMPORTANT alert and copy as Markdown.
        const range1 = document.createRange();
        range1.selectNodeContents(importantAlert);
        const copiedImportant = selectedContent(preview, range1, 'markdown')!;
        expect(copiedImportant).toBe('> [!IMPORTANT]\n> [OK](https://example.com)');

        // Re-rendering the copied Markdown produces a real GitHub alert with the resolved link.
        await window.renderMarkdown(copiedImportant, { context: 'app', documentGeneration: 'gen-wr03-rerender' });
        const rerendered = document.getElementById('markdown-preview')!;
        expect(rerendered.querySelector('.markdown-alert.markdown-alert-important')).not.toBeNull();
        expect(rerendered.querySelector('.markdown-alert-important a')?.getAttribute('href')).toBe('https://example.com');

        // Re-render original doc and check WARNING with list + authored HTML control.
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'gen-wr03-2' });
        const preview2 = document.getElementById('markdown-preview')!;
        const warn2 = preview2.querySelector('.markdown-alert-warning')!;
        const range2 = document.createRange();
        range2.selectNodeContents(warn2);
        const copiedWarning = selectedContent(preview2, range2, 'markdown')!;
        expect(copiedWarning.startsWith('> [!WARNING]\n')).toBe(true);
        const bodyLines = copiedWarning.split('\n').slice(1);
        expect(bodyLines.length).toBeGreaterThanOrEqual(2);
        expect(bodyLines.every(line => line.startsWith('> '))).toBe(true);
        expect(copiedWarning).toContain('[First](https://example.com)');
        expect(copiedWarning).toContain('Second item');

        // Authored HTML div (not renderer-owned) is NOT turned into a `> [!NOTE]` callout.
        const authored2 = preview2.querySelector('.markdown-alert-note')!;
        expect(authored2).not.toBeNull();
        expect(authoredDiv).not.toBeNull();
        const range3 = document.createRange();
        range3.selectNodeContents(authored2);
        const copiedAuthored = selectedContent(preview2, range3, 'markdown')!;
        expect(copiedAuthored).not.toContain('> [!NOTE]');
    });

    test('WR-04: prepareExport reports mixed with canChooseImageFolder=false for ambiguous srcset-only and mixed fallback images', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // Srcset-only remote + data URI with empty currentSrc.
        await window.renderMarkdown(
            '<img srcset="https://example.org/low.png 1x, data:image/png;base64,AAAA 2x">',
            {
                context: 'app',
                baseUrl: '/docs',
                isFileBacked: true,
                canChooseImageFolder: true,
                documentGeneration: 'gen-wr04-srcset-only',
            }
        );
        const img1 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img1, 'currentSrc', { configurable: true, get: () => '' });
        img1.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(img1.dataset.imageProvenance).toBe('unknown');
        expect(img1.dataset.chooseImageFolder).toBeUndefined();
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'mixed',
            canChooseImageFolder: false,
        });

        // Ambiguous responsive image with local fallback src vs remote fallback src -> both report mixed / canChooseImageFolder=false.
        for (const [id, markup] of [
            ['local-fb', '<img src="local.png" srcset="https://example.org/hi.png 2x">'],
            ['remote-fb', '<img src="https://example.org/low.png" srcset="local-hi.png 2x">'],
        ] as const) {
            await window.renderMarkdown(markup, {
                context: 'app',
                baseUrl: '/docs',
                isFileBacked: true,
                canChooseImageFolder: true,
                documentGeneration: `gen-wr04-${id}`,
            });
            const img = preview.querySelector<HTMLImageElement>('img')!;
            Object.defineProperty(img, 'currentSrc', { configurable: true, get: () => '' });
            img.dispatchEvent(new Event('error'));
            await new Promise(resolve => setTimeout(resolve, 0));
            expect(img.dataset.imageProvenance).toBe('unknown');
            expect(await window.prepareExport()).toEqual({
                status: 'image',
                imageCategory: 'mixed',
                canChooseImageFolder: false,
            });
        }
    });

    test('WR-05: headings in later progressive slices exclude hidden text from Contents links, titles, and breadcrumbs while keeping heading ID', async () => {
        const markdown = `# Alpha\n\n${'A'.repeat(25_000)}\n\n## Visible <span hidden>HIDDEN</span> text\n`;
        await window.renderMarkdown(markdown, {
            context: 'app',
            progressive: true,
            documentGeneration: 'gen-wr05-prog',
        });

        const preview = document.getElementById('markdown-preview')!;
        const h2 = preview.querySelector<HTMLElement>('h2')!;
        expect(h2.id).toBe('visible-hidden-text');

        const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('.toc-link'));
        expect(tocLinks.length).toBe(2);
        expect(tocLinks[1].textContent).toBe('Visible text');
        expect(tocLinks[1].title).toBe('Visible text');
        expect(tocLinks[1].getAttribute('href')).toBe('#visible-hidden-text');

        document.dispatchEvent(new CustomEvent('reading-heading', { detail: { id: h2.id } }));
        const readingCurrent = document.querySelector<HTMLElement>('.reading-current')!;
        expect(readingCurrent.textContent).toBe('Visible text');
    });

    test('WR-06: fragmented >400-span fallback range maps end boundary onto split replacement node and has CSS ::highlight rules', () => {
        const css = fs.readFileSync(path.resolve(__dirname, '../src/styles/search.css'), 'utf8');
        expect(css).toContain('::highlight(flux-search-range)');
        expect(css).toContain('::highlight(flux-search-range-active)');

        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `<p>${'<span>x</span>'.repeat(449)}xx</p>`;

        const highlightsMap = new Map<string, { ranges: Range[] }>();
        class FakeHighlight {
            ranges: Range[];
            constructor(...ranges: Range[]) { this.ranges = ranges; }
        }
        const origCSS = (globalThis as any).CSS;
        const origHighlight = (globalThis as any).Highlight;
        (globalThis as any).CSS = { highlights: highlightsMap };
        (globalThis as any).Highlight = FakeHighlight;

        const engine = new SearchEngine();
        try {
            const count = engine.search('x{450}|x', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false });
            expect(count).toBe(2);

            const rangeHL = highlightsMap.get('flux-search-range');
            expect(rangeHL).toBeDefined();
            expect(rangeHL!.ranges.length).toBe(1);
            expect(rangeHL!.ranges[0].toString()).toBe('x'.repeat(450));

            // Hit 0 is active -> active custom highlight carries the 450-char range.
            const activeHL0 = highlightsMap.get('flux-search-range-active');
            expect(activeHL0?.ranges[0].toString()).toBe('x'.repeat(450));

            // Navigating to hit 2 clears active fallback range while keeping base range intact (getCurrentIndex is 1-based).
            engine.next();
            expect(engine.getCurrentIndex()).toBe(2);
            expect(highlightsMap.has('flux-search-range-active')).toBe(false);
            expect(highlightsMap.get('flux-search-range')?.ranges[0].toString()).toBe('x'.repeat(450));

            // Navigating back to hit 1 restores active 450-char range.
            engine.previous();
            expect(engine.getCurrentIndex()).toBe(1);
            expect(highlightsMap.get('flux-search-range-active')?.ranges[0].toString()).toBe('x'.repeat(450));

            engine.clear();
            expect(highlightsMap.has('flux-search-range')).toBe(false);
            expect(highlightsMap.has('flux-search-range-active')).toBe(false);
        } finally {
            engine.clear();
            (globalThis as any).CSS = origCSS;
            (globalThis as any).Highlight = origHighlight;
        }
    });

    test('WR-07: Follow incremental append preserves RTL dir on authored elements carrying data-flux-owned', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const initial = '<p data-flux-owned>هذا نص عربي طويل يشرح التعليمات بالتفصيل</p>\n\no';
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-wr07',
            documentGeneration: 'gen-wr07',
        };
        await window.renderMarkdown(initial, opts);
        expect(preview.getAttribute('dir')).toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, opts);
        const origP = preview.querySelector('p[data-flux-owned]');
        expect(origP).not.toBeNull();

        const res = await window.renderMarkdown('k', { ...opts, followAppendBase: initial.length });
        expect(res).toBeUndefined();
        expect(preview.querySelector('p[data-flux-owned]')).toBe(origP);
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('WR-08: diagramSVG preserves authored Mermaid search-highlight class while removing genuine Find highlight classes', async () => {
        await window.renderMarkdown(
            '```mermaid\nflowchart LR\n  A[Alpha] --> B[Beta] --> C[FindMe]\n  classDef search-highlight fill:#ff0000,stroke:#000000\n  class B search-highlight\n```\n',
            { context: 'app', documentGeneration: 'gen-wr08' }
        );
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        const liveSvg = host.querySelector<SVGSVGElement>('svg')!;

        // 1. With Find closed, standalone SVG export preserves the authored `search-highlight` class on Beta.
        const exportedClosed = diagramSVG(host);
        const parsedClosed = new DOMParser().parseFromString(exportedClosed, 'image/svg+xml');
        const betaClosed = Array.from(parsedClosed.querySelectorAll('g.node')).find(g => g.textContent?.includes('Beta'));
        expect(betaClosed?.classList.contains('search-highlight')).toBe(true);

        // 2. With Find active on `FindMe`, Find adds `svg-search-highlight` & `search-highlight-active` to FindMe's <text>.
        const engine = new SearchEngine();
        const found = engine.search('FindMe', { caseSensitive: true, wholeWord: false, useRegex: false }, { scroll: false });
        expect(found).toBe(1);
        const findTextLive = Array.from(liveSvg.querySelectorAll('text')).find(t => t.textContent === 'FindMe')!;
        expect(findTextLive.classList.contains('svg-search-highlight')).toBe(true);
        expect(findTextLive.classList.contains('search-highlight-active')).toBe(true);

        const exportedActive = diagramSVG(host);
        const parsedActive = new DOMParser().parseFromString(exportedActive, 'image/svg+xml');
        const betaActive = Array.from(parsedActive.querySelectorAll('g.node')).find(g => g.textContent?.includes('Beta'));
        const findTextExported = Array.from(parsedActive.querySelectorAll('text')).find(t => t.textContent === 'FindMe')!;
        // Authored class survives; genuine Find classes are stripped from exported SVG.
        expect(betaActive?.classList.contains('search-highlight')).toBe(true);
        expect(findTextExported.classList.contains('svg-search-highlight')).toBe(false);
        expect(findTextExported.classList.contains('search-highlight-active')).toBe(false);
        // Live DOM still has its Find highlight classes restored after export.
        expect(findTextLive.classList.contains('svg-search-highlight')).toBe(true);
        expect(findTextLive.classList.contains('search-highlight-active')).toBe(true);

        // 3. If an SVG <text> already had authored `svg-search-highlight` before Find ran, Find clear preserves it.
        engine.clear();
        const alphaText = Array.from(liveSvg.querySelectorAll('text')).find(t => t.textContent === 'Alpha')!;
        alphaText.classList.add('svg-search-highlight');
        expect(engine.search('Alpha', { caseSensitive: true, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);
        const exportedPreexisting = diagramSVG(host);
        const parsedPre = new DOMParser().parseFromString(exportedPreexisting, 'image/svg+xml');
        const alphaExported = Array.from(parsedPre.querySelectorAll('text')).find(t => t.textContent === 'Alpha')!;
        expect(alphaExported.classList.contains('svg-search-highlight')).toBe(true);
        engine.clear();
        expect(alphaText.classList.contains('svg-search-highlight')).toBe(true);
    });

    test('QS-06: Quick Look imageAliases matches raw spellings only so missing plot%2520A.png never displays plot%20A.png', () => {
        const assetA = 'data:image/png;base64,AAAA';
        const assetB = 'data:image/png;base64,BBBB';

        // Case 1: Only `plot A.png` exists (`imageAliases["plot%20A.png"]`), `plot%20A.png` (literal `%20`) is missing.
        const assetsMissingB = { a1: assetA };
        const aliasesMissingB = { 'plot%20A.png': 'a1', './plot%20A.png': 'a1' };
        expect(imageDataForSource('plot%20A.png', undefined, assetsMissingB, aliasesMissingB)).toBe(assetA);
        expect(imageDataForSource('./plot%20A.png', undefined, assetsMissingB, aliasesMissingB)).toBe(assetA);
        expect(imageDataForSource('plot%2520A.png', undefined, assetsMissingB, aliasesMissingB)).toBeUndefined();

        // Case 2: Both `plot A.png` and `plot%20A.png` exist -> distinct assets returned for each spelling.
        const assetsBoth = { a1: assetA, a2: assetB };
        const aliasesBoth = { 'plot%20A.png': 'a1', 'plot%2520A.png': 'a2' };
        expect(imageDataForSource('plot%20A.png', undefined, assetsBoth, aliasesBoth)).toBe(assetA);
        expect(imageDataForSource('plot%2520A.png', undefined, assetsBoth, aliasesBoth)).toBe(assetB);
    });
});
