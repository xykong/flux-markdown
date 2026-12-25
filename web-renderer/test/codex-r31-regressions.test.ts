/**
 * Isolated regression tests for Round 31 Codex Astra Max 6.3 blind audit (Web Renderer W31-01..W31-18).
 */
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { TextDecoder, TextEncoder } from 'util';

const mermaidInitMock = jest.fn();
const mermaidRenderMock = jest.fn(async (id: string, _code?: string) => ({
    svg: `<svg id="${id}" data-mock-theme="${lastMermaidTheme}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><text x="10" y="30">DiagramLabel</text></svg>`,
}));
let lastMermaidTheme = 'default';

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (cfg: { theme?: string }) => {
            lastMermaidTheme = cfg?.theme || 'default';
            mermaidInitMock(cfg);
        },
        render: (...args: [string, string]) => mermaidRenderMock(...args),
    },
}));

Object.assign(globalThis, { TextDecoder, TextEncoder });

const actualMathEngine = jest.requireActual('../src/math-engine') as typeof import('../src/math-engine');
let rejectMathEngineImport = false;
const renderMathSourcesMock = jest.fn((...args: Parameters<typeof actualMathEngine.renderMathSources>) => {
    if (rejectMathEngineImport) return Promise.reject(new Error('Simulated math module failure'));
    return actualMathEngine.renderMathSources(...args);
});
jest.mock('../src/math-engine', () => ({
    ...jest.requireActual('../src/math-engine'),
    renderMathSources: (...args: Parameters<typeof actualMathEngine.renderMathSources>) => renderMathSourcesMock(...args),
}));

import '../src/index';
import { blockPlainText } from '../src/block-copy';
import { computeLineDiff } from '../src/diff-engine';
import { DiffAnimator } from '../src/diff-animator';
import { closeDiagramFocus } from '../src/diagram-focus';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { setReadingZoom } from '../src/reading-zoom';
import { selectedContent } from '../src/selection-content';
import { SearchEngine } from '../src/search';

function selectNodeText(node: Text, start = 0, end = node.data.length): void {
    const range = document.createRange();
    range.setStart(node, start);
    range.setEnd(node, end);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
}

