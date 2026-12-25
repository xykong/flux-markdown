/**
 * Isolated regression tests for Round 30 Codex Astra Max 6.3 blind audit (Web Renderer W30-01..W30-16).
 */
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { TextDecoder, TextEncoder } from 'util';

const mermaidInitMock = jest.fn();
const mermaidRenderMock = jest.fn(async (id: string, _code?: string) => ({
    svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><text x="10" y="30">DiagramLabel</text></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mermaidInitMock(...args),
        render: (...args: [string, string]) => mermaidRenderMock(...args),
    },
}));

let failVegaLoad = false;
let failVegaLiteLoad = false;
let failGraphvizLoad = false;

jest.mock('vega', () => {
    if (failVegaLoad) throw new Error('Simulated vega load failure');
    return {
        __esModule: true,
        parse: jest.fn((spec: unknown) => spec),
        View: jest.fn().mockImplementation(() => ({
            initialize: jest.fn().mockReturnThis(),
            runAsync: jest.fn(async () => undefined),
            toSVG: jest.fn(async () => '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30" viewBox="0 0 40 30"><rect width="40" height="30"/></svg>'),
            finalize: jest.fn(),
        })),
    };
});

jest.mock('vega-lite', () => {
    if (failVegaLiteLoad) throw new Error('Simulated vega-lite load failure');
    return {
        __esModule: true,
        compile: jest.fn((spec: unknown) => ({ spec })),
    };
});

jest.mock('@hpcc-js/wasm-graphviz', () => {
    if (failGraphvizLoad) throw new Error('Simulated graphviz load failure');
    return {
        __esModule: true,
        Graphviz: {
            load: jest.fn(async () => ({
                dot: jest.fn(() => '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30" viewBox="0 0 40 30"><rect width="40" height="30"/></svg>'),
            })),
        },
    };
});

Object.assign(globalThis, { TextDecoder, TextEncoder });

const actualMathEngine = jest.requireActual('../src/math-engine') as typeof import('../src/math-engine');
const renderMathSourcesMock = jest.fn((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
    actualMathEngine.renderMathSources(...args)
);
jest.mock('../src/math-engine', () => ({
    ...jest.requireActual('../src/math-engine'),
    renderMathSources: (...args: Parameters<typeof actualMathEngine.renderMathSources>) => renderMathSourcesMock(...args),
}));

import '../src/index';
import { blockPlainText } from '../src/block-copy';
import { diagramExportUnavailableReason, diagramSVG, svgHasUnembeddedLinkedImages } from '../src/diagram-actions';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen, focusedDiagramHostForRoot } from '../src/diagram-focus';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { setReadingZoom } from '../src/reading-zoom';
import { extractVisibleProseFromElement } from '../src/rtl';
import { markRendererOwned } from '../src/renderer-owned';
import { SearchEngine } from '../src/search';

function selectNodeText(node: Text, start = 0, end = node.data.length): void {
    const range = document.createRange();
    range.setStart(node, start);
    range.setEnd(node, end);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
}

