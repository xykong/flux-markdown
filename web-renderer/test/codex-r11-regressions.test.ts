jest.mock('mermaid', () => ({
    __esModule: true,
    default: { initialize: jest.fn(), render: jest.fn() },
    initialize: jest.fn(),
    render: jest.fn(),
}));
import fs from 'fs';
import path from 'path';
import MarkdownIt from 'markdown-it';
import { TextEncoder } from 'util';
if (typeof (globalThis as Record<string, unknown>).TextEncoder === 'undefined') {
    (globalThis as Record<string, unknown>).TextEncoder = TextEncoder;
}
if (typeof Range !== 'undefined' && typeof Range.prototype.getClientRects !== 'function') {
    Range.prototype.getClientRects = (() => [{ top: 10, bottom: 26, left: 10, right: 120, width: 110, height: 16 }]) as unknown as typeof Range.prototype.getClientRects;
}

import { getRetainedDiagramRefreshOptionsForTesting } from '../src/index';
import { installMathSyntax } from '../src/math-syntax';
import { installMathLayout } from '../src/math-layout';
import { rememberMathSource } from '../src/math-source-store';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { selectedContent } from '../src/selection-content';
import { setVegaRenderTimeoutForTesting } from '../src/diagram-engines';
import { feedbackGeneration, pendingFeedbackGeneration } from '../src/error-feedback';
import { isHeadingVisible } from '../src/reading-controls';
import { jumpToReadingTarget } from '../src/reading-state';

const mermaidMock = jest.requireMock('mermaid') as {
    default: { initialize: jest.Mock; render: jest.Mock };
    initialize?: jest.Mock;
    render?: jest.Mock;
};

function mountShell(): HTMLElement {
    document.body.innerHTML = [
        '<div id="reading-controls"><div id="reading-toolbar">',
        '<div id="reading-status"></div>',
        '<div id="toc-button-container" hidden></div>',
        '<div id="collapse-btn-container" hidden></div>',
        '</div></div>',
        '<div id="search-container"></div>',
        '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>',
        '<div id="link-status-bar"></div>',
    ].join('');
    return document.getElementById('markdown-preview')!;
}