describe('Round 31 Codex audit regressions (W31-01..W31-18)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        rejectMathEngineImport = false;
        lastMermaidTheme = 'default';
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        window.__fluxLang = undefined;
        document.documentElement.lang = 'en';
        try { localStorage.clear(); } catch { /* ignore */ }
        mermaidInitMock.mockReset();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" data-mock-theme="${lastMermaidTheme}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><text x="10" y="30">DiagramLabel</text></svg>`,
        }));
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualMathEngine.renderMathSources>) => {
            if (rejectMathEngineImport) return Promise.reject(new Error('Simulated math module failure'));
            return actualMathEngine.renderMathSources(...args);
        });
        closeDiagramFocus({ restoreState: false });
        window.getSelection()?.removeAllRanges();
        HTMLElement.prototype.scrollIntoView = jest.fn();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        document.body.innerHTML = [
            '<div id="reading-controls"><div id="reading-toolbar"><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>',
            '<div id="reading-layout"><div id="markdown-preview" class="markdown-body"></div><div id="toc-container"></div></div>',
            '<div id="search-container"></div>',
            '<div id="loading-status"></div>',
        ].join('');
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        Object.defineProperty(window, 'webkit', { value: undefined, configurable: true, writable: true });
    });

    test('W31-01: cancelling third reload C after A finishes while B waited preserves completed A', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Warm', {
            context: 'quicklook',
            documentId: 'w31-01-doc',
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
        const renderA = window.renderMarkdown(`${longPara}\n\nFINAL_PARAGRAPH_W31_01`, {
            context: 'quicklook',
            documentId: 'w31-01-doc',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        for (let i = 0; i < 6 && heldTasks.length === 0; i++) {
            await Promise.resolve();
        }
        expect(preview.textContent).toContain('AAAA');
        expect(window.lastRenderStatus().status).toBe('pending');

        // Select text in A's first slice and start B (leaves A running).
        const firstText = preview.querySelector('p')?.firstChild as Text;
        selectNodeText(firstText, 0, 4);
        const renderB = window.renderMarkdown('B_CONTENT', {
            context: 'quicklook',
            documentId: 'w31-01-doc',
            documentGeneration: 'gen-B',
        });

        // Allow A to finish while selection remains active and B waits.
        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            heldTasks.shift()?.();
        }
        await renderA;
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(preview.textContent).toContain('FINAL_PARAGRAPH_W31_01');

        // Now start C while selection is still active, then cancel C before commit.
        const renderC = window.renderMarkdown('C_CONTENT', {
            context: 'quicklook',
            documentId: 'w31-01-doc',
            documentGeneration: 'gen-C',
        });
        await Promise.resolve();
        const cancelled = window.cancelPendingRender('gen-C');
        expect(cancelled).toEqual({ cancelled: true, committed: false });
        await Promise.allSettled([renderB, renderC]);

        // Completed A MUST remain valid, completed, navigable, and exportable!
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(window.lastRenderStatus().generation).toBeGreaterThan(0);
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
        await expect(window.waitForExportReady(500)).resolves.toBeUndefined();
    });

    test('W31-02: waiters attached to cancelled offscreen reload B reject promptly without aborting A', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Warm', {
            context: 'quicklook',
            documentId: 'w31-02-doc',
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

        const longPara = 'B'.repeat(25_000);
        const renderA = window.renderMarkdown(`${longPara}\n\nEND_A_W31_02`, {
            context: 'quicklook',
            documentId: 'w31-02-doc',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        for (let i = 0; i < 6 && heldTasks.length === 0; i++) {
            await Promise.resolve();
        }
        expect(window.lastRenderStatus().status).toBe('pending');

        // Hold B indefinitely in renderMathSources!
        let releaseBMath!: () => void;
        renderMathSourcesMock.mockImplementationOnce(
            () => new Promise(resolve => { releaseBMath = () => resolve({ items: [], css: '', errors: [] }); })
        );
        const renderB = window.renderMarkdown('Reload $x$', {
            context: 'quicklook',
            documentId: 'w31-02-doc',
            documentGeneration: 'gen-B',
        });
        for (let i = 0; i < 6 && !releaseBMath; i++) {
            await Promise.resolve();
        }
        expect(typeof releaseBMath).toBe('function');

        // Attach waiters BEFORE cancelling B!
        const waitCompleteBeforeCancel = window.waitForRenderComplete();
        const waitExportBeforeCancel = window.waitForExportReady(1000);

        // Cancel B -> old waiters MUST reject immediately (without waiting for B's hung math promise)!
        const cancelled = window.cancelPendingRender('gen-B');
        expect(cancelled).toEqual({ cancelled: true, committed: false });
        await expect(waitCompleteBeforeCancel).rejects.toThrow(/Document changed/);
        await expect(waitExportBeforeCancel).rejects.toThrow(/Document changed/);

        // Meanwhile A finishes cleanly and fresh waiters on A succeed!
        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            heldTasks.shift()?.();
        }
        await renderA;
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
        await expect(window.waitForExportReady(500)).resolves.toBeUndefined();
        expect(preview.textContent).toContain('END_A_W31_02');

        // Clean up hung promise
        releaseBMath();
        await renderB;
    });

    test('W31-03: Follow prefix reuse reconciles retained diagram theme when updateTheme arrives during async MathJax', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const initialDoc = '```mermaid\ngraph TD\nA-->B\n```\n\nInitial tail paragraph.';
        await window.renderMarkdown(initialDoc, {
            context: 'quicklook',
            followFile: true,
            theme: 'light',
            documentId: 'w31-03-doc',
            documentGeneration: 'gen-1',
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initialDoc, {
            context: 'quicklook',
            followFile: true,
            theme: 'light',
            documentId: 'w31-03-doc',
            documentGeneration: 'gen-1',
        });
        expect(preview.querySelector('.mermaid svg')?.getAttribute('data-mock-theme')).toBe('default');

        // Append math + second Mermaid diagram, pausing in MathJax AFTER reusableSnapshot decided to reuse prefix!
        let releaseMath!: () => void;
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await new Promise<void>(resolve => { releaseMath = resolve; });
            return actualMathEngine.renderMathSources(...args);
        });

        const appendedDoc = `${initialDoc}\n\nInline $x$ and new chart:\n\n\`\`\`mermaid\ngraph LR\nC-->D\n\`\`\`\n`;
        const appendPromise = window.renderMarkdown(appendedDoc, {
            context: 'quicklook',
            followFile: true,
            theme: 'light',
            documentId: 'w31-03-doc',
            documentGeneration: 'gen-1',
        });
        for (let i = 0; i < 8 && !releaseMath; i++) {
            await Promise.resolve();
        }
        expect(typeof releaseMath).toBe('function');

        // Switch theme to dark while MathJax is pending!
        window.updateTheme('dark');
        releaseMath();
        await appendPromise;

        const svgs = Array.from(preview.querySelectorAll('.mermaid svg'));
        expect(svgs.length).toBe(2);
        expect(svgs.every(svg => svg.getAttribute('data-mock-theme') === 'dark')).toBe(true);
    });

    test('W31-04: currency price before Markdown link or image with $ in destination preserves literal price and clickable link', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Cost $5; see [docs](rates/$USD.md) and ![chart](rates/$EUR.png) and [info](a.md "cost $10"). Valid math: $5 + x$.', {
            context: 'app',
            documentId: 'w31-04-doc',
        });
        const links = Array.from(preview.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links.map(a => a.textContent)).toEqual(['docs', 'info']);
        expect(links[0].getAttribute('href')).toBe('rates/$USD.md');
        expect(preview.querySelector('img')?.getAttribute('src')).toBe('rates/$EUR.png');
        expect(preview.textContent).toContain('Cost $5; see docs');
        // Control: genuine math `$5 + x$` still renders as math!
        expect(preview.querySelectorAll('.flux-math').length).toBe(1);
    });

    test('W31-05: Arabic comma after currency amount preserves literal price and renders following math formula', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('السعر $5، والصيغة:$x^2$. Controls: $5x$ and $5 + x$.', {
            context: 'app',
            documentId: 'w31-05-doc',
        });
        expect(preview.textContent).toContain('السعر $5، والصيغة:');
        // Exactly 3 rendered formulas: $x^2$, $5x$, $5 + x$!
        expect(preview.querySelectorAll('.flux-math').length).toBe(3);
    });

    test('W31-06: unmatched display opener stops before no-space blockquote and preserves next paired display equation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('$$open\n\n>Quote\n\n$$\nx+1\n$$', {
            context: 'app',
            documentId: 'w31-06-doc',
        });
        expect(preview.querySelector('blockquote')?.textContent?.trim()).toBe('Quote');
        expect(preview.querySelectorAll('.flux-math').length).toBe(1);

        // Control: genuine multiline TeX inequality without paired trailing block still renders!
        await window.renderMarkdown('$$\na\n> b\n$$', {
            context: 'app',
            documentId: 'w31-06-ctrl',
        });
        expect(preview.querySelectorAll('.flux-math').length).toBe(1);
    });

    test('W31-07: quoted /> inside HTML attribute preserves source-line mapping for position navigation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<div title="use /> here">Notes</div>\n\nNext', {
            context: 'app',
            documentId: 'w31-07-doc',
        });
        const div = preview.querySelector<HTMLElement>('div');
        expect(div).not.toBeNull();
        expect(div?.getAttribute('title')).toBe('use /> here');
        expect(div?.getAttribute('data-source-line')).toBe('1');
        const scrollSpy = jest.fn();
        div!.scrollIntoView = scrollSpy;
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
        expect(scrollSpy).toHaveBeenCalled();
    });

    test('W31-08: authored element with tool class (.mermaid-tools) stays visible in Find, plain copy, and print', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Before\n\n<p class="mermaid-tools">UniqueMermaidSetup</p>\n\nAfter\n\n```mermaid\ngraph TD\nX-->Y\n```', {
            context: 'app',
            documentId: 'w31-08-doc',
            showCopyButtons: true,
        });

        // 1. Find matches authored paragraph with `.mermaid-tools`, NOT real renderer toolbar text.
        const engine = new SearchEngine();
        const matches = engine.search('UniqueMermaidSetup', { caseSensitive: false, wholeWord: false, useRegex: false });
        expect(matches).toBe(1);

        // 2. Plain selection copy across all 3 paragraphs includes authored `.mermaid-tools` text.
        const range = document.createRange();
        const paras = Array.from(preview.querySelectorAll('p'));
        range.setStartBefore(paras[0]);
        range.setEndAfter(paras[2]);
        const copied = selectedContent(preview, range, 'plain') ?? '';
        expect(copied).toContain('Before');
        expect(copied).toContain('UniqueMermaidSetup');
        expect(copied).toContain('After');

        // 3. Print hides real renderer-owned `.mermaid-tools` while keeping authored `<p class="mermaid-tools">` connected & visible!
        const authoredP = preview.querySelector('p.mermaid-tools')!;
        const realTools = preview.querySelector('.mermaid > .diagram-tools.mermaid-tools')!;
        expect(authoredP.isConnected).toBe(true);
        expect(realTools.isConnected).toBe(true);
        window.dispatchEvent(new Event('beforeprint'));
        expect(authoredP.isConnected).toBe(true);
        expect(realTools.isConnected).toBe(false);
        window.dispatchEvent(new Event('afterprint'));
        expect(authoredP.isConnected).toBe(true);
        expect(realTools.isConnected).toBe(true);

        // Also confirm static print stylesheets no longer blanket-hide raw `.mermaid-tools` or `.diagram-tools`.
        const printCss = readFileSync(resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).not.toMatch(/\.mermaid-tools\s*[,{]/);
        const mermaidCss = readFileSync(resolve(__dirname, '../src/styles/mermaid-layout.css'), 'utf8');
        expect(mermaidCss).not.toMatch(/@media\s+print\s*\{[^}]*\.diagram-tools/);
    });

    test('W31-09: math reference errors and math module-load failures render localized guidance across all 6 locales', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const locales = ['en', 'zh', 'de', 'fr', 'es', 'ar'] as const;

        // 1. Unresolved \eqref reference
        for (const lang of locales) {
            await window.renderMarkdown('$\\eqref{absent}$', {
                context: 'app',
                uiLanguage: lang,
                documentId: `w31-09-ref-${lang}`,
                documentGeneration: `gen-ref-${lang}`,
            });
            const hint = preview.querySelector<HTMLElement>('.error-feedback-hint');
            expect(hint).not.toBeNull();
            expect((hint?.textContent || '').trim().length).toBeGreaterThan(10);
        }

        // 2. Math module unavailable
        rejectMathEngineImport = true;
        for (const lang of locales) {
            await window.renderMarkdown('Formula $x^2$', {
                context: 'app',
                uiLanguage: lang,
                documentId: `w31-09-mod-${lang}`,
                documentGeneration: `gen-mod-${lang}`,
            });
            const notice = preview.querySelector<HTMLElement>('.error-feedback-module-notice');
            expect(notice).not.toBeNull();
            expect((notice?.querySelector('.error-feedback-module-title')?.textContent || '').trim().length).toBeGreaterThan(3);
            expect((notice?.querySelector('.error-feedback-module-guidance')?.textContent || '').trim().length).toBeGreaterThan(10);
        }
    });

    test('W31-10: failed math import records per-formula line ranges rather than enclosing paragraph span', async () => {
        const posted: Array<Record<string, unknown>> = [];
        Object.defineProperty(window, 'webkit', {
            value: {
                messageHandlers: {
                    errorFeedback: { postMessage: (msg: Record<string, unknown>) => posted.push(msg) },
                },
            },
            configurable: true,
            writable: true,
        });
        rejectMathEngineImport = true;
        await window.renderMarkdown('First $x$\nMiddle\nLast $y$', {
            context: 'app',
            documentId: 'w31-10-doc',
            documentGeneration: 'gen-w31-10',
        });
        const records = posted.filter(m => m.action === 'record' && m.kind === 'math');
        expect(records.length).toBe(2);
        expect(records.map(r => [r.lineStart, r.lineEnd])).toEqual([[1, 1], [3, 3]]);
    });

    test('W31-11: link-open failure feedback stays in wrapping flow inside viewport-bounded scrolling notice', async () => {
        const css = readFileSync(resolve(__dirname, '../src/styles/error-feedback.css'), 'utf8');
        expect(css).toMatch(/\.link-open-failure-notice\s*\{[^}]*max-height:\s*calc\(100vh\s*-\s*32px\)/);
        expect(css).toMatch(/\.link-open-failure-notice\s*>\s*\.link-open-failure-feedback[\s\S]*position:\s*static/);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('[External](https://example.com)', {
            context: 'app',
            documentId: 'w31-11-doc',
            documentGeneration: 'gen-w31-11',
        });
        preview.querySelector<HTMLAnchorElement>('a')!.click();
        const notice = document.getElementById('flux-link-open-failure-notice')!;
        expect(notice).not.toBeNull();
        expect(notice.style.maxHeight).toBe('calc(100vh - 32px)');
        expect(notice.style.overflowY).toBe('auto');

        // Trigger Report with unavailable feedback bridge -> fallback renders inside notice
        const reportBtn = notice.querySelector<HTMLButtonElement>('.error-feedback-trigger')!;
        reportBtn.click();
        expect(notice.querySelector('.error-feedback-fallback-summary')).not.toBeNull();
    });

    test('W31-12: selection-copy roving shortcuts do not steal focus or keys from fallback report textarea', async () => {
        const origRects = Object.getOwnPropertyDescriptor(Range.prototype, 'getClientRects');
        Object.defineProperty(Range.prototype, 'getClientRects', {
            configurable: true,
            value: () => [{ top: 20, bottom: 38, left: 20, right: 180, width: 160, height: 18 }],
        });
        Object.defineProperty(MouseEvent.prototype, 'isTrusted', { value: true, configurable: true });
        try {
            const preview = document.getElementById('markdown-preview')!;
            await window.renderMarkdown('Selectable prose line for copy failure.', {
                context: 'quicklook',
                selectionCopy: true,
                showCopyButtons: true,
                documentId: 'w31-12-doc',
                documentGeneration: 'gen-w31-12',
            });
            const textNode = preview.querySelector('p')?.firstChild as Text;
            selectNodeText(textNode, 0, 10);
            document.dispatchEvent(new Event('selectionchange'));
            await new Promise(resolve => requestAnimationFrame(resolve));

            const tools = preview.querySelector<HTMLElement>('.selection-copy-tools')!;
            expect(tools).not.toBeNull();
            // Trigger native copy failure (no webkit bridge)
            window.copyQuickLookSelection?.('plain');
            await new Promise(resolve => setTimeout(resolve, 25));
            const reportBtn = tools.querySelector<HTMLButtonElement>('.error-feedback-trigger');
            expect(reportBtn).not.toBeNull();
            reportBtn!.click();
            const textarea = tools.querySelector<HTMLTextAreaElement>('.error-feedback-fallback-summary')!;
            expect(textarea).not.toBeNull();
            textarea.focus();
            expect(document.activeElement).toBe(textarea);

            const homeEv = new KeyboardEvent('keydown', { key: 'Home', bubbles: true, cancelable: true });
            textarea.dispatchEvent(homeEv);
            expect(homeEv.defaultPrevented).toBe(false);
            expect(document.activeElement).toBe(textarea);

            const shiftRightEv = new KeyboardEvent('keydown', { key: 'ArrowRight', shiftKey: true, bubbles: true, cancelable: true });
            textarea.dispatchEvent(shiftRightEv);
            expect(shiftRightEv.defaultPrevented).toBe(false);
            expect(document.activeElement).toBe(textarea);
        } finally {
            delete (MouseEvent.prototype as { isTrusted?: boolean }).isTrusted;
            if (origRects) Object.defineProperty(Range.prototype, 'getClientRects', origRects);
            else Reflect.deleteProperty(Range.prototype, 'getClientRects');
        }
    });

    test('W31-13: Find and Contents overlay z-index stacking always matches opening and Escape order', async () => {
        Object.defineProperty(window, 'innerWidth', { value: 480, configurable: true });
        await window.renderMarkdown('# Heading One\n\nBody text.', {
            context: 'app',
            documentId: 'w31-13-doc',
        });
        const searchContainer = document.getElementById('search-container')!;
        const tocContainer = document.getElementById('toc-container')!;
        const tocBtn = document.querySelector<HTMLButtonElement>('.toc-toggle')!;

        // Order 1: Find first, then Contents -> Contents MUST stack above Find!
        expect(window.showSearch()).toBe(true);
        tocBtn.click();
        expect(tocContainer.dataset.layout).toBe('overlay');
        expect(Number(tocContainer.style.zIndex)).toBeGreaterThan(Number(searchContainer.style.zIndex));

        // Order 2: Open Find again -> Find now stacks above Contents!
        expect(window.showSearch()).toBe(true);
        expect(Number(searchContainer.style.zIndex)).toBeGreaterThan(Number(tocContainer.style.zIndex));
    });

    test('W31-14: block copy reflects toggled <details> disclosure state inside <pre>', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<blockquote><pre><details><summary>More</summary> body</details></pre></blockquote>', {
            context: 'app',
            showCopyButtons: true,
            documentId: 'w31-14-doc',
        });
        const quote = preview.querySelector('blockquote')!;
        const details = preview.querySelector('details') as HTMLDetailsElement;
        expect(details.open).toBe(false);
        expect(blockPlainText(quote).trim()).toBe('More');

        details.open = true;
        expect(blockPlainText(quote).trim()).toBe('More body');

        details.open = false;
        expect(blockPlainText(quote).trim()).toBe('More');
    });

    test('W31-15: large appends cap stagger delays and switch large batches to static tint', () => {
        const animator = new DiffAnimator();
        const prev = 'head\n';
        const next = 'head\n' + 'new\n'.repeat(1001);
        const diffs = computeLineDiff(prev, next, { sourceView: true });
        const html = animator.buildSourceHTML(diffs, 'light');
        // Large batch (> 40) uses static tint with zero animation-delay!
        expect(html).not.toContain('animation-delay:');
        expect(html).toContain('diff-static-tint');

        // Small batch (<= 40) caps stagger delay strictly at <= 300ms!
        const smallNext = 'head\n' + 'new\n'.repeat(30);
        const smallDiffs = computeLineDiff(prev, smallNext, { sourceView: true });
        const smallHtml = animator.buildSourceHTML(smallDiffs, 'light');
        const delays = Array.from(smallHtml.matchAll(/animation-delay:(\d+)ms/g)).map(m => Number(m[1]));
        expect(delays.length).toBeGreaterThan(0);
        expect(Math.max(...delays)).toBeLessThanOrEqual(300);
    });

    test('W31-16: manual link-copy fallback input has localized accessible name and manual-copy guidance', async () => {
        const preview = document.getElementById('markdown-preview')!;
        Object.defineProperty(navigator, 'clipboard', {
            value: { writeText: jest.fn(async () => { throw new Error('clipboard denied'); }) },
            configurable: true,
        });
        await window.renderMarkdown('[Site](https://example.org/doc)', {
            context: 'app',
            uiLanguage: 'en',
            documentId: 'w31-16-doc',
        });
        preview.querySelector<HTMLAnchorElement>('a')!.click();
        const notice = document.getElementById('flux-link-open-failure-notice')!;
        notice.querySelector<HTMLButtonElement>('.link-open-failure-copy')!.click();
        await Promise.resolve();
        await Promise.resolve();

        const fallback = notice.querySelector<HTMLInputElement>('.link-open-failure-fallback-url')!;
        expect(fallback).not.toBeNull();
        expect((fallback.getAttribute('aria-label') || '').trim().length).toBeGreaterThan(5);
        expect(fallback.getAttribute('aria-describedby')).toBe('flux-link-open-failure-status');
        expect(fallback.value).toBe('https://example.org/doc');
        expect(document.activeElement).toBe(fallback);
        expect(notice.querySelector('.link-open-failure-status')?.textContent).toContain('⌘C');
    });

    test('W31-17: compact Finder context consistently disables Help across bridge, keyboard, and context transitions', async () => {
        await window.renderMarkdown('# FinderDoc', {
            context: 'finder',
            documentId: 'w31-17-doc',
        });
        expect(window.showHelp()).toBe(false);
        expect(window.toggleHelp()).toBe(false);
        expect(Boolean(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible'))).toBe(false);

        const qEv = new KeyboardEvent('keydown', { key: '?', bubbles: true, cancelable: true });
        document.dispatchEvent(qEv);
        expect(Boolean(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible'))).toBe(false);

        // Promote to Quick Look -> Help opens with Quick Look badge!
        await window.renderMarkdown('# FinderDoc', {
            context: 'quicklook',
            documentId: 'w31-17-doc',
        });
        expect(window.showHelp()).toBe(true);
        expect(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible')).toBe(true);
        expect(document.querySelector('#help-overlay .help-context-ql')).not.toBeNull();

        // Transition back to Finder -> Help closes and stays disabled!
        await window.renderMarkdown('# FinderDoc', {
            context: 'finder',
            documentId: 'w31-17-doc',
        });
        expect(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible')).toBe(false);
        expect(window.showHelp()).toBe(false);
    });

    test('W31-18: already-mounted first-run shortcut tip updates text and close label on live language change', async () => {
        jest.useFakeTimers();
        // Ensure clean transition from finder -> app with empty first-run storage so the toast timer schedules deterministically.
        await window.renderMarkdown('# Reset', { context: 'finder', documentId: 'w31-18-reset' });
        localStorage.removeItem('fluxmd-help-shown-v1');
        await window.renderMarkdown('# Hello', {
            context: 'app',
            uiLanguage: 'en',
            documentId: 'w31-18-doc',
        });
        // Mount toast after 1.5s delay
        jest.advanceTimersByTime(1600);
        const toast = document.getElementById('help-toast');
        expect(toast).not.toBeNull();
        const enText = toast?.querySelector('.help-toast-text')?.textContent || '';
        const enClose = toast?.querySelector('.help-toast-close')?.getAttribute('aria-label') || '';
        expect(enText).toContain('shortcuts');

        // Live language switch to German BEFORE 6s dismissal!
        await window.renderMarkdown('# Hello', {
            context: 'app',
            uiLanguage: 'de',
            documentId: 'w31-18-doc',
        });
        const deText = toast?.querySelector('.help-toast-text')?.textContent || '';
        const deClose = toast?.querySelector('.help-toast-close')?.getAttribute('aria-label') || '';
        expect(deText).not.toBe(enText);
        expect(deClose).not.toBe(enClose);
        expect(deClose).toBe('Schließen');
        expect(localStorage.getItem('fluxmd-help-shown-v1')).toBe('1');
    });
});
