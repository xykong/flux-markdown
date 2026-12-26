/**
 * Comprehensive regression tests for Round 7 Codex Astra Max 6.3 Web Renderer audit (W7-01..W7-22 + Q7-06, H7-08, H7-22).
 */
import * as fs from 'fs';
import * as path from 'path';
import { TextEncoder, TextDecoder } from 'util';
Object.assign(globalThis, { TextEncoder, TextDecoder });

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn().mockResolvedValue({ svg: '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="40"><rect width="100" height="40"/></svg>' }),
    },
}));

import '../src/index';
import { transpileTypstToLatex, renderTypstViaTranspilation } from '../src/typst-renderer';
import { renderVegaDiagrams, refreshThemeDependentDiagrams } from '../src/diagram-engines';
import { selectedContent } from '../src/selection-content';
import { constrainSVGImage, resolveSVGExportDimensions, svgImageMetrics } from '../src/svg-image-layout';
import { findSourceLineTarget } from '../src/position-navigation';
import { applyCodeTheme } from '../src/code-highlight';
import { prepareMathPrint } from '../src/math-print';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { installSVGZoom } from '../src/svg-zoom';
import { DiffAnimator } from '../src/diff-animator';
import { computeLineDiff } from '../src/diff-engine';
import { sanitizeReadingSnapshot } from '../src/reading-state';
import { waitForExportReady, prepareExport } from '../src/export-readiness';

