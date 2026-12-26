/**
 * Comprehensive regression tests for Codex Astra Max 6.3 Round 3 Web Renderer Audit (R01-R25).
 */

import fs from 'fs';
import path from 'path';
import { TextEncoder, TextDecoder } from 'util';

let mermaidDelayRelease: (() => void) | null = null;
let mermaidShouldDelay = false;
const mockMermaidInit = jest.fn();
const mockMermaidRender = jest.fn(async (id: string) => {
    if (mermaidShouldDelay) {
        mermaidShouldDelay = false;
        await new Promise<void>(resolve => { mermaidDelayRelease = resolve; });
    }
    return { svg: `<svg data-id="${id}" viewBox="0 0 100 50"><rect width="100" height="50"/></svg>` };
});
jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mockMermaidInit(...args),
        render: (id: string) => mockMermaidRender(id),
    },
}));

import { closeDiagramFocus, openDiagramFocus } from '../src/diagram-focus';
import { installMermaidLayout } from '../src/mermaid-layout';
import { waitForExportReady, prepareExport } from '../src/export-readiness';
import { SearchEngine, mapMatchesToSegments } from '../src/search';
import { installSelectionCopy } from '../src/selection-copy';
import { blockCopyResult } from '../src/block-copy';
import { installErrorFeedback, setFeedbackGeneration } from '../src/error-feedback';
import { captureReadingState, restoreReadingState, updateNavigation } from '../src/reading-state';
import { ReadingStatus } from '../src/reading-status';
import { TableOfContents } from '../src/table-of-contents';
import { buildHeadingTree } from '../src/outline';
import { BlockquoteCollapse } from '../src/blockquote-collapse';
import { HelpOverlay } from '../src/help-overlay';
import { renderVegaDiagrams } from '../src/diagram-engines';

function setupFullShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar"></div>
            <div id="collapse-btn-container"></div>
        </div>
        <div id="reading-status"></div>
        <div id="toc-container"></div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <div id="markdown-preview" class="markdown-body"></div>
        </div>
        <div id="loading-status"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-line-numbers');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('dir');
    document.documentElement.removeAttribute('lang');
}

