jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn(async (id: string) => ({ svg: `<svg data-id="${id}"><text>ok</text></svg>` })),
    },
}));

import { TextEncoder } from 'util';
if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
}
import '../src/index';
import { computeImageSignature } from '../src/index';
import { DiffAnimator } from '../src/diff-animator';
import { computeLineDiff } from '../src/diff-engine';
import { installMathSyntax } from '../src/math-syntax';
import { resolveImageSource, preservedSVGFragment } from '../src/image-source';
import { exportDocumentHTMLPackage } from '../src/html-export';
import { blockPlainText } from '../src/block-copy';
import { selectedContent } from '../src/selection-content';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { installSVGZoom } from '../src/svg-zoom';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { HelpOverlay } from '../src/help-overlay';
import { MATH_LIMITS, partitionMathSources } from '../src/math-limits';
import { feedbackGeneration } from '../src/error-feedback';
import MarkdownIt from 'markdown-it';

const ALL_LOCALES = ['en', 'zh', 'de', 'fr', 'es', 'ar'] as const;

describe('Codex Round 12 Web Renderer Regressions (W12-01..W12-16)', () => {
    beforeEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface?.();
        window.__fluxLang = undefined;
        window.__fluxContext = undefined;
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-can-open-in-host-app');
        document.body.innerHTML = '<div id="markdown-preview"></div><div id="toc-container"></div><div id="search-container"></div><div id="reading-controls"></div><div id="reading-status"></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
            },
        };
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.getSelection()?.removeAllRanges();
        window.__fluxLang = undefined;
        window.__fluxContext = undefined;
        jest.useRealTimers();
        jest.restoreAllMocks();
    });

    test('W12-01: Quick Look same-file automatic Source View refresh defers across active selection and pending copy, coalescing to one commit', async () => {
        window.setFeedbackGeneration('gen-src-1', { sameDocument: false });
        window.renderSource('alpha line\nbeta line\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-src-1',
            documentGeneration: 'gen-src-1',
            selectionCopy: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        const rowsBefore = preview.querySelectorAll('.source-diff-line');
        expect(rowsBefore.length).toBeGreaterThanOrEqual(2);

        // Select text wholly inside row 0.
        const row0Text = rowsBefore[0].firstChild!;
        const range = document.createRange();
        range.setStart(row0Text, 0);
        range.setEnd(row0Text, 5);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        // Start a selection-copy request whose native receipt is still pending.
        const copyPost = jest.fn();
        window.webkit!.messageHandlers!.selectionCopy = { postMessage: copyPost };
        window.copyQuickLookSelection?.('plain');
        expect(copyPost).toHaveBeenCalledTimes(1);
        const copyReq = copyPost.mock.calls[0][0];
        expect(preview.querySelector('[data-copy-state="pending"]')).not.toBeNull();

        const buildSpy = jest.spyOn(DiffAnimator.prototype, 'buildSourceHTML');

        // Two external edits arrive while BOTH selection and pending copy are active.
        window.setFeedbackGeneration('gen-src-2', { sameDocument: true });
        const p1 = window.renderSource('alpha line\nbeta edit 1\n', 'default', 'alpha line\nbeta line\n', {
            context: 'quicklook',
            documentId: 'doc-src-1',
            documentGeneration: 'gen-src-2',
            selectionCopy: true,
        });
        window.setFeedbackGeneration('gen-src-3', { sameDocument: true });
        const p2 = window.renderSource('alpha line\nbeta edit 2\n', 'default', 'alpha line\nbeta edit 1\n', {
            context: 'quicklook',
            documentId: 'doc-src-1',
            documentGeneration: 'gen-src-3',
            selectionCopy: true,
        });

        await new Promise(r => setTimeout(r, 70));
        // Selection, DOM rows, pending copy, and active feedback generation MUST still be intact!
        expect(buildSpy).not.toHaveBeenCalled();
        expect(sel.toString()).toBe('alpha');
        expect(rowsBefore[0].isConnected).toBe(true);
        expect(feedbackGeneration()).toBe('gen-src-1');

        // Clear selection ONLY while copy receipt is STILL pending -> MUST still stay deferred!
        sel.removeAllRanges();
        await new Promise(r => setTimeout(r, 70));
        expect(buildSpy).not.toHaveBeenCalled();
        expect(rowsBefore[0].isConnected).toBe(true);

        // Deliver the native copy receipt -> now BOTH guards clear -> ONLY edit 2 commits once!
        window.blockCopyResult(copyReq.id, copyReq.generation, true);
        await Promise.all([p1, p2]);
        expect(buildSpy).toHaveBeenCalledTimes(1);
        const visibleText = Array.from(preview.querySelectorAll('.source-diff-line'))
            .map(row => {
                const clone = row.cloneNode(true) as HTMLElement;
                clone.querySelectorAll('.diff-char-removed, .diff-char-del, del').forEach(d => d.remove());
                return clone.textContent || '';
            })
            .join('\n');
        expect(visibleText).toContain('beta edit 2');
        expect(visibleText).not.toContain('beta edit 1');
        expect(feedbackGeneration()).toBe('gen-src-3');
        expect(window.lastRenderStatus().status).toBe('completed');
    });

    test('W12-01: explicit mode switch and different-document renderSource remain synchronous', async () => {
        await window.renderMarkdown('# Doc A', { context: 'quicklook', documentId: 'doc-a', documentGeneration: 'g1' });
        const preview = document.getElementById('markdown-preview')!;
        const range = document.createRange();
        range.selectNodeContents(preview.querySelector('h1')!);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range);

        // Preview -> Source mode switch MUST commit synchronously even with selection!
        const ret = window.renderSource('# Doc A', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-a',
            documentGeneration: 'g2',
        });
        expect(ret).toBeUndefined();
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(preview.classList.contains('source-mode')).toBe(true);

        // Switching to a different document MUST also commit synchronously!
        const row0 = preview.querySelector('.source-diff-line')!;
        const r2 = document.createRange();
        r2.selectNodeContents(row0);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r2);
        const ret2 = window.renderSource('# Doc B', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-b',
            documentGeneration: 'g3',
        });
        expect(ret2).toBeUndefined();
        expect(preview.textContent).toContain('# Doc B');
    });

    test('W12-03: stalled superseded native Typst job is retired so latest document renders without waiting on it', async () => {
        let instanceCount = 0;
        const calls: Array<{ instance: number; content: string }> = [];
        let releaseA!: (svg: string) => void;
        let aStarted!: () => void;
        const aStartedPromise = new Promise<void>(r => { aStarted = r; });

        await jest.isolateModulesAsync(async () => {
            jest.doMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs', () => ({
                TypstSnippet: class {
                    private readonly id: number;
                    constructor() { this.id = ++instanceCount; }
                    static disableDefaultFontAssets() { return {}; }
                    static preloadFonts() { return {}; }
                    use() {}
                    setCompilerInitOptions() {}
                    setRendererInitOptions() {}
                    svg({ mainContent }: { mainContent: string }) {
                        calls.push({ instance: this.id, content: mainContent });
                        if (mainContent.includes('STALLED_A')) {
                            aStarted();
                            return new Promise<string>(r => { releaseA = r; });
                        }
                        return Promise.resolve('<svg width="22"><path/></svg>');
                    }
                },
            }));

            try {
                const { renderTypstViaNative } = await import('../src/typst-renderer');
                let current = 'A';
                const pA = renderTypstViaNative('STALLED_A', () => current === 'A');
                await aStartedPromise;

                // Supersede A with B, then immediately supersede B with C, WITHOUT releasing A!
                current = 'B';
                const pB = renderTypstViaNative('SKIPPED_B', () => current === 'B');
                current = 'C';
                const pC = renderTypstViaNative('FRESH_C', () => current === 'C');

                // C MUST finish while A's compiler promise is STILL unresolved!
                const [resA, resB, resC] = await Promise.all([pA, pB, pC]);
                expect(resA).toBe('');
                expect(resB).toBe('');
                expect(resC).toContain('typst-native');
                expect(calls).toHaveLength(2);
                expect(calls[0].content).toContain('STALLED_A');
                expect(calls[1].content).toContain('FRESH_C');
                // C must run on a fresh WASM instance (never concurrent on A's stalled instance).
                expect(calls[1].instance).not.toBe(calls[0].instance);

                // Late settlement of A after C finished must remain isolated.
                releaseA('<svg width="22"><path/></svg>');
                await new Promise(r => setTimeout(r, 10));
                const resD = await renderTypstViaNative('AFTER_D', () => true);
                expect(resD).toContain('typst-native');
            } finally {
                jest.dontMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs');
            }
        });
    });

    test('W12-03: stalled diagnostic probe hits bounded native Typst timeout and retires the stalled instance', async () => {
        let instanceCount = 0;
        let compileCount = 0;

        await jest.isolateModulesAsync(async () => {
            jest.doMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs', () => ({
                TypstSnippet: class {
                    private readonly id: number;
                    constructor() { this.id = ++instanceCount; }
                    static disableDefaultFontAssets() { return {}; }
                    static preloadFonts() { return {}; }
                    use() {}
                    setCompilerInitOptions() {}
                    setRendererInitOptions() {}
                    svg({ mainContent }: { mainContent: string }) {
                        compileCount++;
                        if (this.id === 1) {
                            if (mainContent.includes('$ 1 $')) {
                                // Diagnostic probe hangs forever!
                                return new Promise<string>(() => {});
                            }
                            return Promise.reject(new Error('unclassified initial failure'));
                        }
                        return Promise.resolve('<svg width="22"><path/></svg>');
                    }
                },
            }));

            try {
                const typstNative = await import('../src/typst-native');
                typstNative.setTypstNativeTimeoutForTesting(40);
                await expect(typstNative.renderTypstViaNative('x + 1', () => true)).rejects.toThrow(/timed out/i);
                // Next render gets a fresh compiler instance and succeeds!
                const nextHtml = await typstNative.renderTypstViaNative('y + 2', () => true);
                expect(nextHtml).toContain('typst-native');
                expect(instanceCount).toBe(2);
                expect(compileCount).toBe(3);
                typstNative.setTypstNativeTimeoutForTesting(15_000);
            } finally {
                jest.dontMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs');
            }
        });
    });

    test('W12-04: dollar sign inside TeX comment does not terminate $...$ inline math early while \\% stays literal', () => {
        const md = new MarkdownIt();
        const sources = installMathSyntax(md, 'w12-04');
        const html = md.render('Before $x % note$\n+y$ after');
        expect(sources).toHaveLength(1);
        expect(sources[0].payload).toBe('x % note$\n+y');
        expect(sources[0].raw).toBe('$x % note$\n+y$');
        expect(html).toBe('<p>Before <span class="flux-math-source" data-math-id="w12-04-0">$x % note$\n+y$</span> after</p>\n');

        // Escaped \% is NOT a comment, so `$50\%$` closes normally.
        const html2 = md.render('Rate $50\\%$ done');
        expect(sources).toHaveLength(1);
        expect(sources[0].payload).toBe('50\\%');
        expect(html2).toContain(' done');
    });

    test('W12-05: local SVG #svgView(...) fragments with spaces are percent-encoded for transport without double-encoding', async () => {
        const spaced = resolveImageSource('sheet.svg#svgView(viewBox(0, 0, 20, 10))', {
            baseUrl: '/notes',
            renderVersion: 12,
        });
        expect(spaced).toBe('local-md:///notes/sheet.svg?v=12#svgView(viewBox(0,%200,%2020,%2010))');

        const alreadyEncoded = preservedSVGFragment('sheet.svg', '#svgView(viewBox(0,%200,%2020,%2010))');
        expect(alreadyEncoded).toBe('#svgView(viewBox(0,%200,%2020,%2010))');

        await window.renderMarkdown(
            '<img src="sheet.svg#svgView(viewBox(0, 0, 20, 10))">\n\n<svg viewBox="0 0 20 10"><image href="icon.svg#svgView(viewBox(1, 2, 3, 4))"/></svg>',
            { context: 'app', baseUrl: '/notes', renderVersion: 7 }
        );
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots).toHaveLength(2);
        expect(pkg.slots[0].attribute).toBe('src');
        expect(pkg.slots[0].candidates[0].fragment).toBe('#svgView(viewBox(0,%200,%2020,%2010))');
        expect(pkg.slots[0].candidates[0].fragment).not.toMatch(/\s/);
        expect(pkg.slots[1].attribute).toBe('href');
        expect(pkg.slots[1].candidates[0].fragment).toBe('#svgView(viewBox(1,%202,%203,%204))');
        expect(pkg.slots[1].candidates[0].fragment).not.toMatch(/\s/);
    });

    test('W12-06: plain-text copy preserves <br> as LF inside sole-code and mixed preformatted blocks', async () => {
        await window.renderMarkdown(
            '<pre><code>first<br>second\nthird<br>fourth</code></pre>\n\n<pre>Run <code>cmd1<br>cmd2</code><br>done</pre>',
            { context: 'app', showCopyButtons: true }
        );
        const preview = document.getElementById('markdown-preview')!;
        const pres = preview.querySelectorAll('pre');
        expect(pres).toHaveLength(2);

        expect(blockPlainText(pres[0])).toBe('first\nsecond\nthird\nfourth');
        expect(blockPlainText(pres[1])).toBe('Run cmd1\ncmd2\ndone');

        const fullRange0 = document.createRange();
        fullRange0.selectNodeContents(pres[0]);
        expect(selectedContent(preview, fullRange0, 'plain')).toBe('first\nsecond\nthird\nfourth');

        const fullRange1 = document.createRange();
        fullRange1.selectNodeContents(pres[1]);
        expect(selectedContent(preview, fullRange1, 'plain')).toBe('Run cmd1\ncmd2\ndone');
    });

    test('W12-07: deletion marker placement scales linearly with O(E) attribute reads and matches exact placement', () => {
        const measure = (count: number) => {
            const container = document.createElement('div');
            const oldLines: string[] = [];
            const newLines: string[] = [];
            for (let i = 0; i < count; i++) {
                oldLines.push(`# Heading ${i}`);
                oldLines.push(`Paragraph ${i}`);
                newLines.push(`Paragraph ${i}`);
                const p = document.createElement('p');
                p.setAttribute('data-source-line', String(i + 1));
                p.setAttribute('data-source-line-end', String(i + 1));
                p.textContent = `Paragraph ${i}`;
                container.appendChild(p);
            }
            const diffs = computeLineDiff(oldLines.join('\n'), newLines.join('\n'));
            let attrReads = 0;
            const origGetAttr = Element.prototype.getAttribute;
            const spy = jest.spyOn(Element.prototype, 'getAttribute').mockImplementation(function (this: Element, name: string) {
                if (name === 'data-source-line' || name === 'data-source-line-end') attrReads++;
                return origGetAttr.call(this, name);
            });
            try {
                new DiffAnimator().annotateRenderDOM(container, diffs);
            } finally {
                spy.mockRestore();
            }
            return {
                attrReads,
                markers: container.querySelectorAll('.render-diff-deleted-marker').length,
            };
        };

        const small = measure(300);
        const large = measure(600);
        expect(small.markers).toBe(300);
        expect(large.markers).toBe(600);
        // Strictly linear attribute reads: doubling input size ~doubles reads (never ~4x quadratic!).
        expect(small.attrReads).toBeLessThanOrEqual(300 * 3);
        expect(large.attrReads).toBeLessThanOrEqual(600 * 3);
        expect(large.attrReads / small.attrReads).toBeLessThan(2.2);
    });

    test('W12-08: feedback bridge failure keeps incident ID, exposes retry + copyable allowlisted summary, handles clipboard failure, and clears on retry success', async () => {
        await window.renderMarkdown('[Secret Link](https://private.example.invalid/secret-token)', {
            context: 'app',
            documentGeneration: 'gen-w12-08',
        });
        const calls: any[] = [];
        let bridgeShouldFail = true;
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: (msg: any) => {
                if (bridgeShouldFail && msg.action !== 'record') {
                    throw new Error('native bridge offline');
                }
                calls.push(msg);
            },
        };
        window.webkit!.messageHandlers!.linkClicked = { postMessage: () => { throw new Error('cannot open'); } };

        document.querySelector<HTMLAnchorElement>('#markdown-preview a')!.click();
        expect(calls).toHaveLength(1);
        const origId = calls[0].id;

        const notice = document.getElementById('flux-link-open-failure-notice')!;
        notice.querySelector<HTMLButtonElement>('.link-open-failure-report')!.click();

        const fallback = notice.querySelector<HTMLElement>('.error-feedback-fallback')!;
        expect(fallback).not.toBeNull();
        expect(fallback.textContent).not.toContain('Help');

        const summary = fallback.querySelector<HTMLTextAreaElement>('.error-feedback-fallback-summary')!;
        expect(summary.readOnly).toBe(true);
        expect(summary.value).toContain(`Incident ID: ${origId}`);
        expect(summary.value).toContain('Component: link');
        expect(summary.value).toContain('Reason: operationFailed');
        // Never leak document text, URLs, paths, or raw error messages!
        expect(summary.value).not.toContain('Secret Link');
        expect(summary.value).not.toContain('private.example.invalid');
        expect(summary.value).not.toContain('native bridge offline');

        // Clipboard failure selects the summary textarea and updates live status.
        Object.defineProperty(navigator, 'clipboard', {
            configurable: true,
            value: { writeText: jest.fn().mockRejectedValue(new Error('denied')) },
        });
        const selectSpy = jest.spyOn(summary, 'select');
        fallback.querySelector<HTMLButtonElement>('.error-feedback-fallback-copy')!.click();
        await new Promise(r => setTimeout(r, 0));
        expect(selectSpy).toHaveBeenCalled();
        expect(fallback.querySelector('.error-feedback-fallback-status')?.textContent).toContain('Copy failed');

        // Bridge recovers -> clicking Retry uses the EXACT original incident ID and clears fallback!
        bridgeShouldFail = false;
        fallback.querySelector<HTMLButtonElement>('.error-feedback-fallback-retry')!.click();
        expect(calls.some(c => c.action === 'report' && c.id === origId && c.generation === 'gen-w12-08')).toBe(true);
        expect(notice.querySelector('.error-feedback-fallback')).toBeNull();
    });

    test('W12-09: broken literal data-URI images and SVG data children expose source-oriented primary recovery without folder access', async () => {
        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };

        // 1. App context: literal data URI image + inlined local file with provenance
        await window.renderMarkdown(
            '![Literal](data:image/png;base64,INVALID)\n\n![Local](pic.png)\n\n<svg viewBox="0 0 10 10"><image href="data:image/png;base64,BADSVG"/></svg>',
            {
                context: 'app',
                documentGeneration: 'gen-w12-09-app',
                canChooseImageFolder: true,
                imageData: { 'pic.png': 'data:image/png;base64,LOCALBROKEN' },
            }
        );
        const imgs = document.querySelectorAll<HTMLImageElement>('#markdown-preview img');
        const svgImg = document.querySelector('#markdown-preview svg image')!;
        imgs[0].dispatchEvent(new Event('error'));
        imgs[1].dispatchEvent(new Event('error'));
        svgImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));

        // Literal data-URI img -> Open in Editor (invalidInput), NEVER Choose Image Folder!
        expect(imgs[0].dataset.imageProvenance).toBe('embedded');
        expect(imgs[0].dataset.chooseImageFolder).toBeUndefined();
        const region0 = imgs[0].closest('.error-feedback-region')!;
        const recover0 = region0.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        expect(recover0).not.toBeNull();
        expect(recover0.textContent).toBe('Open in Editor');
        recover0.click();
        expect(feedbackPost.mock.calls.some(c => c[0]?.action === 'recover' && c[0]?.kind === 'images' && c[0]?.reason === 'invalidInput')).toBe(true);

        // Inlined local file with provenance -> still Choose Image Folder!
        expect(imgs[1].dataset.imageProvenance).toBe('local');
        expect(imgs[1].dataset.chooseImageFolder).toBe('true');
        const region1 = imgs[1].closest('.error-feedback-region')!;
        expect(region1.querySelector('[data-feedback-action="recover"]')?.textContent).toBe('Choose Image Folder…');

        // Broken data-backed SVG child -> outer SVG gets embedded provenance and primary recovery!
        const outerSvg = svgImg.closest('svg')!;
        expect(outerSvg.getAttribute('data-image-provenance')).toBe('embedded');
        const svgRegion = outerSvg.closest('.error-feedback-region')!;
        expect(svgRegion.querySelector('[data-feedback-action="recover"]')?.textContent).toBe('Open in Editor');

        // 2. Quick Look context: offers Open in FluxMarkdown!
        await window.renderMarkdown('![Literal](data:image/png;base64,INVALID)', {
            context: 'quicklook',
            documentGeneration: 'gen-w12-09-ql',
            canOpenInHostApp: true,
        });
        const qlImg = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        qlImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        const qlRecover = qlImg.closest('.error-feedback-region')!.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        expect(qlRecover.textContent).toBe('Open in FluxMarkdown');
    });

    test('W12-10: Diagram Focus skips a[href][tabindex="-1"] on both Tab and Shift+Tab and traps focus', () => {
        const preview = document.getElementById('markdown-preview')!;
        const svgData = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50"><rect width="100" height="50"/></svg>');
        preview.innerHTML = `<p><a id="neg-link" href="https://example.com" tabindex="-1"><img class="svg-image" src="${svgData}" width="100" height="50" alt="chart"/></a></p>`;
        const zoom = installSVGZoom(preview);
        const host = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
        expect(openDiagramFocus(host)).toBe(true);

        const dialog = document.getElementById('diagram-focus')!;
        // Give jsdom elements non-empty client rects so visibility filter treats them as visible.
        dialog.querySelectorAll('*').forEach(el => {
            (el as HTMLElement).getClientRects = () => [new DOMRect(0, 0, 20, 20)] as unknown as DOMRectList;
        });

        const anchor = dialog.querySelector<HTMLAnchorElement>('#neg-link')!;
        const viewport = dialog.querySelector<HTMLElement>('.svg-image-viewport')!;
        const buttons = Array.from(dialog.querySelectorAll<HTMLButtonElement>('.focus-toolbar button'));
        expect(anchor.getAttribute('tabindex')).toBe('-1');

        // Shift+Tab from first button MUST wrap to viewport (the last tabbable element), NOT the tabindex="-1" anchor!
        buttons[0].focus();
        const shiftTab = new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true });
        document.dispatchEvent(shiftTab);
        expect(shiftTab.defaultPrevented).toBe(true);
        expect(document.activeElement).toBe(viewport);
        expect(document.activeElement).not.toBe(anchor);

        // Forward Tab from viewport MUST wrap back to first button!
        const forwardTab = new KeyboardEvent('keydown', { key: 'Tab', shiftKey: false, bubbles: true, cancelable: true });
        document.dispatchEvent(forwardTab);
        expect(forwardTab.defaultPrevented).toBe(true);
        expect(document.activeElement).toBe(buttons[0]);

        closeDiagramFocus({ restoreState: false });
        zoom();
    });

    test('W12-11: math-input-limit displays localized inline guidance across all 6 locales distinguishing expression vs document limits', async () => {
        const bigPayload = 'x'.repeat(MATH_LIMITS.expressionBytes + 1);
        const partitioned = partitionMathSources([
            { id: 'expr-1', raw: `$${bigPayload}$`, payload: bigPayload, display: false, firstLine: 1, lastLine: 1 },
        ]);
        expect(partitioned.limitKinds['expr-1']).toBe('expression');

        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };

        for (const lang of ALL_LOCALES) {
            await window.renderMarkdown(`$${bigPayload}$`, {
                context: 'app',
                uiLanguage: lang,
                documentGeneration: `gen-w12-11-${lang}`,
            });
            await new Promise(r => setTimeout(r, 10));
            const mathEl = document.querySelector('#markdown-preview .math-input-limit')!;
            expect(mathEl).not.toBeNull();
            expect(mathEl.getAttribute('data-math-limit-kind')).toBe('expression');
            expect(mathEl.textContent).toContain(bigPayload.slice(0, 64));
            const hint = mathEl.closest('.error-feedback-region')!.querySelector('.error-feedback-hint')!;
            expect(hint).not.toBeNull();
            expect(hint.textContent?.trim().length).toBeGreaterThan(10);
            expect(feedbackPost.mock.calls.some(c => c[0]?.reason === 'mathLimit')).toBe(true);
        }

        // Document-limit attribute renders the distinct document-limit guidance.
        const mathEl = document.querySelector('#markdown-preview .math-input-limit')!;
        const exprText = mathEl.closest('.error-feedback-region')!.querySelector('.error-feedback-hint')!.textContent;
        mathEl.setAttribute('data-math-limit-kind', 'document');
        await new Promise(r => setTimeout(r, 10));
        const docText = mathEl.closest('.error-feedback-region')!.querySelector('.error-feedback-hint')!.textContent;
        expect(docText).not.toBe(exprText);
    });

    test('W12-12: reading restoration distinguishes supplementary Unicode characters (😀 vs 😁)', async () => {
        await window.renderMarkdown('Intro\n\nProgress 😀\n\nEnd', { context: 'app', documentId: 'doc-emoji' });
        const preview = document.getElementById('markdown-preview')!;
        const ps = Array.from(preview.querySelectorAll<HTMLElement>('p'));
        ps.forEach((p, idx) => {
            p.getBoundingClientRect = () => new DOMRect(0, idx * 100, 500, 40);
        });
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 500, 400);
        // Make `Progress 😀` the captured reading block (top > reading-controls threshold).
        ps[0].getBoundingClientRect = () => new DOMRect(0, -100, 500, 40);
        ps[1].getBoundingClientRect = () => new DOMRect(0, 120, 500, 40);
        const saved = captureReadingState();
        expect(saved.sourceLine).toBe(3);

        // Insert `Progress 😁` at line 3, pushing `Progress 😀` down to line 5!
        await window.renderMarkdown('Intro\n\nProgress 😁\n\nProgress 😀\n\nEnd', { context: 'app', documentId: 'doc-emoji' });
        const updatedPs = Array.from(preview.querySelectorAll<HTMLElement>('p'));
        updatedPs.forEach(p => {
            p.getClientRects = () => [new DOMRect(0, 0, 500, 40)] as unknown as DOMRectList;
        });
        updatedPs[0].getBoundingClientRect = () => new DOMRect(0, 0, 500, 40);
        updatedPs[1].getBoundingClientRect = () => new DOMRect(0, 100, 500, 40); // Progress 😁 (line 3)
        updatedPs[2].getBoundingClientRect = () => new DOMRect(0, 500, 500, 40); // Progress 😀 (line 5)
        updatedPs[3].getBoundingClientRect = () => new DOMRect(0, 600, 500, 40);
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 500, 700);

        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        expect(restoreReadingState(saved)).toBe(true);
        // Should scroll to `Progress 😀` (top=500 -> delta=500-120=380), NOT `Progress 😁` (top=100 -> delta=-20)!
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 380 }));
    });

    test('W12-13: computeImageSignature memoizes shared asset IDs and ordinary renders skip image signature scanning', async () => {
        let assetReads = 0;
        const payload = 'A'.repeat(2048);
        const imageAssets: Record<string, string> = {};
        Object.defineProperty(imageAssets, 'asset-1', {
            enumerable: true,
            get() {
                assetReads++;
                return payload;
            },
        });
        const imageAliases: Record<string, string> = {};
        for (let i = 0; i < 64; i++) imageAliases[`img-${i}.svg`] = 'asset-1';

        const sig1 = computeImageSignature({ imageAssets, imageAliases });
        expect(assetReads).toBe(1);
        expect(sig1).toContain('a:img-0.svg=');
        expect(sig1).toContain('a:img-63.svg=');

        // Changing imageData still changes signature.
        const sig2 = computeImageSignature({ imageAssets, imageAliases, imageData: { 'extra.png': 'B' } });
        expect(sig2).not.toBe(sig1);

        // Ordinary App render (Follow disabled) does NOT read imageAssets for Follow signature at all!
        assetReads = 0;
        await window.renderMarkdown('# Plain text with no images', {
            context: 'app',
            imageAssets,
            imageAliases,
        });
        expect(assetReads).toBe(0);
    });

    test('W12-14: compact Finder pane suppresses first-run toast without consuming storage key, and promotion to Quick Look shows it', () => {
        jest.useFakeTimers();
        localStorage.clear();
        window.__fluxContext = 'finder';
        document.documentElement.setAttribute('data-context', 'finder');

        const overlay = new HelpOverlay();
        jest.advanceTimersByTime(2000);
        expect(document.getElementById('help-toast')).toBeNull();
        expect(localStorage.getItem('fluxmd-help-shown-v1')).toBeNull();

        // Promote to expanded Quick Look -> toast becomes eligible and mounts after 1.5s, persisting key ONLY on display.
        window.__fluxContext = 'quicklook';
        document.documentElement.setAttribute('data-context', 'quicklook');
        overlay.refreshLanguage();
        jest.advanceTimersByTime(500);
        // Still pending before 1.5s: key not yet consumed!
        expect(localStorage.getItem('fluxmd-help-shown-v1')).toBeNull();

        // If disposed/cancelled before timer fires, key stays unconsumed!
        overlay.dispose();
        expect(localStorage.getItem('fluxmd-help-shown-v1')).toBeNull();

        // New eligible instance completes timer -> mounts toast and persists key.
        const overlay2 = new HelpOverlay();
        jest.advanceTimersByTime(1500);
        expect(document.getElementById('help-toast')).not.toBeNull();
        expect(localStorage.getItem('fluxmd-help-shown-v1')).toBe('1');
        overlay2.dispose();
    });

    test('Q12-21 / Q16-12: Quick Look inline Report and Review tooltips/aria-descriptions match their actual transports across all 6 locales', async () => {
        await window.renderMarkdown('![Missing](missing.png)', {
            context: 'quicklook',
            uiLanguage: 'en',
            documentGeneration: 'gen-q12-21',
        });
        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        img.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));

        const region = img.closest('.error-feedback-region')!;
        const trigger = region.querySelector<HTMLButtonElement>('.error-feedback-trigger')!;
        const inspect = region.querySelector<HTMLButtonElement>('.error-feedback-inspect')!;
        expect(trigger.title).toContain('GitHub');
        expect(trigger.title).not.toContain('FluxMarkdown');
        expect(trigger.getAttribute('aria-description')).toBe(trigger.title);
        expect(inspect.title).toContain('FluxMarkdown');
        expect(inspect.title).toContain('review');
        expect(inspect.getAttribute('aria-description')).toBe(inspect.title);

        for (const lang of ALL_LOCALES) {
            window.__fluxLang = lang;
            const { refreshErrorFeedbackLanguage } = await import('../src/error-feedback');
            refreshErrorFeedbackLanguage();
            expect(trigger.title).toContain('GitHub');
            expect(trigger.title).not.toContain('FluxMarkdown');
            expect(trigger.getAttribute('aria-description')).toBe(trigger.title);
            expect(inspect.title).toContain('FluxMarkdown');
            expect(inspect.getAttribute('aria-description')).toBe(inspect.title);
        }
    });
});