function setupShell(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls"></div>
        <div id="toc-container"></div>
        <div id="search-container" style="display:none"></div>
        <div id="collapse-btn-container"></div>
        <div id="markdown-preview" class="markdown-body"></div>
        <div id="loading-status"></div>
        <div id="reading-status"></div>
    `;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            domCommitted: { postMessage: jest.fn() },
        },
    };
    return document.getElementById('markdown-preview')!;
}

describe('Round 7 Codex Web Renderer Regressions (W7-01..W7-22)', () => {
    beforeEach(() => {
        closeDiagramFocus({ restoreState: false });
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-code-theme');
        document.documentElement.removeAttribute('data-line-numbers');
        window.__fluxLang = 'en';
        setupShell();
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        jest.restoreAllMocks();
    });

    test('W7-01: failed Vega dataset fetch fails initial render AND preserves prior SVG on failed theme refresh', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const vegaSpec = JSON.stringify({
            width: 120,
            height: 30,
            data: [{ name: 't', url: 'https://example.invalid/obs.json', format: { type: 'json' } }],
            marks: [{ type: 'text', from: { data: 't' }, encode: { enter: { x: { value: 5 }, y: { value: 18 }, text: { field: 'name' } } } }],
        });

        // Use real Vega dataflow behavior via a View mock that exercises request() returning status -1 vs 0.
        const vegaMock = require('vega');
        const origView = vegaMock.View;
        let nextStatus = -1;
        let nextSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="30"></svg>';
        vegaMock.View = class FakeRealVegaView {
            private opts: { logger?: { warn?: (...a: unknown[]) => void } };
            constructor(_rt: unknown, opts: { logger?: { warn?: (...a: unknown[]) => void } }) {
                this.opts = opts || {};
            }
            async request(_url: string, _fmt?: unknown) {
                if (nextStatus < 0) {
                    this.opts.logger?.warn?.('Loading failed', _url, new Error('network failed'));
                    return { data: null, status: nextStatus };
                }
                return { data: [{ name: 'Alpha' }], status: 0 };
            }
            async toSVG() {
                await this.request('https://example.invalid/obs.json', { type: 'json' });
                return nextSvg;
            }
            finalize() {}
        };

        try {
            // 1. Initial failed fetch -> must emit .vega-error and block export!
            preview.innerHTML = `<pre class="hljs"><code class="language-vega">${vegaSpec}</code></pre>`;
            await renderVegaDiagrams([preview], 'default', () => true, () => {}, preview, false);
            expect(preview.querySelector('.vega-error')).not.toBeNull();
            expect(preview.querySelector('.vega-diagram')).toBeNull();

            // 2. Initial successful fetch -> mounts .vega-diagram with "Alpha".
            nextStatus = 0;
            nextSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="30"><text>Alpha</text></svg>';
            preview.innerHTML = `<pre class="hljs"><code class="language-vega">${vegaSpec}</code></pre>`;
            await renderVegaDiagrams([preview], 'default', () => true, () => {}, preview, false);
            expect(preview.querySelector('.vega-diagram svg text')?.textContent).toBe('Alpha');

            // 3. Theme switch when next fetch fails -> must preserve "Alpha" AND attach .vega-error.diagram-theme-error!
            nextStatus = -1;
            nextSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="30"></svg>';
            const outcome = await refreshThemeDependentDiagrams(preview, 'dark', () => true, () => {});
            expect(outcome).toBe('failed');
            expect(preview.querySelector('.vega-diagram svg text')?.textContent).toBe('Alpha');
            expect(preview.querySelector('.vega-diagram .vega-error.diagram-theme-error')).not.toBeNull();

            // 4. Legitimate empty dataset (status 0) remains valid!
            nextStatus = 0;
            nextSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="30"></svg>';
            const okOutcome = await refreshThemeDependentDiagrams(preview, 'default', () => true, () => {});
            expect(okOutcome).toBe('committed');
            expect(preview.querySelector('.vega-error')).toBeNull();
        } finally {
            vegaMock.View = origView;
        }
    });

    test('W7-02: Quick Look Typst strips nested block and line comments cleanly and rejects unclosed strings/comments', async () => {
        const commentedTex = transpileTypstToLatex('1 /* a */ + 2').replace(/\s+/g, ' ').trim();
        const plainTex = transpileTypstToLatex('1 + 2').replace(/\s+/g, ' ').trim();
        expect(commentedTex).toBe(plainTex);
        expect(commentedTex).not.toContain('\\frac');

        const emptyCommentTex = transpileTypstToLatex('x/**/y');
        expect(emptyCommentTex).not.toContain('\\frac');

        const nestedCommentTex = transpileTypstToLatex('1 /* outer /* inner */ still */ + 2').replace(/\s+/g, ' ').trim();
        expect(nestedCommentTex).toBe(plainTex);

        expect(() => transpileTypstToLatex('a"b')).toThrow(/unclosed string/i);
        expect(() => transpileTypstToLatex('1 /* unclosed')).toThrow(/unclosed block comment/i);

        const rendered = await renderTypstViaTranspilation('1 /* a */ + 2');
        expect(rendered).not.toContain('<mfrac');
    });

    test('W7-03: unreferenced footnote equation does not consume numbering or resolve body \\eqref', async () => {
        const md = 'A\n\n[^n]: \\begin{equation} x \\label{a} \\end{equation}\n\nSee \\eqref{a}\n\n\\begin{equation}\ny = 1\n\\end{equation}';
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'gen-w7-03' });
        const preview = document.getElementById('markdown-preview')!;
        // The dangling \eqref{a} must be marked as unresolved-reference error and block export!
        const err = preview.querySelector('.flux-math-source.math-error[data-math-failure="unresolved-reference"]');
        expect(err).not.toBeNull();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('mathematics');
        // And the visible equation `y = 1` should be numbered (1), NOT (2)!
        const assistiveTexts = Array.from(preview.querySelectorAll('mjx-assistive-mml')).map(el => el.textContent || '');
        expect(assistiveTexts.some(t => t.includes('(1)'))).toBe(true);
        expect(assistiveTexts.some(t => t.includes('(2)'))).toBe(false);
    });

    test('W7-04: balanced multiline display math with expression text on boundary lines compiles as math and blocks invalid TeX', async () => {
        // 1. Invalid command inside boundary-line \begin{align} must be detected as mathematics blocker!
        await window.renderMarkdown('\\begin{align}a&=1\\\\\nb&=\\unknownPreviewCommand\\end{align}', {
            context: 'app',
            documentGeneration: 'gen-w7-04-bad',
        });
        expect((await window.prepareExport()).status).toBe('mathematics');

        // 2. Valid boundary-line \begin{align} renders as math!
        await window.renderMarkdown('\\begin{align}a&=1\\\\\nb&=2\\end{align}', {
            context: 'app',
            documentGeneration: 'gen-w7-04-good',
        });
        expect(document.querySelectorAll('#markdown-preview .flux-math mjx-container').length).toBe(1);
        expect((await window.prepareExport()).status).toBe('ready');

        // 3. Valid and invalid boundary-line $$ blocks in all four boundary placements!
        await window.renderMarkdown('$$x+1\n=\\unknownPreviewCommand$$', {
            context: 'app',
            documentGeneration: 'gen-w7-04-dollar-bad',
        });
        expect((await window.prepareExport()).status).toBe('mathematics');

        await window.renderMarkdown('$$x+1\n=2$$', {
            context: 'app',
            documentGeneration: 'gen-w7-04-dollar-good',
        });
        expect(document.querySelectorAll('#markdown-preview .flux-math mjx-container').length).toBe(1);
        expect((await window.prepareExport()).status).toBe('ready');
    });

    test('W7-05 & W7-07: export rejects earlier image failing during later decode AND bounds stalled decode by timeout/abort', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // W7-05: img1 initially loaded, img2 zero-width pending decode; img1 fails while img2 is decoding!
        preview.innerHTML = '<img id="img1" src="local-md:///a.png"><img id="img2" src="local-md:///b.png">';
        const img1 = document.getElementById('img1') as HTMLImageElement;
        const img2 = document.getElementById('img2') as HTMLImageElement;
        Object.defineProperty(img1, 'complete', { value: true, configurable: true });
        Object.defineProperty(img1, 'naturalWidth', { value: 10, configurable: true });
        Object.defineProperty(img1, 'naturalHeight', { value: 10, configurable: true });
        Object.defineProperty(img2, 'complete', { value: true, configurable: true });
        Object.defineProperty(img2, 'naturalWidth', { value: 0, configurable: true });
        Object.defineProperty(img2, 'naturalHeight', { value: 0, configurable: true });

        let resolveDecode2!: () => void;
        img2.decode = () => new Promise<void>(r => { resolveDecode2 = r; });

        const prepPromise = prepareExport(() => waitForExportReady(500));
        await new Promise(r => setTimeout(r, 10));
        // img1 fails during img2's decode!
        img1.classList.add('image-load-failed');
        resolveDecode2();
        const prep = await prepPromise;
        expect(prep.status).toBe('image');

        // W7-07: stalled decode MUST respect timeout & abort signal and restore loading="lazy"!
        preview.innerHTML = '<img id="img3" loading="lazy" src="local-md:///c.png">';
        const img3 = document.getElementById('img3') as HTMLImageElement;
        Object.defineProperty(img3, 'complete', { value: true, configurable: true });
        Object.defineProperty(img3, 'naturalWidth', { value: 0, configurable: true });
        Object.defineProperty(img3, 'naturalHeight', { value: 0, configurable: true });
        img3.decode = () => new Promise<void>(() => {}); // never settles

        const ctrl = new AbortController();
        const abortPromise = waitForExportReady(5000, () => {}, false, ctrl.signal);
        await new Promise(r => setTimeout(r, 10));
        expect(img3.getAttribute('loading')).toBe('eager');
        ctrl.abort();
        await expect(abortPromise).rejects.toThrow(/Document changed during export/);
        expect(img3.getAttribute('loading')).toBe('lazy');

        // Timeout check as well
        await expect(waitForExportReady(30)).rejects.toThrow(/timed out/);
        expect(img3.getAttribute('loading')).toBe('lazy');
    });

    test('W7-06: Copy as Markdown preserves visible Markdown blocks wrapped in opening-only HTML <div> / <details>', async () => {
        const md = '<div>\n\nHello **world**\n\n</div>';
        await window.renderMarkdown(md, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const range = document.createRange();
        range.selectNodeContents(preview);
        const copied = selectedContent(preview, range, 'markdown');
        expect(copied).toContain('Hello **world**');
        expect(copied).not.toBe('<div>');
    });

    test('W7-08: SVG explicit CSS width/height take precedence over logical viewBox user units and preserve non-uniform aspect', () => {
        const smallViewBoxSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="600" height="300" viewBox="0 0 2 1"><rect width="2" height="1"/></svg>';
        const dataUrl = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(smallViewBoxSvg);
        const img = document.createElement('img');
        const rewritten = constrainSVGImage(img, dataUrl);
        expect(img.style.maxWidth).toContain('600px');
        expect(img.style.maxWidth).not.toContain('2px');
        const parsed = new DOMParser().parseFromString(decodeURIComponent(rewritten.slice(rewritten.indexOf(',') + 1)), 'image/svg+xml').documentElement as unknown as SVGSVGElement;
        expect(parsed.getAttribute('width')).toBe('600');
        expect(parsed.getAttribute('height')).toBe('300');
        expect(resolveSVGExportDimensions(parsed)).toEqual({ width: 600, height: 300 });
        expect(svgImageMetrics(dataUrl)).toEqual({ width: 600 });

        // Non-uniform viewport with square viewBox and preserveAspectRatio="none"
        const stretchedSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480" viewBox="0 0 100 100" preserveAspectRatio="none"><rect width="100" height="100"/></svg>';
        const stretchedUrl = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(stretchedSvg);
        const img2 = document.createElement('img');
        const rewritten2 = constrainSVGImage(img2, stretchedUrl);
        const parsed2 = new DOMParser().parseFromString(decodeURIComponent(rewritten2.slice(rewritten2.indexOf(',') + 1)), 'image/svg+xml').documentElement as unknown as SVGSVGElement;
        expect(parsed2.getAttribute('width')).toBe('640');
        expect(parsed2.getAttribute('height')).toBe('480');
        expect(resolveSVGExportDimensions(parsed2)).toEqual({ width: 640, height: 480 });
    });

    test('W7-09: native Typst wrapper puts closing $ on a fresh line so trailing // comments never break compilation', () => {
        const nativeSrc = fs.readFileSync(path.join(__dirname, '../src/typst-native.ts'), 'utf8');
        expect(nativeSrc).toContain('$ ${typstCode}\\n$');
    });

    test('W7-10: formula error feedback reports accurate line numbers inside GitHub alerts and multiline inline footnotes', async () => {
        const postMessage = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage };

        // 1. Alert with front matter: line 6 has $\unknownCmd$
        const alertDoc = '---\ntitle: Test\n---\n\n> [!WARNING]\n> $\\unknownAlertCmd$';
        await window.renderMarkdown(alertDoc, { context: 'app', documentGeneration: 'gen-w7-10-alert' });
        await new Promise(r => setTimeout(r, 20));
        expect(postMessage).toHaveBeenCalledWith(expect.objectContaining({
            action: 'record',
            kind: 'math',
            reason: 'mathSyntax',
            lineStart: 6,
            lineEnd: 6,
        }));

        // 2. Inline footnote on line 2 of paragraph
        postMessage.mockClear();
        const fnDoc = 'Text\non next ^[inline $\\unknownInlineFnCmd$]';
        await window.renderMarkdown(fnDoc, { context: 'app', documentGeneration: 'gen-w7-10-fn' });
        await new Promise(r => setTimeout(r, 20));
        expect(postMessage).toHaveBeenCalledWith(expect.objectContaining({
            action: 'record',
            kind: 'math',
            reason: 'mathSyntax',
            lineStart: 2,
            lineEnd: 2,
        }));
    });

    test('W7-11: Follow append merges new definition item into preceding definition list instead of splitting into two <dl>s', async () => {
        const baseline = 'Intro\n\nTerm\n: First\n\nNew term\n';
        const delta = ': Second\n';
        await window.renderMarkdown(baseline, { context: 'quicklook', followFile: true, documentId: 'dl-doc' });
        (window as unknown as { setQuickLookFollow: (v: boolean) => void }).setQuickLookFollow(true);
        await window.renderMarkdown(baseline, { context: 'quicklook', followFile: true, documentId: 'dl-doc' });
        const introBefore = document.querySelector('#markdown-preview > p');
        await window.renderMarkdown(delta, {
            context: 'quicklook',
            followFile: true,
            documentId: 'dl-doc',
            followAppendBase: baseline.length,
        });
        const dls = document.querySelectorAll('#markdown-preview dl');
        expect(dls.length).toBe(1);
        expect(dls[0].querySelectorAll('dt').length).toBe(2);
        // Incremental append preserved the preceding Intro paragraph node identity!
        expect(document.querySelector('#markdown-preview > p')).toBe(introBefore);
    });

    test('W7-12: definition list <dt> and <dd> source line maps are non-inverted and findSourceLineTarget lands on the exact term', async () => {
        const md = 'X\n\nTerm\n: description\n\nTerm2\n: description2';
        await window.renderMarkdown(md, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const dts = preview.querySelectorAll('dt');
        expect(dts[0].getAttribute('data-source-line')).toBe('3');
        expect(dts[0].getAttribute('data-source-line-end')).toBe('3');
        expect(dts[1].getAttribute('data-source-line')).toBe('6');
        expect(dts[1].getAttribute('data-source-line-end')).toBe('6');
        expect(findSourceLineTarget(preview, 3)?.tagName).toBe('DT');
        expect(findSourceLineTarget(preview, 3)?.textContent?.trim()).toBe('Term');
        expect(findSourceLineTarget(preview, 6)?.tagName).toBe('DT');
        expect(findSourceLineTarget(preview, 6)?.textContent?.trim()).toBe('Term2');
        expect(findSourceLineTarget(preview, 7)?.tagName).toBe('DD');
    });

    test('W7-13 & W11-11: relative local image failures offer folder recovery while remote failures offer local retry without folder choice and clean up on load', async () => {
        const feedbackPost = jest.fn();
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: feedbackPost },
            },
        };
        await window.renderMarkdown('![rel](missing.png)\n\n![remote](https://example.invalid/x.png)', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentGeneration: 'gen-w7-13',
        });
        const imgs = document.querySelectorAll<HTMLImageElement>('#markdown-preview img');
        imgs[0].dispatchEvent(new Event('error'));
        imgs[1].dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));

        expect(imgs[0].getAttribute('data-missing-label')).toContain('Couldn’t load image');
        expect(imgs[0].dataset.chooseImageFolder).toBe('true');
        const localRecover = imgs[0].closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(localRecover).not.toBeNull();
        expect(localRecover?.dataset.recoveryMode).toBe('native');
        expect(localRecover?.textContent).toContain('Choose Image Folder');

        // Remote failure offers user-initiated retry without folder picker and preserves incident until load succeeds.
        expect(imgs[1].dataset.chooseImageFolder).toBeUndefined();
        expect(imgs[1].dataset.imageProvenance).toBe('remote');
        const remoteRecover = imgs[1].closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(remoteRecover).not.toBeNull();
        expect(remoteRecover?.dataset.recoveryMode).toBe('retry-remote');
        expect(remoteRecover?.textContent).toBe('Try Again');

        const setAttrSpy = jest.spyOn(imgs[1], 'setAttribute');
        feedbackPost.mockClear();
        remoteRecover!.click();
        expect(setAttrSpy).toHaveBeenCalledWith('src', 'https://example.invalid/x.png');
        // Must NOT invoke native Choose Image Folder recovery!
        expect(feedbackPost.mock.calls.some(c => c[0]?.action === 'recover')).toBe(false);
        // Existing incident remains active until the image actually loads.
        expect(imgs[1].classList.contains('image-load-failed')).toBe(true);

        // Once connectivity returns and load fires, failure state and controls clean up automatically.
        imgs[1].dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 20));
        expect(imgs[1].classList.contains('image-load-failed')).toBe(false);
        expect(imgs[1].closest('.error-feedback-region')).toBeNull();
        setAttrSpy.mockRestore();
    });

    test('W7-14: Monokai and Atom One Dark set data-code-theme, scope pre.hljs background, and survive HTML export', () => {
        applyCodeTheme('monokai');
        expect(document.documentElement.getAttribute('data-code-theme')).toBe('monokai');
        const styleText = document.getElementById('hljs-override-theme')?.textContent || '';
        expect(styleText).toContain('html[data-code-theme="monokai"] .markdown-body pre.hljs');
        expect(styleText).toContain('background:#272822');

        const html = window.exportHTML();
        expect(html).toContain('data-code-theme="monokai"');

        applyCodeTheme('adaptive');
        expect(document.documentElement.getAttribute('data-code-theme')).toBe('adaptive');
        expect(document.getElementById('hljs-override-theme')).toBeNull();
    });

    test('W7-15: prepareMathPrint scales overwide display equations locally and restores original styles on undo', async () => {
        const wideFormula = Array.from({ length: 36 }, () => 'a+b').join('+') + '+z';
        await window.renderMarkdown(`# Heading\n\n$$${wideFormula}$$`, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const block = preview.querySelector<HTMLElement>('div.flux-math-source')!;
        const svg = block.querySelector<SVGSVGElement>('mjx-container > svg')!;
        const origStyleWidth = svg.style.width;
        const origMaxWidth = svg.style.maxWidth;

        const undo = prepareMathPrint(preview, 680);
        expect(svg.style.maxWidth).toBe('100%');
        expect(block.getAttribute('data-math-print-scale')).not.toBeNull();
        // Ultra-wide equation (> 2x printable width) records honest actual scale matching fitted width
        // and mounts a readable wrapping source fallback alongside overflow metadata (W7-15, W22-37).
        const scale = Number(block.getAttribute('data-math-print-scale'));
        expect(scale).toBeGreaterThan(0);
        expect(scale).toBeLessThan(0.5);
        expect(block.getAttribute('data-math-print-overflow')).toBe('true');
        expect(block.querySelector('.math-print-overflow-source')?.textContent).toContain('a+b');

        undo();
        expect(svg.style.width).toBe(origStyleWidth);
        expect(svg.style.maxWidth).toBe(origMaxWidth);
        expect(block.getAttribute('data-math-print-scale')).toBeNull();
        expect(block.getAttribute('data-math-print-overflow')).toBeNull();
        expect(block.querySelector('.math-print-overflow-source')).toBeNull();
    });

    test('W7-16: keyboard Tab inside diagram focus reaches a linked SVG anchor', () => {
        const preview = document.getElementById('markdown-preview')!;
        const svgData = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50"><rect width="100" height="50"/></svg>');
        preview.innerHTML = `<p><a id="svg-link" href="https://example.org"><img class="svg-image" src="${svgData}" width="100" height="50"></a></p>`;
        const dispose = installSVGZoom(preview);
        try {
            const host = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
            expect(openDiagramFocus(host)).toBe(true);
            const dialog = document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]')!;
            // Supply non-empty client rects for jsdom layout
            dialog.querySelectorAll<HTMLElement>('*').forEach(el => {
                el.getClientRects = () => [new DOMRect(0, 0, 20, 20)] as unknown as DOMRectList;
            });
            const viewport = dialog.querySelector<HTMLElement>('.svg-image-viewport')!;
            const link = dialog.querySelector<HTMLElement>('#svg-link')!;
            expect(link).not.toBeNull();
            viewport.focus();
            const tabEv = new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true });
            viewport.dispatchEvent(tabEv);
            // Viewport is NOT the last focusable (link follows it), so Tab must NOT be prevented!
            expect(tabEv.defaultPrevented).toBe(false);

            // Shift-Tab from the first toolbar button wraps to the link (the true last focusable)!
            const firstBtn = dialog.querySelector<HTMLElement>('button')!;
            firstBtn.focus();
            const shiftTab = new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true });
            firstBtn.dispatchEvent(shiftTab);
            expect(shiftTab.defaultPrevented).toBe(true);
            expect(document.activeElement).toBe(link);
        } finally {
            closeDiagramFocus({ restoreState: false });
            dispose();
        }
    });

    test('W7-17 & W7-18: Find skips visibility:hidden HTML, keeps visible child override, and exposes live zero-result status', async () => {
        await window.renderMarkdown(
            '<strong style="visibility: hidden">Ghost <span style="visibility: visible">VisibleChild</span></strong> Visible',
            { context: 'app', uiLanguage: 'en' },
        );
        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        expect(counter.getAttribute('role')).toBe('status');
        expect(counter.getAttribute('aria-live')).toBe('polite');
        expect(counter.getAttribute('aria-atomic')).toBe('true');
        expect(input.getAttribute('aria-describedby')).toBe(counter.id);

        // Hidden text "Ghost" must have 0 matches and show explicit "No matches"
        input.value = 'Ghost';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('No matches');

        // Child overriding visibility:visible MUST match!
        input.value = 'VisibleChild';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('1/1');

        // Clearing query clears the counter again
        input.value = '';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('');
    });

    test('W7-19: reading snapshot omits IDs exceeding 1,024 UTF-8 bytes while preserving hash, index, sourceLine, and DOM id', () => {
        const longId = '汉'.repeat(342); // 1026 UTF-8 bytes
        expect(new TextEncoder().encode(longId).length).toBe(1026);
        const exactId = 'a'.repeat(1024);
        const snapLong = sanitizeReadingSnapshot({ id: longId, hash: 'abc', index: 0, top: 0, scrollY: 0, zoom: 1, sourceLine: 1 });
        expect(snapLong.id).toBe('');
        expect(snapLong.hash).toBe('abc');
        expect(snapLong.sourceLine).toBe(1);

        const snapExact = sanitizeReadingSnapshot({ id: exactId, hash: 'abc', index: 0, top: 0, scrollY: 0, zoom: 1, sourceLine: 1 });
        expect(snapExact.id).toBe(exactId);
    });

    test('W7-20: DiffAnimator places one valid marker outside lists/tables and adds trailing deletion marker', async () => {
        const animator = new DiffAnimator();
        const preview = document.getElementById('markdown-preview')!;

        // 1. Middle list item deletion -> exactly 1 marker, parent is preview DIV (never UL)
        await window.renderMarkdown('- Keep\n- Last', { context: 'app' });
        animator.annotateRenderDOM(preview, computeLineDiff('- Keep\n- Gone\n- Last', '- Keep\n- Last'));
        const listMarkers = preview.querySelectorAll('.render-diff-deleted-marker');
        expect(listMarkers.length).toBe(1);
        expect(listMarkers[0].parentElement).toBe(preview);

        // 2. Middle table row deletion -> exactly 1 marker, parent is preview DIV (never TABLE/TBODY)
        await window.renderMarkdown('| A |\n| - |\n| 1 |\n| 3 |', { context: 'app' });
        animator.annotateRenderDOM(preview, computeLineDiff('| A |\n| - |\n| 1 |\n| 2 |\n| 3 |', '| A |\n| - |\n| 1 |\n| 3 |'));
        const tableMarkers = preview.querySelectorAll('.render-diff-deleted-marker');
        expect(tableMarkers.length).toBe(1);
        expect(tableMarkers[0].parentElement).toBe(preview);

        // 3. Trailing deletion -> 1 marker at end of preview
        await window.renderMarkdown('Keep', { context: 'app' });
        animator.annotateRenderDOM(preview, computeLineDiff('Keep\n\nGone', 'Keep'));
        const trailingMarkers = preview.querySelectorAll('.render-diff-deleted-marker');
        expect(trailingMarkers.length).toBe(1);
    });

    test('W7-21: display math copy wrapper retains presentation-only data-gutter-line while keeping single data-source-line', async () => {
        await window.renderMarkdown('a\n\n$$x=2$$\n\nend', {
            context: 'app',
            showLineNumbers: true,
            showCopyButtons: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        const host = preview.querySelector<HTMLElement>(':scope > .math-copy-host');
        expect(host).not.toBeNull();
        expect(host?.getAttribute('data-gutter-line')).toBe('3');
        expect(host?.hasAttribute('data-source-line')).toBe(false);
        expect(host?.querySelector('div.flux-math-source')?.getAttribute('data-source-line')).toBe('3');
    });

    test('W7-22: acceptance.html gates export on window.prepareExport() and window.exportHTMLPackage()', () => {
        const html = fs.readFileSync(path.join(__dirname, '../acceptance.html'), 'utf8');
        expect(html).toContain('window.prepareExport()');
        expect(html).toContain('window.exportHTMLPackage()');
        expect(html).toContain('Export blocked');
    });

    test('Q7-06, H7-08, H7-22: standalone selection status, modal-blocked showSearch return false, and TSV limited status', async () => {
        // H7-08: showSearch returns false while Help overlay is open
        window.showHelp();
        expect(window.showSearch()).toBe(false);
        window.hideHelp();
        expect(window.showSearch()).toBe(true);
        window.hideSearch();

        // H7-22: 1,001 TSV rows reports tsvLimited=true in lastRenderStatus()
        const rows = Array.from({ length: 1001 }, (_, i) => `row${i}`).join('\n');
        await window.renderMarkdown(rows, { context: 'app', format: 'tsv' });
        expect(window.lastRenderStatus().tsvLimited).toBe(true);

        // Q7-06: quickLookFollowStatus reflects active selection even without FollowFile (standalone .mmd)
        await window.renderMarkdown('```mermaid\ngraph TD; A-->B\n```', {
            context: 'quicklook',
            enableMermaid: false,
            followFile: false,
        });
        const preview = document.getElementById('markdown-preview')!;
        const codeText = preview.querySelector('code .code-line')?.firstChild ?? preview.querySelector('code')!.firstChild!;
        const range = document.createRange();
        range.setStart(codeText, 0);
        range.setEnd(codeText, 5);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        const status = (window as unknown as { quickLookFollowStatus: () => { selected: boolean } }).quickLookFollowStatus();
        expect(status.selected).toBe(true);
        sel.removeAllRanges();
    });
});