describe('Codex Round 3 Web Renderer Regressions (R01-R25)', () => {
    beforeAll(async () => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
        if (typeof Element.prototype.scrollTo !== 'function') {
            Element.prototype.scrollTo = jest.fn();
        }
        if (typeof Element.prototype.scrollIntoView !== 'function') {
            Element.prototype.scrollIntoView = jest.fn();
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setupFullShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
            },
        };
        await import('../src/index');
    });

    beforeEach(() => {
        closeDiagramFocus();
        window.hideHelp?.();
        window.hideSearch?.();
        setupFullShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
            },
        };
    });

    test('R01: Source View print uses wrapping row-aligned layout with gutter on/off and print.css disables horizontal clipping', () => {
        const longLine = 'start: ' + 'abcdefghij '.repeat(35) + 'LAST_TOKEN';
        const src = `${longLine}\nZ_End`;

        // Gutter off
        window.renderSource(src, 'light', '', { context: 'app', showLineNumbers: false });
        const preview = document.getElementById('markdown-preview')!;
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelector('.source-print-wrap')).not.toBeNull();
        expect(preview.querySelectorAll('.source-print-row')).toHaveLength(2);
        expect(preview.querySelectorAll('.source-print-num')).toHaveLength(0);
        expect(preview.querySelectorAll('.source-print-code')[0].textContent).toContain('LAST_TOKEN');
        expect(preview.querySelectorAll('.source-print-code')[1].textContent).toBe('Z_End');
        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.source-diff-wrap')).not.toBeNull();

        // Gutter on
        window.renderSource(src, 'dark', '', { context: 'app', showLineNumbers: true });
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelectorAll('.source-print-num').length).toBe(2);
        expect(Array.from(preview.querySelectorAll('.source-print-num')).map(el => el.textContent)).toEqual(['1', '2']);
        window.dispatchEvent(new Event('afterprint'));

        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).toContain('.source-print-wrap');
        expect(printCss).toContain('.source-print-code');
        expect(printCss).toContain('white-space: pre-wrap');
        expect(printCss).toContain('overflow-wrap: anywhere');
    });

    test('R02: Source View print preserves TSV truncation and empty notices identically to HTML export', () => {
        const tsv = 'col1\tcol2\nrow1\tval1\npartial';
        window.renderSource(tsv, 'light', '', {
            context: 'app',
            format: 'tsv',
            isTruncated: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.tsv-truncated')).not.toBeNull();

        window.dispatchEvent(new Event('beforeprint'));
        const printNotice = preview.querySelector('.tsv-truncated');
        expect(printNotice).not.toBeNull();
        expect(preview.querySelector('pre')?.textContent).toBe(tsv);
        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.tsv-truncated')).not.toBeNull();

        // HTML export also retains the notice.
        const exported = window.exportHTML();
        expect(exported).toContain('tsv-truncated');
    });

    test('R03 & R18: SVG image readiness waits for pending local-md loads, restores lazy attrs on early error, and exposes outer SVG feedback + folder recovery', async () => {
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };

        await window.renderMarkdown(
            '<img src="https://example.invalid/ok.png" loading="lazy">\n\n<svg width="64" height="64"><image href="icon.png" width="64" height="64"/></svg>',
            {
                context: 'app',
                baseUrl: '/docs',
                renderVersion: 3,
                documentGeneration: 'gen-svg-r03',
                canChooseImageFolder: true,
            }
        );

        const preview = document.getElementById('markdown-preview')!;
        const htmlImg = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(htmlImg, 'complete', { value: true, configurable: true });
        Object.defineProperty(htmlImg, 'naturalWidth', { value: 10, configurable: true });
        const svgImg = preview.querySelector('svg image')!;
        const outerSvg = preview.querySelector('svg')!;

        // 1. Readiness stays pending until svgImg fires load (does not succeed prematurely).
        let settled = false;
        const readyPromise = waitForExportReady(2000).then(() => { settled = true; });
        await new Promise(r => setTimeout(r, 20));
        expect(settled).toBe(false);
        // Lazy attribute temporarily switched to eager during wait.
        expect(htmlImg.getAttribute('loading')).toBe('eager');

        svgImg.dispatchEvent(new Event('load'));
        await readyPromise;
        expect(settled).toBe(true);
        // Lazy attribute restored on completion.
        expect(htmlImg.getAttribute('loading')).toBe('lazy');

        // 2. When an SVG image fails, outer SVG gets owned error marker, folder recovery attr, and feedback controls,
        //    AND an early failure in waitForExportReady still restores htmlImg loading="lazy".
        svgImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(outerSvg.classList.contains('svg-image-load-failed')).toBe(true);
        expect(outerSvg.getAttribute('data-choose-image-folder')).toBe('true');
        expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
            action: 'record',
            kind: 'images',
            generation: 'gen-svg-r03',
            reason: 'resourceUnavailable',
        }));
        const region = outerSvg.closest('.error-feedback-region');
        expect(region).toBeInstanceOf(HTMLElement);
        const inspectBtn = region!.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]');
        const recoverBtn = region!.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(inspectBtn).toBeInstanceOf(HTMLButtonElement);
        expect(recoverBtn).toBeInstanceOf(HTMLButtonElement);
        const recordCall = feedback.mock.calls.find(c => c[0]?.action === 'record')?.[0];
        expect(recordCall?.id).toBeTruthy();
        inspectBtn!.click();
        expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
            action: 'inspect',
            kind: 'images',
            generation: 'gen-svg-r03',
            id: recordCall.id,
        }));

        const prep = await prepareExport(() => waitForExportReady(2000));
        expect(prep).toMatchObject({ status: 'image' });
        expect(htmlImg.getAttribute('loading')).toBe('lazy');

        // 3. Clearing the error on load removes outer SVG error class and feedback controls.
        svgImg.dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 0));
        expect(outerSvg.classList.contains('svg-image-load-failed')).toBe(false);
        expect(outerSvg.closest('.error-feedback-region')).toBeNull();
    });

    test('R05: Quick Look selection copy negative acknowledgment and oversized error emit feedback under production requireOwned scanner', async () => {
        const copy = jest.fn();
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.selectionCopy = { postMessage: copy };
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };

        const previousRects = Object.getOwnPropertyDescriptor(Range.prototype, 'getClientRects');
        Object.defineProperty(Range.prototype, 'getClientRects', {
            configurable: true,
            value: () => [{ left: 0, right: 100, top: 0, bottom: 20 }],
        });

        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<p>Selectable text</p>';
        setFeedbackGeneration('gen-sel-r05');
        const stopFeedback = installErrorFeedback(root, { requireOwned: true });
        const dispose = installSelectionCopy(root, 'gen-sel-r05', { context: 'quicklook', selectionCopy: true });
        try {
            const range = document.createRange();
            range.selectNodeContents(root.querySelector('p')!);
            const selection = window.getSelection()!;
            selection.removeAllRanges();
            selection.addRange(range);

            window.copyQuickLookSelection?.('plain');
            expect(copy).toHaveBeenCalledTimes(1);
            const { id, generation } = copy.mock.calls[0][0];
            blockCopyResult(id, generation, false);
            await Promise.resolve();
            await Promise.resolve();

            const toolbar = root.querySelector<HTMLElement>('.selection-copy-tools')!;
            expect(toolbar.dataset.copyState).toBe('error');
            const inspectBtn = toolbar.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]');
            expect(inspectBtn).not.toBeNull();
            expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
                action: 'record',
                kind: 'copy',
                generation: 'gen-sel-r05',
            }));
            inspectBtn!.click();
            expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
                action: 'inspect',
                kind: 'copy',
                generation: 'gen-sel-r05',
            }));

            // W33: Oversized selection (> 4 MiB UTF-8) in a fresh generation skips bridge write,
            // surfaces an owned failure with inspectable feedback, and offers NO Retry button.
            dispose();
            copy.mockClear();
            feedback.mockClear();
            setFeedbackGeneration('gen-sel-r05-oversized');
            const disposeBig = installSelectionCopy(root, 'gen-sel-r05-oversized', { context: 'quicklook', selectionCopy: true });
            try {
                const existingP = root.querySelector('p')!;
                existingP.textContent = 'x'.repeat(4 * 1024 * 1024 + 64);
                const bigRange = document.createRange();
                bigRange.selectNodeContents(existingP);
                selection.removeAllRanges();
                selection.addRange(bigRange);

                window.copyQuickLookSelection?.('plain');
                await Promise.resolve();
                await Promise.resolve();

                expect(copy).not.toHaveBeenCalled();
                const bigToolbar = root.querySelector<HTMLElement>('.selection-copy-tools')!;
                expect(bigToolbar.dataset.copyState).toBe('error');
                expect(bigToolbar.querySelector('.block-copy-error')).not.toBeNull();
                const bigInspectBtn = bigToolbar.querySelector<HTMLButtonElement>('[data-feedback-action="inspect"]');
                expect(bigInspectBtn).not.toBeNull();
                const buttons = Array.from(bigToolbar.querySelectorAll('button'));
                expect(buttons.some(b => /retry/i.test(b.textContent || ''))).toBe(false);
                expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
                    action: 'record',
                    kind: 'copy',
                    generation: 'gen-sel-r05-oversized',
                }));
                bigInspectBtn!.click();
                expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
                    action: 'inspect',
                    kind: 'copy',
                    generation: 'gen-sel-r05-oversized',
                }));
            } finally {
                disposeBig();
            }
        } finally {
            dispose();
            stopFeedback();
            if (previousRects) Object.defineProperty(Range.prototype, 'getClientRects', previousRects);
            else Reflect.deleteProperty(Range.prototype, 'getClientRects');
        }
    });

    test('R06: completed zero-width 2x srcset image that decodes cleanly passes export readiness while broken image fails', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<img srcset="tiny.png 2x" src="tiny.png">';
        const img = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img, 'complete', { value: true, configurable: true });
        Object.defineProperty(img, 'naturalWidth', { value: 0, configurable: true });
        Object.defineProperty(img, 'naturalHeight', { value: 0, configurable: true });
        img.decode = jest.fn().mockResolvedValue(undefined);

        const okPrep = await prepareExport(() => waitForExportReady(1000));
        expect(okPrep).toEqual({ status: 'ready' });
        expect(img.decode).toHaveBeenCalled();

        // Broken image whose decode rejects fails export readiness with typed status 'image'.
        img.decode = jest.fn().mockRejectedValue(new Error('Invalid image'));
        const failPrep = await prepareExport(() => waitForExportReady(1000));
        expect(failPrep).toMatchObject({ status: 'image' });
    });

    test('R07: preannouncing feedback generation B invalidates in-flight render A so A cannot record errors under B', async () => {
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };

        window.setFeedbackGeneration('gen-A');
        // Render A starts without documentGeneration (app preannounce path) containing invalid math.
        const renderA = window.renderMarkdown('$$\\undefinedmacro{1}$$', { context: 'app' });
        // Before render A commits, host preannounces gen-B.
        window.setFeedbackGeneration('gen-B');
        await renderA;
        await new Promise(r => setTimeout(r, 10));

        // Render A must NOT have recorded any error under gen-B.
        expect(feedback).not.toHaveBeenCalledWith(expect.objectContaining({ generation: 'gen-B' }));

        // Now render B with clean content commits gen-B cleanly.
        await window.renderMarkdown('# Clean B', { context: 'app', documentGeneration: 'gen-B' });
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(feedback).not.toHaveBeenCalledWith(expect.objectContaining({ generation: 'gen-B' }));
    });

    test('R09: Follow invalidates incremental reuse when scheme-backed srcset changes version despite data-URI src fallback', async () => {
        const baseDoc = '<img src="data:image/png;base64,iVBORw0KGgo=" srcset="chart.png 1x">\n\nLine 1';
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            baseUrl: '/docs',
            renderVersion: 1,
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            baseUrl: '/docs',
            renderVersion: 1,
        });
        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        expect(img.getAttribute('srcset')).toBe('local-md:///docs/chart.png?v=1 1x');

        // Same version -> incremental accepted.
        const sameVer = await window.renderMarkdown('\n\nLine 2', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: baseDoc.length,
            baseUrl: '/docs',
            renderVersion: 1,
        });
        expect(sameVer && 'needsFullRender' in sameVer && sameVer.needsFullRender).toBeFalsy();

        // Version bumped -> must request full render instead of keeping ?v=1!
        const bumpedVer = await window.renderMarkdown('\n\nLine 3', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: (baseDoc + '\n\nLine 2').length,
            baseUrl: '/docs',
            renderVersion: 2,
        });
        expect(bumpedVer).toEqual({ needsFullRender: true });
        window.setQuickLookFollow(false);
    });

    test('R10: navigating to a heading inside a collapsed quote expands the quote first and TOC skips hidden headings', async () => {
        await window.renderMarkdown('# Top\n\n> ## Detail\n> Hidden body\n\n[Go](#detail)', {
            context: 'app',
            collapseBlockquotes: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        const detail = preview.querySelector<HTMLElement>('#detail')!;
        expect(quote.style.display).toBe('none');

        // Give preview non-zero layout height and return empty rects when hidden.
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
        detail.getClientRects = () => (quote.style.display === 'none' ? [] : [new DOMRect(0, 100, 200, 24)]) as unknown as DOMRectList;

        // navigateDocumentPosition expands the collapsed quote and succeeds.
        expect(window.navigateDocumentPosition({ anchor: 'detail' })).toBe(true);
        expect(quote.style.display).not.toBe('none');

        // Author-hidden heading stays hidden and returns false.
        // Place it BEFORE Detail in DOM order with top=50 (above threshold) so an unfiltered
        // TOC loop WOULD select it instead of #top (W31).
        const authorHidden = document.createElement('h2');
        authorHidden.id = 'author-hidden';
        authorHidden.style.display = 'none';
        authorHidden.getClientRects = () => [] as unknown as DOMRectList;
        const topHeading = preview.querySelector<HTMLElement>('#top')!;
        topHeading.insertAdjacentElement('afterend', authorHidden);
        expect(window.navigateDocumentPosition({ anchor: 'author-hidden' })).toBe(false);

        // TOC active heading ignores hidden headings (0 client rects).
        const toc = new TableOfContents('toc-container');
        topHeading.getClientRects = () => [new DOMRect(0, 10, 200, 24)] as unknown as DOMRectList;
        topHeading.getBoundingClientRect = () => new DOMRect(0, 10, 200, 24);
        authorHidden.getBoundingClientRect = () => new DOMRect(0, 50, 200, 24);
        detail.getBoundingClientRect = () => new DOMRect(0, 600, 200, 24);
        toc.render(buildHeadingTree([
            { level: 1, text: 'Top', id: 'top', children: [] },
            { level: 2, text: 'Author Hidden', id: 'author-hidden', children: [] },
            { level: 2, text: 'Detail', id: 'detail', children: [] },
        ]));
        await new Promise(r => setTimeout(r, 40));
        window.dispatchEvent(new Event('scroll'));
        await new Promise(r => setTimeout(r, 40));
        const activeLink = document.querySelector<HTMLElement>('#toc-container .toc-link.active');
        expect(activeLink?.getAttribute('href')).toBe('#top');
        toc.dispose();
    });

    test('R11: Preview -> Source -> Preview preserves exact reading position for both headings and intervening prose', async () => {
        const sections = Array.from({ length: 30 }, (_, i) => `## Title ${i + 1}\n\nParagraph body ${i + 1}.`).join('\n\n');
        await window.renderMarkdown(sections, { context: 'app', documentId: 'doc-r11' });

        // Stub element geometry so Title 20 sits right at reading margin (top = 90) and Paragraph 20 sits at 120.
        const preview = document.getElementById('markdown-preview')!;
        const blocks = Array.from(preview.children) as HTMLElement[];
        blocks.forEach((el, idx) => {
            const top = (idx - 38) * 30 + 90; // idx 38 = Title 20, idx 39 = Paragraph 20
            el.getBoundingClientRect = () => new DOMRect(0, top, 600, 24);
        });

        const previewSnap = captureReadingState();
        expect(previewSnap.id).toBe('title-20');
        expect(previewSnap.sourceLine).toBeGreaterThan(50);

        // Switch to Source View and verify Source capture targets the nested .source-diff-line row (NOT wrapper index 0!).
        window.renderSource(sections, 'light', '', { context: 'app', documentId: 'doc-r11', readingState: previewSnap });
        const sourceRows = Array.from(preview.querySelectorAll<HTMLElement>('.source-diff-line'));
        const titleRowIdx = sourceRows.findIndex(r => r.id === 'title-20');
        expect(titleRowIdx).toBeGreaterThan(40);
        // Simulate Title 20's prose paragraph row at reading margin (2 lines below heading).
        const proseRowIdx = titleRowIdx + 2;
        sourceRows.forEach((row, idx) => {
            const top = (idx - proseRowIdx) * 20 + 90;
            row.getBoundingClientRect = () => new DOMRect(0, top, 600, 18);
        });
        const sourceSnap = captureReadingState();
        expect(sourceSnap.index).toBe(proseRowIdx);
        expect(sourceSnap.sourceLine).toBe(proseRowIdx + 1);

        // Return to Preview View and verify restoreReadingState resolves Paragraph 20 via sourceLine!
        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        await window.renderMarkdown(sections, { context: 'app', documentId: 'doc-r11' });
        const previewBlocks2 = Array.from(preview.children) as HTMLElement[];
        previewBlocks2.forEach((el, idx) => {
            el.getBoundingClientRect = () => new DOMRect(0, idx * 100, 600, 24);
        });
        const targetPara = previewBlocks2.find(el => Number(el.getAttribute('data-source-line')) === sourceSnap.sourceLine)!;
        expect(targetPara.textContent).toContain('Paragraph body 20');
        restoreReadingState(sourceSnap);
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({
            top: targetPara.getBoundingClientRect().top - sourceSnap.top,
        }));
    });

    test('R12: native window.showSearch and window.toggleSearch do not steal focus behind Help or Diagram Focus modals', async () => {
        await window.renderMarkdown('# Modal Guard\n\n```mermaid\ngraph TD; A-->B\n```', { context: 'app' });

        // 1. Help modal open
        window.showHelp();
        const closeHelpBtn = document.getElementById('help-overlay-close')!;
        closeHelpBtn.focus();
        expect(document.activeElement).toBe(closeHelpBtn);

        window.toggleSearch();
        window.showSearch();
        expect(document.activeElement).toBe(closeHelpBtn);
        expect(document.getElementById('search-container')!.style.display).toBe('none');
        window.hideHelp();

        // 2. Diagram Focus modal open
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        if (!host.querySelector('svg')) host.innerHTML = '<svg viewBox="0 0 100 50"><text>Hi</text></svg>';
        const disposeMermaid = installMermaidLayout(document.getElementById('markdown-preview')!);
        expect(openDiagramFocus(host)).toBe(true);
        const closeFocusBtn = document.querySelector<HTMLElement>('#diagram-focus .focus-toolbar button:last-child')!;
        closeFocusBtn.focus();

        window.toggleSearch();
        window.showSearch();
        expect(document.activeElement).toBe(closeFocusBtn);
        closeDiagramFocus();
        disposeMermaid();
    });

    test('R13: history Back/Forward buttons keep #reading-controls visible when no headings or quotes exist', async () => {
        await window.renderMarkdown('Just a short paragraph with no headings.', { context: 'app', documentId: 'short-doc' });
        const controls = document.getElementById('reading-controls')!;
        expect(controls.hidden).toBe(true);

        window.updateReadingNavigation(true, false);
        expect(controls.hidden).toBe(false);
        const backBtn = document.querySelector<HTMLButtonElement>('#reading-navigation button')!;
        expect(backBtn.disabled).toBe(false);

        window.updateReadingNavigation(false, false);
        expect(controls.hidden).toBe(true);
    });

    test('R14: resetDocumentSurface and TSV source clear BlockquoteCollapse state and hide its toggle button', async () => {
        await window.renderMarkdown('> Quoted text\n\nNormal text', { context: 'quicklook', collapseBlockquotes: true });
        const slot = document.getElementById('collapse-btn-container')!;
        expect(slot.hidden).toBe(false);

        window.resetDocumentSurface();
        expect(slot.hidden).toBe(true);

        await window.renderMarkdown('> Another quote', { context: 'quicklook', collapseBlockquotes: true });
        expect(slot.hidden).toBe(false);
        window.renderSource('a\tb\n1\t2', 'light', '', { context: 'quicklook', format: 'tsv' });
        expect(slot.hidden).toBe(true);
    });

    test('R16: applyVegaThemeConfig applies dark foreground defaults while respecting explicit author colors', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `<pre class="hljs"><code class="language-vega">{"width":100,"height":40,"marks":[{"type":"text"}]}</code></pre>`;
        const vegaMod = await import('vega');
        const parseSpy = jest.spyOn(vegaMod, 'parse');
        try {
            await renderVegaDiagrams([preview], 'dark', () => true, () => {});
            expect(parseSpy).toHaveBeenCalled();
            const parsedSpec = parseSpy.mock.calls[0][0] as { config: Record<string, unknown> };
            expect(parsedSpec.config.background).toBe('#0d1117');
            expect((parsedSpec.config.text as { fill: string }).fill).toBe('#e6edf3');
            expect((parsedSpec.config.axis as { labelColor: string }).labelColor).toBe('#e6edf3');
            expect((parsedSpec.config.title as { color: string }).color).toBe('#e6edf3');

            // Explicit author background preserves author choice without forcing light-on-light text.
            parseSpy.mockClear();
            preview.innerHTML = `<pre class="hljs"><code class="language-vega">{"background":"#ffffff","marks":[{"type":"text"}]}</code></pre>`;
            await renderVegaDiagrams([preview], 'dark', () => true, () => {});
            const customSpec = parseSpy.mock.calls[0][0] as { background?: string; config?: { text?: unknown } };
            expect(customSpec.background).toBe('#ffffff');
            expect(customSpec.config?.text).toBeUndefined();
        } finally {
            parseSpy.mockRestore();
        }
    });

    test('R17: SearchEngine scans fragmented inline elements in linear O(N) time instead of O(N^2)', () => {
        // W32: Count segment visits directly in mapMatchesToSegments across 10x input growth
        // so an O(N^2) regression (~100x growth) deterministically fails regardless of CPU speed.
        const measure = (count: number) => {
            const segments = Array.from({ length: count }, (_, i) => ({
                textNode: document.createTextNode('a'),
                start: i,
                end: i + 1,
            }));
            const ranges = Array.from({ length: count }, (_, i) => ({ startOffset: i, endOffset: i + 1 }));
            const stats = { segmentVisits: 0 };
            const mapped = mapMatchesToSegments(segments, ranges, stats);
            expect(mapped).toHaveLength(count);
            return stats.segmentVisits;
        };
        const smallVisits = measure(200);
        const largeVisits = measure(2000);
        expect(smallVisits).toBeLessThanOrEqual(200 * 3);
        expect(largeVisits).toBeLessThanOrEqual(2000 * 3);
        expect(largeVisits / smallVisits).toBeLessThanOrEqual(12);

        // Verify spanning matches across multiple inline segments map accurately.
        const segA = document.createTextNode('te');
        const segB = document.createTextNode('st');
        const segC = document.createTextNode('ing');
        const spanMapped = mapMatchesToSegments(
            [
                { textNode: segA, start: 0, end: 2 },
                { textNode: segB, start: 2, end: 4 },
                { textNode: segC, start: 4, end: 7 },
            ],
            [{ startOffset: 1, endOffset: 5 }]
        );
        expect(spanMapped).toEqual([[
            { textNode: segA, startOffset: 1, endOffset: 2 },
            { textNode: segB, startOffset: 0, endOffset: 2 },
            { textNode: segC, startOffset: 0, endOffset: 1 },
        ]]);

        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<p>' + '<em>a</em>'.repeat(300) + '</p>';
        const engine = new SearchEngine();
        expect(engine.search('a', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(300);
        // Also verify single text node with many matches keeps cursor accurate.
        preview.innerHTML = '<p>' + 'a '.repeat(200) + '</p>';
        expect(engine.search('a', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(200);
        engine.clear();
    });

    test('R22: printing and theme refresh preserve current search match index instead of jumping back to 1/N', async () => {
        await window.renderMarkdown('alpha one\n\nalpha two\n\nalpha three', { context: 'app' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container button[aria-label="Next match"]')!;
        input.value = 'alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(counter.textContent).toBe('1/3');

        nextBtn.click();
        expect(counter.textContent).toBe('2/3');

        // Print cycle preserves 2/3.
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(counter.textContent).toBe('2/3');

        // Theme refresh preserves 2/3.
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 10));
        expect(counter.textContent).toBe('2/3');
    });

    test('R23: Help overlay localizes gesture action instructions across all six languages', () => {
        const help = new HelpOverlay();
        const expectedClick: Record<string, string> = {
            en: 'Click',
            zh: '点击',
            de: 'Klick',
            fr: 'Clic',
            es: 'Clic',
            ar: 'نقر',
        };
        for (const [lang, word] of Object.entries(expectedClick)) {
            window.__fluxLang = lang;
            help.show();
            help.refreshLanguage();
            const kbdTexts = Array.from(document.querySelectorAll('#help-overlay kbd')).map(el => el.textContent || '').join(' ');
            expect(kbdTexts).toContain(word);
            if (lang !== 'en') {
                expect(kbdTexts).not.toContain('Pinch');
                expect(kbdTexts).not.toContain('Hold');
                expect(kbdTexts).not.toContain('Click');
            }
            help.hide();
        }
        window.__fluxLang = 'en';
    });

    test('R08: updateTheme during pending async diagram render reconciles Mermaid and Vega to the latest theme before completion', async () => {
        const vegaMod = await import('vega');
        mockMermaidInit.mockClear();
        mockMermaidRender.mockClear();
        mermaidDelayRelease = null;
        mermaidShouldDelay = true;
        const vegaParseSpy = jest.spyOn(vegaMod, 'parse');
        try {
            const pending = window.renderMarkdown(
                '```mermaid\ngraph TD; A-->B\n```\n\n```vega\n{"width":80,"height":40,"marks":[{"type":"text"}]}\n```',
                { context: 'quicklook', theme: 'light' }
            );
            // Wait until first Mermaid render is in flight (renderStatus === 'pending').
            await new Promise(r => setTimeout(r, 20));
            expect(window.lastRenderStatus().status).toBe('pending');
            expect(mermaidDelayRelease).not.toBeNull();
            // User toggles theme to dark mid-render.
            window.updateTheme('dark');
            mermaidDelayRelease!();
            await pending;

            expect(window.lastRenderStatus().status).toBe('completed');
            expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
            // Final mermaid.initialize call reconciled to dark theme.
            const initThemes = mockMermaidInit.mock.calls.map(call => (call[0] as { theme?: string })?.theme);
            expect(initThemes[initThemes.length - 1]).toBe('dark');
            // Final Vega parse call received dark theme config.
            const lastVegaSpec = vegaParseSpy.mock.calls[vegaParseSpy.mock.calls.length - 1][0] as { config?: { background?: string } };
            expect(lastVegaSpec.config?.background).toBe('#0d1117');
        } finally {
            mermaidShouldDelay = false;
            const pendingRelease = mermaidDelayRelease as (() => void) | null;
            pendingRelease?.();
            mermaidDelayRelease = null;
            vegaParseSpy.mockRestore();
        }
    });

    test('R24: reading status heading breadcrumb excludes formula copy icons and live status controls', async () => {
        await window.renderMarkdown('# Cost $x^2$\n\nBody text', {
            context: 'app',
            showCopyButtons: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        const h1 = preview.querySelector('h1')!;
        expect(h1.querySelector('.block-copy-tools')).not.toBeNull();
        // Inject a status message inside copy tools to confirm status text is also excluded.
        const copyTools = h1.querySelector('.block-copy-tools')!;
        const liveStatus = document.createElement('span');
        liveStatus.textContent = 'Copied';
        copyTools.appendChild(liveStatus);

        h1.getBoundingClientRect = () => new DOMRect(0, 10, 400, 30);
        const status = new ReadingStatus(document.getElementById('reading-status')!);
        status.render('# Cost $x^2$\n\nBody text', 'doc.md');
        const statusText = document.getElementById('reading-status')!.textContent || '';
        expect(statusText).toContain('Cost');
        expect(statusText).not.toContain('⧉');
        expect(statusText).not.toContain('Copied');
        status.dispose();
    });
});