describe('Round 11 web-renderer regressions (W11-01..W11-21)', () => {
    beforeEach(() => {
        window.setQuickLookFollow(false);
        window.resetDocumentSurface();
        mountShell();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        window.__fluxLang = 'en';
        setVegaRenderTimeoutForTesting(15000);
        resetReadingGeometryProbeForTesting();
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
                readingToolsLayout: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                domCommitted: { postMessage: jest.fn() },
            },
        };
        const m = mermaidMock.default ?? mermaidMock;
        m.initialize.mockReset();
        m.render.mockReset();
        m.render.mockImplementation(async () => ({ svg: '<svg viewBox="0 0 120 40"><text>Node</text></svg>' }));
    });

    afterEach(() => {
        window.getSelection()?.removeAllRanges();
        setVegaRenderTimeoutForTesting(15000);
        jest.restoreAllMocks();
    });

    test('W11-02: failed link notice captures numeric link incident at failure time, supports Review, and shows fallback when bridge fails', async () => {
        await window.renderMarkdown('[Docs](https://example.com)', {
            context: 'app',
            documentGeneration: 'gen-w11-02',
        });
        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };
        window.webkit!.messageHandlers!.linkClicked = { postMessage: () => { throw new Error('bridge dead'); } };

        document.querySelector<HTMLAnchorElement>('#markdown-preview a')!.click();
        expect(feedbackPost).toHaveBeenCalledTimes(1);
        const rec = feedbackPost.mock.calls[0][0];
        expect(rec.action).toBe('record');
        expect(rec.kind).toBe('link');
        expect(rec.generation).toBe('gen-w11-02');
        expect(/^\d+$/.test(rec.id)).toBe(true);

        const notice = document.getElementById('flux-link-open-failure-notice')!;
        notice.querySelector<HTMLButtonElement>('.link-open-failure-inspect')!.click();
        expect(feedbackPost).toHaveBeenCalledTimes(2);
        expect(feedbackPost.mock.calls[1][0]).toMatchObject({ action: 'inspect', kind: 'link', id: rec.id, generation: 'gen-w11-02' });

        // Throwing feedback bridge displays an actionable fallback with retry + selectable safe summary (no Help menu instruction, W12-08).
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: () => { throw new Error('feedback down'); } };
        notice.querySelector<HTMLButtonElement>('.link-open-failure-report')!.click();
        const fallback = notice.querySelector('.error-feedback-fallback')!;
        expect(fallback).not.toBeNull();
        expect(fallback.querySelector('.error-feedback-fallback-retry')).not.toBeNull();
        expect(fallback.querySelector('.error-feedback-fallback-copy')).not.toBeNull();
        const summary = fallback.querySelector<HTMLTextAreaElement>('.error-feedback-fallback-summary')!;
        expect(summary.value).toContain(`Incident ID: ${rec.id}`);
        expect(summary.value).toContain('Component: link');
        expect(fallback.textContent).not.toContain('Help');
    });

    test('W11-03: app same-document reload retains generation A feedback until DOM commit, while switching files invalidates immediately', async () => {
        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };

        // Render doc A with a Mermaid syntax error so generation A has live feedback controls.
        const m = mermaidMock.default ?? mermaidMock;
        m.render.mockRejectedValueOnce(new Error('bad mermaid syntax'));
        await window.renderMarkdown('```mermaid\nbad\n```', {
            context: 'app',
            documentId: 'file-a',
            documentGeneration: 'gen-A',
        });
        await new Promise(r => setTimeout(r, 10));
        expect(feedbackGeneration()).toBe('gen-A');
        const reportBtnA = document.querySelector<HTMLButtonElement>('.error-feedback-trigger');
        expect(reportBtnA).not.toBeNull();

        // Hold math-engine import while reloading the SAME file as gen-B.
        const mathEngine = await import('../src/math-engine');
        let releaseMath!: () => void;
        let mathStarted!: () => void;
        const mathStartedPromise = new Promise<void>(r => { mathStarted = r; });
        const origRenderMath = mathEngine.renderMathSources;
        const spy = jest.spyOn(mathEngine, 'renderMathSources').mockImplementation(async (...args) => {
            mathStarted();
            await new Promise<void>(r => { releaseMath = r; });
            return origRenderMath(...args);
        });

        try {
            window.setFeedbackGeneration('gen-B', { sameDocument: true });
            const reloadPromise = window.renderMarkdown('$$x=1$$\n\n```mermaid\nbad2\n```', {
                context: 'app',
                documentId: 'file-a',
                documentGeneration: 'gen-B',
            });
            await mathStartedPromise;

            // Before DOM commit: active generation MUST still be gen-A and gen-B stays pending!
            expect(feedbackGeneration()).toBe('gen-A');
            expect(pendingFeedbackGeneration()).toBe('gen-B');
            feedbackPost.mockClear();
            reportBtnA!.click();
            expect(feedbackPost.mock.calls.some(c => c[0]?.action === 'report' && c[0]?.generation === 'gen-A')).toBe(true);

            // Release math so DOM commits under gen-B.
            m.render.mockRejectedValueOnce(new Error('bad mermaid syntax 2'));
            releaseMath();
            await reloadPromise;
            await new Promise(r => setTimeout(r, 10));

            expect(feedbackGeneration()).toBe('gen-B');
            expect(pendingFeedbackGeneration()).toBeNull();
            const reportBtnB = document.querySelector<HTMLButtonElement>('.error-feedback-trigger');
            expect(reportBtnB).not.toBeNull();
            feedbackPost.mockClear();
            reportBtnB!.click();
            expect(feedbackPost.mock.calls.some(c => c[0]?.action === 'report' && c[0]?.generation === 'gen-B')).toBe(true);

            // Switching to a DIFFERENT file (`sameDocument: false`) MUST invalidate gen-B immediately before commit!
            const mathStarted2 = new Promise<void>(r => { mathStarted = r; });
            window.setFeedbackGeneration('gen-C', { sameDocument: false });
            const switchPromise = window.renderMarkdown('$$y=2$$', {
                context: 'app',
                documentId: 'file-b',
                documentGeneration: 'gen-C',
            });
            await mathStarted2;
            expect(feedbackGeneration()).toBe('');
            expect(document.querySelector('.error-feedback-trigger')).toBeNull();
            releaseMath();
            await switchPromise;
            expect(feedbackGeneration()).toBe('gen-C');
        } finally {
            spy.mockRestore();
        }
    });

    test('W11-04: plain-text copy on mixed <pre> copies only selected span and never leaks hidden text via snapshot', async () => {
        await window.renderMarkdown(
            '<pre>Run <code>hello</code> and <code>world</code>.</pre>\n\n<pre><code>visible<span style="visibility:hidden">secret</span></code></pre>',
            { context: 'app', showCopyButtons: true }
        );
        const preview = document.getElementById('markdown-preview')!;
        const pres = preview.querySelectorAll('pre');

        // Partial selection of `hello` inside mixed <pre> must copy ONLY `hello`.
        const firstCode = pres[0].querySelector('code')!;
        const partial = document.createRange();
        partial.selectNodeContents(firstCode);
        expect(selectedContent(preview, partial, 'plain')).toBe('hello');

        // Full selection of mixed <pre> copies the entire preformatted text.
        const full = document.createRange();
        full.selectNodeContents(pres[0]);
        expect(selectedContent(preview, full, 'plain')).toBe('Run hello and world.');

        // Full visible selection of <pre> containing visibility:hidden text must NOT leak hidden text from snapshot.
        const hiddenPreRange = document.createRange();
        hiddenPreRange.selectNodeContents(pres[1]);
        expect(selectedContent(preview, hiddenPreRange, 'plain')).toBe('visible');
    });

    test('W11-05: recovered Mermaid diagram clears module-load failure, retires feedback, initializes zoom controls, and passes prepareExport', async () => {
        const m = mermaidMock.default ?? mermaidMock;
        // Render dark first (differs from prior default theme) so `mermaid.initialize` runs and throws!
        m.initialize.mockImplementationOnce(() => { throw new Error('transient mermaid init failure'); });

        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            theme: 'dark',
            documentGeneration: 'gen-w11-05',
        });
        await new Promise(r => setTimeout(r, 10));

        const preview = document.getElementById('markdown-preview')!;
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(host.classList.contains('mermaid-error')).toBe(true);
        expect(host.classList.contains('module-load-error')).toBe(true);
        expect(host.closest('.error-feedback-region')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'mermaid' });

        // Theme switch succeeds on retry!
        m.initialize.mockReset();
        m.render.mockResolvedValueOnce({ svg: '<svg viewBox="0 0 200 80"><text>Recovered</text></svg>' });
        window.updateTheme('light');
        await new Promise(r => setTimeout(r, 20));

        expect(host.classList.contains('mermaid-error')).toBe(false);
        expect(host.classList.contains('module-load-error')).toBe(false);
        expect(host.closest('.error-feedback-region')).toBeNull();
        expect(host.querySelector('.mermaid-viewport svg')).not.toBeNull();
        expect(host.querySelector('.mermaid-tools')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('W11-06: superseded Typst jobs are skipped on dequeue without entering the WASM compiler', async () => {
        const calls: string[] = [];
        let releaseA!: (svg: string) => void;
        let aStarted!: () => void;
        const aStartedPromise = new Promise<void>(r => { aStarted = r; });

        await jest.isolateModulesAsync(async () => {
            jest.doMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs', () => ({
                TypstSnippet: class {
                    static disableDefaultFontAssets() { return {}; }
                    static preloadFonts() { return {}; }
                    use() {}
                    setCompilerInitOptions() {}
                    setRendererInitOptions() {}
                    svg({ mainContent }: { mainContent: string }) {
                        calls.push(mainContent);
                        if (mainContent.includes('JOB_A')) {
                            aStarted();
                            return new Promise<string>(r => { releaseA = r; });
                        }
                        return Promise.resolve('<svg width="22"><path/></svg>');
                    }
                },
            }));

            try {
                const { renderTypstViaNative } = await import('../src/typst-renderer');
                let currentJob = 'A';
                const pA = renderTypstViaNative('JOB_A', () => currentJob === 'A');
                await aStartedPromise;
                // Enqueue B, then supersede B with C before A resolves.
                currentJob = 'B';
                const pB = renderTypstViaNative('JOB_B', () => currentJob === 'B');
                currentJob = 'C';
                const pC = renderTypstViaNative('JOB_C', () => currentJob === 'C');

                releaseA('<svg width="22"><path/></svg>');
                const [resA, resB, resC] = await Promise.all([pA, pB, pC]);
                expect(resA).toBe('');
                expect(resB).toBe('');
                expect(resC).toContain('typst-native');
                // Compiler MUST only have been invoked for A and C — NEVER B!
                expect(calls).toHaveLength(2);
                expect(calls[0]).toContain('JOB_A');
                expect(calls[1]).toContain('JOB_C');
            } finally {
                jest.dontMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs');
            }
        });
    });

    test('W11-07: stalled Vega render finalizes once immediately on supersession and late result never mutates new DOM', async () => {
        const vegaMod = await import('vega');
        const viewMock = vegaMod.View as unknown as jest.Mock;
        const origImpl = viewMock.getMockImplementation();
        let resolveStalled!: (svg: string) => void;
        let stalledStarted!: () => void;
        const stalledStartedPromise = new Promise<void>(r => { stalledStarted = r; });
        const stalledFinalize = jest.fn();
        let callIdx = 0;

        viewMock.mockImplementation(() => {
            callIdx++;
            if (callIdx === 1) {
                return {
                    toSVG: () => {
                        stalledStarted();
                        return new Promise<string>(r => { resolveStalled = r; });
                    },
                    finalize: stalledFinalize,
                };
            }
            return {
                toSVG: () => Promise.resolve('<svg id="fresh-vega"><rect/></svg>'),
                finalize: jest.fn(),
            };
        });

        try {
            const p1 = window.renderMarkdown('```vega\n{"width":10,"height":10,"marks":[]}\n```', {
                context: 'app',
                documentId: 'vega-doc-1',
            });
            await stalledStartedPromise;
            expect(stalledFinalize).toHaveBeenCalledTimes(0);

            // Supersede WITHOUT resolving the stalled Vega view!
            const p2 = window.renderMarkdown('# Fresh Doc\n\n```vega\n{"width":20,"height":20,"marks":[]}\n```', {
                context: 'app',
                documentId: 'vega-doc-2',
            });
            await Promise.all([p1, p2]);
            // Old view MUST have been finalized exactly once on supersession!
            expect(stalledFinalize).toHaveBeenCalledTimes(1);

            // Deliver late SVG from the old stalled view -> new DOM stays untouched and finalize count stays 1!
            resolveStalled('<svg id="stale-vega"><rect/></svg>');
            await new Promise(r => setTimeout(r, 20));
            expect(stalledFinalize).toHaveBeenCalledTimes(1);
            expect(document.getElementById('stale-vega')).toBeNull();
            expect(document.getElementById('fresh-vega')).not.toBeNull();
        } finally {
            if (origImpl) viewMock.mockImplementation(origImpl);
            else viewMock.mockReset();
        }
    });

    test('W11-08: Quick Look theme refresh waits for active SVG selection and pending copy receipt, and second switch supersedes stale batch', async () => {
        const m = mermaidMock.default ?? mermaidMock;
        m.render
            .mockResolvedValueOnce({ svg: '<svg id="ql-light" viewBox="0 0 100 40"><text id="ql-label">DiagramLabel</text></svg>' })
            .mockResolvedValueOnce({ svg: '<svg id="ql-dark" viewBox="0 0 100 40"><text>DarkLabel</text></svg>' })
            .mockResolvedValueOnce({ svg: '<svg id="ql-light-2" viewBox="0 0 100 40"><text>Light2Label</text></svg>' });

        const copyPosts: Array<{ id: string; generation: string; text: string }> = [];
        window.webkit!.messageHandlers!.selectionCopy = { postMessage: (msg: { id: string; generation: string; text: string }) => copyPosts.push(msg) };

        await window.renderMarkdown('```mermaid\ngraph TD\nA[DiagramLabel]\n```', {
            context: 'quicklook',
            theme: 'light',
            selectionCopy: true,
            documentGeneration: 'gen-w11-08',
        });

        const preview = document.getElementById('markdown-preview')!;
        const labelNode = preview.querySelector('#ql-label')!;
        const range = document.createRange();
        range.selectNodeContents(labelNode);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        // Start copying while selected (Markdown copy of selected Mermaid diagram).
        window.copyQuickLookSelection?.('markdown');
        expect(copyPosts).toHaveLength(1);

        // Toggle theme while selection & pending copy are active -> DOM MUST NOT swap yet!
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 80));
        expect(preview.querySelector('#ql-light')).not.toBeNull();
        expect(preview.querySelector('#ql-dark')).toBeNull();

        // Deliver native copy receipt -> succeeds because selection survived!
        window.blockCopyResult(copyPosts[0].id, copyPosts[0].generation, true);
        await Promise.resolve();
        await Promise.resolve();
        expect(preview.querySelector<HTMLElement>('.selection-copy-tools')?.dataset.copyState).toBe('success');

        // Issue a second theme switch before clearing selection -> dark batch becomes stale, light-2 commits after deselect!
        window.updateTheme('light');
        await new Promise(r => setTimeout(r, 40));
        expect(preview.querySelector('#ql-light')).not.toBeNull();

        sel.removeAllRanges();
        await new Promise(r => setTimeout(r, 100));
        expect(preview.querySelector('#ql-dark')).toBeNull();
        expect(preview.querySelector('#ql-light-2')).not.toBeNull();
    });

    test('W11-09: TeX comments inside display math ignore commented closers while honoring escaped percent signs', () => {
        const parse = (src: string) => {
            const md = new MarkdownIt({ html: true });
            const math = installMathSyntax(md);
            md.render(src);
            return math;
        };

        const bracketSrc = '\\[\nx + y % literal \\]\n= z\n\\]';
        const bracketMath = parse(bracketSrc);
        expect(bracketMath).toHaveLength(1);
        expect(bracketMath[0].firstLine).toBe(1);
        expect(bracketMath[0].lastLine).toBe(4);
        expect(bracketMath[0].payload).toContain('= z');
        expect(bracketMath[0].raw).toBe(bracketSrc);

        const dollarSrc = '$$\nx + y % literal $$\n= z\n$$';
        const dollarMath = parse(dollarSrc);
        expect(dollarMath).toHaveLength(1);
        expect(dollarMath[0].firstLine).toBe(1);
        expect(dollarMath[0].lastLine).toBe(4);
        expect(dollarMath[0].payload).toContain('= z');
        expect(dollarMath[0].raw).toBe(dollarSrc);

        // Escaped `\%` is NOT a TeX comment so trailing `\]` / `$$` MUST close normally.
        const escapedBracket = parse('\\[\n50\\% \\]');
        expect(escapedBracket).toHaveLength(1);
        expect(escapedBracket[0].payload.trim()).toBe('50\\%');

        const escapedDollar = parse('$$50\\%$$');
        expect(escapedDollar).toHaveLength(1);
        expect(escapedDollar[0].payload).toBe('50\\%');
    });

    test('W11-10: inline math overflow normalizes visual SVG rect by zoom across both modern and legacy WebKit geometry', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<p><span class="flux-math-source"><svg></svg></span></p>';
        const p = preview.querySelector('p')!;
        const span = preview.querySelector<HTMLElement>('span.flux-math-source')!;
        const svg = preview.querySelector<SVGSVGElement>('svg')!;
        rememberMathSource(span, '$x$');
        Object.defineProperty(p, 'clientWidth', { configurable: true, value: 500 });

        // Modern WebKit path: SVG rect is visually scaled (`unscaled * zoom`).
        let unscaledWidth = 750;
        let modernZoom = 0.5;
        document.documentElement.style.setProperty('--zoom-scale', String(modernZoom));
        svg.getBoundingClientRect = () => ({ width: unscaledWidth * modernZoom, height: 20, top: 0, left: 0, right: unscaledWidth * modernZoom, bottom: 20, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);

        const dispose = installMathLayout(preview);
        try {
            // 750px formula in 500px column at 50% zoom -> MUST overflow!
            expect(span.classList.contains('math-inline-overflow')).toBe(true);
            expect(span.getAttribute('tabindex')).toBe('0');

            // 300px formula in 500px column at 200% zoom -> MUST NOT overflow!
            unscaledWidth = 300;
            modernZoom = 2.0;
            document.documentElement.style.setProperty('--zoom-scale', String(modernZoom));
            window.dispatchEvent(new CustomEvent('readingZoomChanged', { detail: modernZoom }));
            expect(span.classList.contains('math-inline-overflow')).toBe(false);
            expect(span.hasAttribute('tabindex')).toBe(false);
        } finally {
            dispose();
            document.documentElement.style.removeProperty('--zoom-scale');
        }

        // Legacy WebKit path (`legacyElements = true`): `getBoundingClientRect` returns UNSCALED width,
        // `readingRect` multiplies by zoom, and `math-layout` divides back by zoom.
        resetReadingGeometryProbeForTesting();
        const origSpanRect = HTMLElement.prototype.getBoundingClientRect;
        HTMLElement.prototype.getBoundingClientRect = function () {
            if (this.tagName === 'SPAN' && this.textContent === 'MMMM') {
                // Return unscaled 40px even at zoom=2 so `measureClientRects` detects legacyElements=true.
                return { width: 40, height: 16, top: 0, left: 0, right: 40, bottom: 16, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
            }
            return origSpanRect.call(this);
        };
        try {
            document.documentElement.style.setProperty('--zoom-scale', '0.5');
            svg.getBoundingClientRect = () => ({ width: 750, height: 20, top: 0, left: 0, right: 750, bottom: 20, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
            const disposeLegacy = installMathLayout(preview);
            expect(span.classList.contains('math-inline-overflow')).toBe(true);

            document.documentElement.style.setProperty('--zoom-scale', '2');
            svg.getBoundingClientRect = () => ({ width: 300, height: 20, top: 0, left: 0, right: 300, bottom: 20, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
            window.dispatchEvent(new CustomEvent('readingZoomChanged', { detail: 2 }));
            expect(span.classList.contains('math-inline-overflow')).toBe(false);
            disposeLegacy();
        } finally {
            HTMLElement.prototype.getBoundingClientRect = origSpanRect;
            document.documentElement.style.removeProperty('--zoom-scale');
            resetReadingGeometryProbeForTesting();
        }
    });

    test('W11-12: TOC visibility and navigation reject visibility:hidden headings while allowing explicitly visible descendants', async () => {
        Object.defineProperty(window, 'innerWidth', { configurable: true, value: 700 });
        await window.renderMarkdown(
            '# Top\n\n<div style="visibility:hidden">\n\n## Hidden Heading\n\n<div style="visibility:visible">\n\n### Restored Heading\n\n</div>\n</div>',
            { context: 'app' }
        );
        const preview = document.getElementById('markdown-preview')!;
        const hiddenH2 = preview.querySelector<HTMLElement>('#hidden-heading')!;
        const restoredH3 = preview.querySelector<HTMLElement>('#restored-heading')!;
        hiddenH2.scrollIntoView = jest.fn();
        restoredH3.scrollIntoView = jest.fn();

        expect(isHeadingVisible(hiddenH2, preview, false)).toBe(false);
        expect(isHeadingVisible(restoredH3, preview, false)).toBe(true);
        expect(jumpToReadingTarget(hiddenH2)).toBe(false);
        expect(jumpToReadingTarget(restoredH3)).toBe(true);

        // R44 F-08: permanently visibility:hidden heading is excluded from Contents, while its
        // visibility:visible descendant remains listed and closes the narrow TOC on jump.
        document.querySelector<HTMLButtonElement>('.toc-toggle')!.click();
        expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(false);
        expect(document.querySelector<HTMLAnchorElement>('.toc-link[href="#hidden-heading"]')).toBeNull();
        // If a listed heading becomes visibility:hidden before click, narrow TOC stays open.
        restoredH3.style.visibility = 'hidden';
        document.querySelector<HTMLAnchorElement>('.toc-link[href="#restored-heading"]')!.click();
        expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(false);
        restoredH3.style.visibility = 'visible';
        document.querySelector<HTMLAnchorElement>('.toc-link[href="#restored-heading"]')!.click();
        expect(document.querySelector<HTMLElement>('.toc-nav')!.hidden).toBe(true);
    });

    test('W11-13: dual SVG href and xlink:href attributes are normalized with no unpackaged file:// leak in export', async () => {
        await window.renderMarkdown(
            '<svg xmlns:xlink="http://www.w3.org/1999/xlink"><image href="./art.png" xlink:href="file:///Users/alice/Figures/art.png"/></svg>',
            { context: 'app', baseUrl: '/docs', renderVersion: 1 }
        );
        const liveImg = document.querySelector('#markdown-preview svg image')!;
        expect(liveImg.getAttribute('href')).toContain('local-md://');
        expect(liveImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href')).toBeNull();
        expect(liveImg.getAttribute('xlink:href')).toBeNull();

        // WR-16: Synchronous exportHTML rejects unembedded relative/local SVG `<image>` URLs that
        // its standalone CSP (`img-src data: https: http:;`) would block from disk; exportHTMLPackage
        // tokenizes the normalized `href` cleanly without leaking `file://`.
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).not.toContain('file:///Users/alice');
        expect(pkg.slots).toHaveLength(1);
        expect(pkg.slots[0].attribute).toBe('href');
    });

    test('W11-14: render option cache omits prevContent, skips image maps without diagrams, and clears on reset, source mode, and failure', async () => {
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            baseUrl: '/docs',
            prevContent: 'HUGE_PREV_CONTENT',
            imageData: { 'a.png': 'data:image/png;base64,AA==' },
        });
        const withDiagram = getRetainedDiagramRefreshOptionsForTesting();
        expect('prevContent' in withDiagram).toBe(false);
        expect(withDiagram.baseUrl).toBe('/docs');
        expect(withDiagram.imageData?.['a.png']).toBe('data:image/png;base64,AA==');

        // Reset releases cache immediately without rendering another document.
        window.resetDocumentSurface();
        expect(getRetainedDiagramRefreshOptionsForTesting()).toEqual({});

        // Diagram-free preview never retains imageData maps.
        await window.renderMarkdown('# Plain text', {
            context: 'app',
            baseUrl: '/docs',
            imageData: { 'b.png': 'data:image/png;base64,BB==' },
        });
        expect(getRetainedDiagramRefreshOptionsForTesting().imageData).toBeUndefined();

        // Source mode clears cache completely.
        window.renderSource('# Plain text', 'light', undefined, { context: 'app', baseUrl: '/docs' });
        expect(getRetainedDiagramRefreshOptionsForTesting()).toEqual({});
    });

    test('W11-15: TSV preview and source never inherit Markdown line-number gutter attributes', async () => {
        const tsv = 'A\tB\n1\t2';

        // 1. Fresh TSV
        await window.renderMarkdown(tsv, { context: 'app', format: 'tsv', showLineNumbers: false });
        const freshLineNums = document.documentElement.getAttribute('data-line-numbers');
        const freshExport = window.exportHTML();
        expect(freshLineNums).toBe('false');

        // 2. Markdown with line numbers -> TSV
        await window.renderMarkdown('# Heading\n\nBody', { context: 'app', showLineNumbers: true, sourceLineStartUnknown: true });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('true');
        expect(document.documentElement.getAttribute('data-line-numbers-relative')).toBe('true');
        await window.renderMarkdown(tsv, { context: 'app', format: 'tsv', showLineNumbers: false });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
        expect(document.documentElement.getAttribute('data-line-numbers-relative')).toBe('false');
        expect(window.exportHTML()).toBe(freshExport);

        // 3. Markdown source with line numbers -> TSV preview & TSV source
        window.renderSource('# Heading', 'light', undefined, { context: 'app', showLineNumbers: true });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('true');
        window.renderSource(tsv, 'light', undefined, { context: 'app', format: 'tsv', showLineNumbers: true });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
        await window.renderMarkdown(tsv, { context: 'app', format: 'tsv', showLineNumbers: false });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
        expect(window.exportHTML()).toBe(freshExport);
    });

    test('W11-16, W11-20, W11-21: print stylesheet hides link-failure notice, acceptance harness checks lastRenderStatus, and playground points to acceptance.html', () => {
        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).toContain('body > #flux-link-open-failure-notice');

        const acceptanceHtml = fs.readFileSync(path.resolve(__dirname, '../acceptance.html'), 'utf8');
        expect(acceptanceHtml).toContain('window.lastRenderStatus()');
        expect(acceptanceHtml).toContain("snap.status==='completed'");
        expect(acceptanceHtml).toContain('Render failed');
        expect(acceptanceHtml).toContain('Export failed');

        const pkg = JSON.parse(fs.readFileSync(path.resolve(__dirname, '../package.json'), 'utf8'));
        expect(pkg.scripts.playground).toContain('/acceptance.html');
        expect(pkg.scripts['test:bundle']).toContain('bundle-artifact.postbuild.test.ts');
    });
});