describe('Round 30 Codex audit regressions (W30-01..W30-16)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        failVegaLoad = false;
        failVegaLiteLoad = false;
        failGraphvizLoad = false;
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        window.__fluxLang = undefined;
        document.documentElement.lang = 'en';
        mermaidInitMock.mockReset();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><text x="10" y="30">DiagramLabel</text></svg>`,
        }));
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
            actualMathEngine.renderMathSources(...args)
        );
        closeDiagramFocus({ restoreState: false });
        window.getSelection()?.removeAllRanges();
        HTMLElement.prototype.scrollIntoView = jest.fn();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        document.body.innerHTML = [
            '<div id="reading-controls"><div id="reading-toolbar"></div></div>',
            '<div id="toc-container"></div>',
            '<div id="search-container"></div>',
            '<div id="collapse-btn-container"></div>',
            '<div id="markdown-preview" class="markdown-body"></div>',
            '<div id="loading-status"></div>',
        ].join('');
        window.resetDocumentSurface();
        Object.defineProperty(window, 'webkit', { value: undefined, configurable: true, writable: true });
    });

    test('W30-01: cancelling a reload without initial selection while progressive render A is mid-slice lets A finish cleanly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Warm', {
            context: 'quicklook',
            documentId: 'w30-01-doc',
            documentGeneration: 'gen-0',
        });

        const origSetTimeout = window.setTimeout.bind(window);
        const heldTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const longPara = 'A'.repeat(25_000);
        const renderA = window.renderMarkdown(`${longPara}\n\nFINAL_PARAGRAPH_W30_01`, {
            context: 'quicklook',
            documentId: 'w30-01-doc',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        for (let i = 0; i < 12; i++) await Promise.resolve();
        expect(preview.textContent).toContain('AAAA');
        expect(preview.textContent).not.toContain('FINAL_PARAGRAPH_W30_01');
        expect(window.lastRenderStatus().status).toBe('pending');

        // Hold B in MathJax WITHOUT any selection active when B starts!
        let releaseMathB!: () => void;
        const mathHoldB = new Promise<void>(r => { releaseMathB = r; });
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await mathHoldB;
            return actualMathEngine.renderMathSources(...args);
        });

        const renderB = window.renderMarkdown('Reload B with $x$', {
            context: 'quicklook',
            documentId: 'w30-01-doc',
            documentGeneration: 'gen-B',
        });
        for (let i = 0; i < 12; i++) await Promise.resolve();

        // Cancel B before it commits (even after selection starts while B waits in math).
        const firstText = preview.querySelector('p')!.firstChild as Text;
        selectNodeText(firstText, 0, 10);
        expect(window.cancelPendingRender('gen-B')).toEqual({ cancelled: true, committed: false });
        releaseMathB();
        await renderB;

        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            heldTasks.shift()!();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await renderA;
        window.getSelection()?.removeAllRanges();

        expect(preview.textContent).toContain('FINAL_PARAGRAPH_W30_01');
        expect(window.lastRenderStatus().status).toBe('completed');
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
        expect(window.navigateDocumentPosition({ line: 3 })).toBe(true);
    });

    test('W30-02: Quick Look protects active selection inside Diagram Focus across same-file reload and Follow status', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Paragraph text\n\n```mermaid\ngraph TD\nA-->B\n```', {
            context: 'quicklook',
            documentId: 'w30-02-doc',
            documentGeneration: 'gen-1',
            followFile: true,
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        expect(isDiagramFocusOpen()).toBe(true);
        expect(focusedDiagramHostForRoot(preview)).toBe(host);

        const labelText = host.querySelector('text')!.firstChild as Text;
        selectNodeText(labelText, 0, 7);
        expect(window.quickLookFollowStatus().selected).toBe(true);

        // Start a same-file reload while selection is inside the focused diagram.
        const reload = window.renderMarkdown('Updated after focus selection', {
            context: 'quicklook',
            documentId: 'w30-02-doc',
            documentGeneration: 'gen-2',
            followFile: true,
        });
        await new Promise(r => setTimeout(r, 80));
        expect(isDiagramFocusOpen()).toBe(true);
        expect(preview.textContent).not.toContain('Updated after focus selection');

        // Move selection to #markdown-preview while reload is still waiting -> still deferred!
        const paraText = preview.querySelector('p')!.firstChild as Text;
        selectNodeText(paraText, 0, 5);
        await new Promise(r => setTimeout(r, 80));
        expect(isDiagramFocusOpen()).toBe(true);
        expect(preview.textContent).not.toContain('Updated after focus selection');

        // Clear selection -> reload commits and closes Focus cleanly!
        window.getSelection()?.removeAllRanges();
        await reload;
        expect(isDiagramFocusOpen()).toBe(false);
        expect(preview.textContent).toContain('Updated after focus selection');
    });

    test('W30-03: early direct navigateDocumentPosition into a quoted heading stays expanded after initial blockquote collapse', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origSetTimeout = window.setTimeout.bind(window);
        const heldTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const tail = 'B'.repeat(25_000);
        const renderPromise = window.renderMarkdown(`> # Quoted\n>\n> Body line\n\n${tail}\n\nFinal`, {
            context: 'app',
            documentId: 'w30-03-doc',
            documentGeneration: 'gen-1',
            collapseBlockquotes: true,
            progressive: true,
        });
        for (let i = 0; i < 12; i++) await Promise.resolve();
        expect(window.lastRenderStatus().status).toBe('pending');
        expect(window.navigateDocumentPosition({ anchor: 'quoted' })).toBe(true);

        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            heldTasks.shift()!();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await renderPromise;

        const heading = preview.querySelector<HTMLElement>('#quoted')!;
        expect(heading).not.toBeNull();
        expect(heading.closest('blockquote[data-flux-collapsed="true"]')).toBeNull();
    });

    test('W30-04: cancelling a preview reload during beforeprint preserves Find and Diagram Focus afterprint restores', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Alpha one\n\nAlpha two\n\nAlpha three\n\n```mermaid\ngraph TD\nA-->B\n```', {
            context: 'quicklook',
            documentId: 'w30-04-doc',
            documentGeneration: 'gen-1',
        });

        // 1) Visible Find match 2 of 3 across beforeprint -> cancelled reload -> afterprint.
        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'Alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await new Promise(r => setTimeout(r, 200));
        expect(preview.querySelectorAll('.search-highlight').length).toBe(3);
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container button[data-action="next"], #search-container .search-next-btn, #search-container button[title*="Next"], #search-container button[aria-label*="Next"]');
        if (nextBtn) {
            nextBtn.click();
        } else {
            input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
        }
        const activeBefore = preview.querySelector<HTMLElement>('.search-highlight-active');
        expect(activeBefore).not.toBeNull();
        expect(activeBefore?.getAttribute('data-match-index')).toBe('1');

        window.dispatchEvent(new Event('beforeprint'));
        let releaseMath!: () => void;
        const holdMath = new Promise<void>(r => { releaseMath = r; });
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await holdMath;
            return actualMathEngine.renderMathSources(...args);
        });
        const reload = window.renderMarkdown('Reloaded $x$', {
            context: 'quicklook',
            documentId: 'w30-04-doc',
            documentGeneration: 'gen-2',
        });
        for (let i = 0; i < 10; i++) await Promise.resolve();
        expect(window.cancelPendingRender('gen-2')).toEqual({ cancelled: true, committed: false });
        releaseMath();
        await reload;

        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelectorAll('.search-highlight').length).toBe(3);
        expect(preview.querySelector('.search-highlight-active')?.getAttribute('data-match-index')).toBe('1');
        window.hideSearch();

        // 2) Open Diagram Focus across beforeprint -> cancelled reload -> afterprint.
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.contains(host)).toBe(true);

        let releaseMath2!: () => void;
        const holdMath2 = new Promise<void>(r => { releaseMath2 = r; });
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await holdMath2;
            return actualMathEngine.renderMathSources(...args);
        });
        const reload2 = window.renderMarkdown('Reloaded again $y$', {
            context: 'quicklook',
            documentId: 'w30-04-doc',
            documentGeneration: 'gen-3',
        });
        for (let i = 0; i < 10; i++) await Promise.resolve();
        expect(window.cancelPendingRender('gen-3')).toEqual({ cancelled: true, committed: false });
        releaseMath2();
        await reload2;

        window.dispatchEvent(new Event('afterprint'));
        expect(isDiagramFocusOpen()).toBe(true);
        const focusStage = document.querySelector<HTMLElement>('body > section#diagram-focus .focus-stage');
        expect(focusStage?.contains(host)).toBe(true);
        closeDiagramFocus({ restoreState: false });
    });

    test('W30-05: deferred Quick Look Source refresh preserves newer setFontSize, setContentsSide, and setNativeToolbarWidth', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderSource('First source line\nSecond line', 'light', undefined, {
            context: 'quicklook',
            documentId: 'w30-05-doc',
            documentGeneration: 'gen-1',
            fontSize: 14,
            contentsSide: 'right',
            nativeToolbarWidth: 120,
        });

        const firstSourceRow = preview.querySelector<HTMLElement>('.source-diff-line')!;
        expect(firstSourceRow).not.toBeNull();
        const selRange = document.createRange();
        selRange.selectNodeContents(firstSourceRow);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(selRange);

        const deferred = window.renderSource('Updated source line\nSecond line', 'light', 'First source line\nSecond line', {
            context: 'quicklook',
            documentId: 'w30-05-doc',
            documentGeneration: 'gen-2',
            fontSize: 14,
            contentsSide: 'right',
            nativeToolbarWidth: 120,
        });
        await new Promise(r => setTimeout(r, 30));

        window.setFontSize(24);
        window.setContentsSide('left');
        window.setNativeToolbarWidth(280);

        window.getSelection()?.removeAllRanges();
        await deferred;

        expect(preview.style.getPropertyValue('--source-font-size')).toBe('24px');
        expect(document.documentElement.dataset.tocSide).toBe('left');
        // nativeToolbarWidth=280 (+12 margin = 292px) must survive instead of reverting to 120 (+12 = 132px).
        expect(document.documentElement.style.getPropertyValue('--reading-native-reserve')).toBe('292px');
    });

    test('W30-06: paired mark, insertion, and code spans between a price and formula do not steal TeX delimiters', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const md of [
            '价格为$5，==折扣==为$x$。',
            '价格为$5，++折扣++为$x$。',
            '价格为$5，使用 `rate_id` 得到$x$。',
        ]) {
            await window.renderMarkdown(md, { context: 'app', documentGeneration: 'w30-06' });
            const mathNodes = Array.from(preview.querySelectorAll('.flux-math-source'));
            expect(mathNodes.length).toBe(1);
            expect(preview.textContent).toContain('$5');
            expect(mathNodes[0].textContent).toContain('x');
            expect(mathNodes[0].textContent).not.toContain('折扣');
        }
        // Positive controls: real arithmetic equations stay math.
        for (const mathMd of ['$5 + x$', '$5 = y$']) {
            await window.renderMarkdown(mathMd, { context: 'app', documentGeneration: 'w30-06-pos' });
            expect(preview.querySelectorAll('.flux-math-source').length).toBe(1);
        }
    });

    test('W30-07: quoted /> in HTML protected tags and kbd/samp/var tags are not typeset as math', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            'Type <code title="1/>2">$x$</code> and <kbd>$a$</kbd> <samp>$b$</samp> <var>$c$</var> then $y$.',
            { context: 'app', documentGeneration: 'w30-07' }
        );
        expect(preview.querySelector('code')?.textContent).toBe('$x$');
        expect(preview.querySelector('kbd')?.textContent).toBe('$a$');
        expect(preview.querySelector('samp')?.textContent).toBe('$b$');
        expect(preview.querySelector('var')?.textContent).toBe('$c$');
        const mathNodes = Array.from(preview.querySelectorAll('.flux-math-source'));
        expect(mathNodes.length).toBe(1);
        expect(mathNodes[0].textContent).toContain('y');
    });

    test('W30-08: fully embedded data:image srcset candidates do not mark a diagram as having linked images', async () => {
        const pngData = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
        const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        svg.setAttribute('viewBox', '0 0 100 60');
        svg.setAttribute('width', '100');
        svg.setAttribute('height', '60');
        const fo = document.createElementNS('http://www.w3.org/2000/svg', 'foreignObject');
        const img = document.createElement('img');
        img.setAttribute('src', pngData);
        img.setAttribute('srcset', `${pngData} 1x, ${pngData} 2x`);
        fo.appendChild(img);
        svg.appendChild(fo);
        expect(svgHasUnembeddedLinkedImages(svg)).toBe(false);

        // Negative control: one genuinely linked candidate still marks linked=true.
        img.setAttribute('srcset', `${pngData} 1x, https://example.com/linked.png 2x`);
        expect(svgHasUnembeddedLinkedImages(svg)).toBe(true);

        // Full Mermaid host exportability check with embedded srcset.
        mermaidRenderMock.mockResolvedValueOnce({
            svg: `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><img src="embedded.png" srcset="embedded.png 1x, embedded.png 2x" /></div></foreignObject></svg>`,
        });
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            documentGeneration: 'w30-08',
            imageData: { 'embedded.png': pngData },
        });
        const host = document.querySelector<HTMLElement>('.mermaid')!;
        expect(diagramExportUnavailableReason(host)).toBeNull();
    });

    test('W30-09: blockPlainText excludes closed <details> body and includes it when open', () => {
        const quote = document.createElement('blockquote');
        quote.innerHTML = '<details><summary>More</summary>folded body<p>wrapped hidden</p></details>';
        expect(blockPlainText(quote)).toBe('More');

        const details = quote.querySelector('details')!;
        details.open = true;
        const openText = blockPlainText(quote);
        expect(openText).toContain('More');
        expect(openText).toContain('folded body');
        expect(openText).toContain('wrapped hidden');
    });

    test('W30-10: closed <details> body does not reverse Arabic RTL direction in token or DOM passes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        window.__fluxLang = 'ar';
        const md = '<details><summary>المزيد</summary>abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz</details>\n\nمرحبا';
        await window.renderMarkdown(md, { context: 'app', uiLanguage: 'ar', documentGeneration: 'w30-10' });
        expect(preview.getAttribute('dir')).toBe('rtl');
        expect(extractVisibleProseFromElement(preview)).not.toContain('abcdefghijklmnopqrstuvwxyz');

        // Open disclosure exposes the Latin body and flips direction to LTR.
        const openMd = '<details open><summary>المزيد</summary>abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz</details>\n\nمرحبا';
        await window.renderMarkdown(openMd, { context: 'app', uiLanguage: 'ar', documentGeneration: 'w30-10-open' });
        expect(preview.getAttribute('dir')).toBe('ltr');
        expect(extractVisibleProseFromElement(preview)).toContain('abcdefghijklmnopqrstuvwxyz');
    });

    test('W30-11: Back becomes enabled and works locally when native readingJourney.postMessage throws', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const postMessage = jest.fn(() => { throw new Error('bridge unavailable'); });
        Object.defineProperty(window, 'webkit', {
            value: { messageHandlers: { readingJourney: { postMessage } } },
            configurable: true,
            writable: true,
        });

        await window.renderMarkdown('# First\n\n[Go to second](#second)\n\n# Second\n\nBody', {
            context: 'app',
            documentId: 'w30-11-doc',
            documentGeneration: 'gen-1',
        });
        window.updateReadingNavigation(false, false);

        const navButtons = document.querySelectorAll<HTMLButtonElement>('#reading-navigation button');
        expect(navButtons.length).toBe(2);
        expect(navButtons[0].disabled).toBe(true);

        const link = preview.querySelector<HTMLAnchorElement>('a[href="#second"]')!;
        link.click();

        expect(postMessage).toHaveBeenCalled();
        expect(navButtons[0].disabled).toBe(false);

        // Navigating back uses the local cursor cleanly and enables Forward.
        navButtons[0].click();
        expect(navButtons[0].disabled).toBe(true);
        expect(navButtons[1].disabled).toBe(false);
    });

    test('W30-12: inserting a distinct image-only heading above a saved image-only heading preserves reading target', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# ![Setup](setup.png)\n\nSetup body', {
            context: 'app',
            documentId: 'w30-12-doc',
            documentGeneration: 'gen-1',
        });
        const setupHeading = preview.querySelector<HTMLElement>('h1')!;
        expect(setupHeading.id).toBe('section');
        const saved = captureReadingState();
        expect(saved.id).toBe('section');

        // Insert a different image-only heading above Setup so Setup shifts to #section-1.
        await window.renderMarkdown('# ![Intro](intro.png)\n\nIntro body\n\n# ![Setup](setup.png)\n\nSetup body', {
            context: 'app',
            documentId: 'w30-12-doc',
            documentGeneration: 'gen-2',
        });
        const headings = Array.from(preview.querySelectorAll<HTMLElement>('h1'));
        expect(headings.length).toBe(2);
        let yOffset = 0;
        headings.forEach(h => {
            const top = yOffset;
            yOffset += 400;
            h.getBoundingClientRect = () => ({
                top, bottom: top + 30, left: 0, right: 200, width: 200, height: 30, x: 0, y: top, toJSON: () => ({}),
            });
        });
        const scrollBySpy = jest.spyOn(window, 'scrollBy').mockImplementation(() => {});
        restoreReadingState(saved);
        await new Promise(r => setTimeout(r, 60));
        // Should restore to Setup (top=400), NOT Intro (top=0)!
        const targetCall = scrollBySpy.mock.calls.find(call => {
            const arg = call[0] as ScrollToOptions | number;
            const y = typeof arg === 'number' ? Number(call[1]) : Number(arg?.top);
            return y >= 300;
        });
        expect(targetCall).toBeDefined();
    });

    test('W30-13: resetDocumentSurface clears previous Quick Look Follow state while allowing a new toggle after reset', async () => {
        await window.renderMarkdown('Doc A', {
            context: 'quicklook',
            documentId: 'doc-a',
            documentGeneration: 'gen-a',
            followFile: true,
        });
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().active).toBe(true);

        window.resetDocumentSurface();
        expect(window.quickLookFollowStatus().active).toBe(false);

        await window.renderMarkdown('Doc B', {
            context: 'quicklook',
            documentId: 'doc-b',
            documentGeneration: 'gen-b',
            followFile: true,
        });
        expect(window.quickLookFollowStatus().active).toBe(false);

        // Toggle arriving AFTER reset and BEFORE Doc C still activates on Doc C.
        window.resetDocumentSurface();
        window.setQuickLookFollow(true);
        await window.renderMarkdown('Doc C', {
            context: 'quicklook',
            documentId: 'doc-c',
            documentGeneration: 'gen-c',
            followFile: true,
        });
        expect(window.quickLookFollowStatus().active).toBe(true);
    });

    test('W30-14: Mermaid/Vega/GraphViz module load failures display localized titles and next steps in all 6 languages and clear on retry', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidInitMock.mockImplementationOnce(() => { throw new Error('init fail'); });
        failVegaLoad = true;
        failGraphvizLoad = true;

        await window.renderMarkdown(
            '```mermaid\ngraph TD\nA-->B\n```\n\n```vega\n{"$schema":"v"}\n```\n\n```dot\ndigraph { a -> b }\n```',
            { context: 'app', theme: 'dark', uiLanguage: 'en', documentGeneration: 'w30-14' }
        );
        await new Promise(r => setTimeout(r, 20));

        const notices = Array.from(preview.querySelectorAll<HTMLElement>('.error-feedback-module-notice'));
        expect(notices.length).toBe(3);
        const titles = notices.map(n => n.querySelector('.error-feedback-module-title')?.textContent || '');
        expect(titles.some(t => /Mermaid/i.test(t))).toBe(true);
        expect(titles.some(t => /Vega/i.test(t))).toBe(true);
        expect(titles.some(t => /GraphViz/i.test(t))).toBe(true);
        for (const notice of notices) {
            expect(notice.querySelector('.error-feedback-module-guidance')?.textContent?.trim().length).toBeGreaterThan(10);
        }

        // Verify all 6 languages render localized non-empty titles and guidance.
        for (const lang of ['zh', 'de', 'fr', 'es', 'ar', 'en'] as const) {
            mermaidInitMock.mockImplementationOnce(() => { throw new Error('init fail'); });
            await window.renderMarkdown(
                '```mermaid\ngraph TD\nA-->B\n```\n\n```vega\n{"$schema":"v"}\n```\n\n```dot\ndigraph { a -> b }\n```',
                { context: 'app', theme: 'dark', uiLanguage: lang, documentGeneration: `w30-14-${lang}` }
            );
            await new Promise(r => setTimeout(r, 15));
            const updatedTitles = Array.from(preview.querySelectorAll<HTMLElement>('.error-feedback-module-title'))
                .map(el => el.textContent?.trim() || '');
            const updatedGuidance = Array.from(preview.querySelectorAll<HTMLElement>('.error-feedback-module-guidance'))
                .map(el => el.textContent?.trim() || '');
            expect(updatedTitles.length).toBe(3);
            expect(updatedTitles.every(t => t.length > 0)).toBe(true);
            expect(updatedGuidance.every(g => g.length > 10)).toBe(true);
        }

        // Successful Mermaid retry via theme switch clears its module-unavailable notice.
        mermaidInitMock.mockReset();
        window.updateTheme('light');
        await new Promise(r => setTimeout(r, 20));
        const mermaidHost = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(mermaidHost.closest('.error-feedback-region')).toBeNull();
    });

    test('W30-15: standalone SVG serialization unwraps owned Find spans inside foreignObject XHTML labels', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockResolvedValueOnce({
            svg: '<svg xmlns="http://www.w3.org/2000/svg" width="160" height="60" viewBox="0 0 160 60"><foreignObject width="160" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="author-label">Alpha label</span></div></foreignObject></svg>',
        });
        await window.renderMarkdown('```mermaid\ngraph TD\nA["Alpha label"]\n```', {
            context: 'app',
            documentGeneration: 'w30-15',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const engine = new SearchEngine();
        const matches = engine.search('Alpha', { caseSensitive: false, wholeWord: false, useRegex: false });
        expect(matches).toBeGreaterThan(0);
        const ownedHighlight = host.querySelector('span.search-highlight[data-match-index]');
        expect(ownedHighlight).not.toBeNull();

        const serialized = diagramSVG(host);
        expect(serialized).not.toContain('data-match-index');
        expect(serialized).not.toContain('search-highlight');
        expect(serialized).toContain('author-label');
        expect(serialized).toContain('Alpha label');
        // Live DOM highlight remains untouched.
        expect(host.querySelector('span.search-highlight[data-match-index]')).not.toBeNull();
        engine.clear();
    });

    test('W30-16: acceptance.html keeps rendered # Export Preview and # Close Export Preview headings intact', async () => {
        const html = readFileSync(resolve(__dirname, '../acceptance.html'), 'utf8');
        const scriptMatch = /<script type="module">([\s\S]*?)<\/script>/.exec(html);
        const bodyMatch = /<body>([\s\S]*?)<script/.exec(html);
        expect(scriptMatch).not.toBeNull();
        expect(bodyMatch).not.toBeNull();
        document.body.innerHTML = bodyMatch![1];

        let gen = 0;
        const stubWindow = {
            lastRenderStatus: () => ({ status: 'completed', generation: gen }),
            renderMarkdown: jest.fn(async () => {
                gen++;
                const preview = document.getElementById('markdown-preview')!;
                preview.innerHTML = '<h1 id="export-preview">Export Preview</h1><h2 id="close-export-preview">Close Export Preview</h2>';
            }),
            navigateDocumentPosition: jest.fn(() => true),
            prepareExport: jest.fn(async () => ({ status: 'ready' })),
            exportHTMLPackage: jest.fn(async () => ({ status: 'ok', html: '<p>exported-doc</p>', slots: [] })),
        };
        const runnable = scriptMatch![1].replace(/import\s+['"][^'"]+['"];?/, '');
        new Function('window', 'document', runnable)(stubWindow, document);
        await new Promise(r => setTimeout(r, 0));

        const previewDiv = document.getElementById('markdown-preview')!;
        expect(previewDiv.querySelector('h1#export-preview')).not.toBeNull();
        expect(previewDiv.querySelector('h2#close-export-preview')).not.toBeNull();

        // Click Export: creates a real <iframe> and <button>, without touching the headings!
        const exportBtn = document.getElementById('export') as HTMLButtonElement;
        await (exportBtn.onclick as unknown as () => Promise<void>)();
        const iframe = document.querySelector<HTMLIFrameElement>('body > iframe#export-preview');
        const closeBtn = document.querySelector<HTMLButtonElement>('body > button#close-export-preview');
        expect(iframe).not.toBeNull();
        expect(iframe!.srcdoc).toBe('<p>exported-doc</p>');
        expect(closeBtn).not.toBeNull();

        // Close and Navigate remove ONLY the harness iframe/button, preserving both document headings!
        closeBtn!.click();
        expect(document.querySelector('body > iframe#export-preview')).toBeNull();
        expect(previewDiv.querySelector('h1#export-preview')).not.toBeNull();
        expect(previewDiv.querySelector('h2#close-export-preview')).not.toBeNull();

        await (exportBtn.onclick as unknown as () => Promise<void>)();
        (document.getElementById('navigate') as HTMLButtonElement).click();
        expect(document.querySelector('body > iframe#export-preview')).toBeNull();
        expect(previewDiv.querySelector('h1#export-preview')).not.toBeNull();
        expect(previewDiv.querySelector('h2#close-export-preview')).not.toBeNull();
    });
});
