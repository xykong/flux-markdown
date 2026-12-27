const mermaidRenderMock = jest.fn(async (id: string, _src?: string) => ({
    svg: `<svg id="${id}" data-theme="${document.documentElement.getAttribute('data-theme') || 'default'}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
}));

const mermaidInitializeMock = jest.fn();

const renderTypstBlockMock = jest.fn(async (source: string) => (
    `<div class="typst-math-block typst-native" data-typst-rendered="${source}"><svg viewBox="0 0 40 20"><rect width="40" height="20"/></svg></div>`
));

const renderMathSourcesMock = jest.fn();
let actualRenderMathSources: typeof import('../src/math-engine').renderMathSources;

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: mermaidInitializeMock,
        render: mermaidRenderMock,
    },
}));

jest.mock('../src/typst-renderer', () => ({
    __esModule: true,
    renderTypstBlock: (source: string, ctx: string, root: HTMLElement, isCurrent: () => boolean, sig?: AbortSignal) =>
        renderTypstBlockMock(source),
}));

jest.mock('../src/math-engine', () => {
    const actual = jest.requireActual('../src/math-engine');
    actualRenderMathSources = actual.renderMathSources;
    return {
        __esModule: true,
        ...actual,
        renderMathSources: (...args: Parameters<typeof actual.renderMathSources>) => renderMathSourcesMock(...args),
    };
});

import fs from 'fs';
import path from 'path';
import vm from 'vm';
import '../src/index';
import MarkdownIt from 'markdown-it';
import { TextEncoder } from 'util';
import {
    diagramActionResult,
    disposeAllDiagramActions,
    getRetainedDiagramHostCountForTesting,
    requestDiagramAction,
    setDiagramCopyTimeoutForTesting,
    setDiagramExecutionTimeoutForTesting,
    setDiagramSaveAckTimeoutForTesting,
} from '../src/diagram-actions';
import {
    clearBundledWebFontCacheForTesting,
    exportDocumentHTML,
    exportDocumentHTMLPackage,
} from '../src/html-export';
import { installMathSyntax } from '../src/math-syntax';
import { captureReadingState, jumpToReadingTarget, restoreReadingState } from '../src/reading-state';
import { setReadingZoom } from '../src/reading-zoom';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { TableOfContents } from '../src/table-of-contents';
import { feedbackGeneration } from '../src/error-feedback';
import { detectUnresolvedPrefixContext } from '../src/follow-file';

Object.assign(globalThis, { TextEncoder });

if (typeof Range !== 'undefined' && typeof Range.prototype.getClientRects !== 'function') {
    Range.prototype.getClientRects = (() => [
        { top: 10, left: 10, right: 80, bottom: 26, width: 70, height: 16, x: 10, y: 10, toJSON: () => ({}) },
    ]) as unknown as typeof Range.prototype.getClientRects;
}
if (typeof window !== 'undefined') {
    window.scrollTo = jest.fn();
    window.scrollBy = jest.fn();
}
if (typeof Element !== 'undefined' && typeof Element.prototype.scrollIntoView !== 'function') {
    Element.prototype.scrollIntoView = jest.fn();
}

function flushTimersAndMicrotasks(ms = 0): Promise<void> {
    return new Promise(resolve => setTimeout(resolve, ms));
}

function selectTextNode(node: Text): Range {
    const range = document.createRange();
    range.setStart(node, 0);
    range.setEnd(node, node.data.length);
    const sel = window.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);
    return range;
}

describe('Round 25 Codex audit regressions (W25-01..W25-19)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        setDiagramCopyTimeoutForTesting(5000);
        setDiagramSaveAckTimeoutForTesting(5000);
        setDiagramExecutionTimeoutForTesting(20000);
        clearBundledWebFontCacheForTesting();
        disposeAllDiagramActions();
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        mermaidInitializeMock.mockReset();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" data-theme="${document.documentElement.getAttribute('data-theme') || 'default'}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
        }));
        renderTypstBlockMock.mockReset();
        renderTypstBlockMock.mockImplementation(async (source: string) => (
            `<div class="typst-math-block typst-native" data-typst-rendered="${source}"><svg viewBox="0 0 40 20"><rect width="40" height="20"/></svg></div>`
        ));
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualRenderMathSources>) => actualRenderMathSources(...args));

        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="collapse-btn-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="loading-status"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.style.removeProperty('--zoom-scale');
        window.getSelection()?.removeAllRanges();
        delete (window as unknown as { webkit?: unknown }).webkit;
        window.resetDocumentSurface?.();
        window.setQuickLookFollow(false);
    });

    test('W25-01: first automatic Follow append with followAutomaticUpdate=true reuses forced baseline DOM and diagram host', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseline = '```mermaid\ngraph LR\nA-->B\n```\n\nLine 1\n';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w25-01',
            documentGeneration: 'gen-w25-01-a',
        };
        await window.renderMarkdown(baseline, baseOpts);
        window.setQuickLookFollow(true);
        // Forced Follow baseline omits followAutomaticUpdate (mirroring PreviewViewController.swift)
        await window.renderMarkdown(baseline, baseOpts);
        const callsBeforeAppend = mermaidRenderMock.mock.calls.length;
        const firstHost = preview.querySelector('.mermaid');
        expect(firstHost).not.toBeNull();

        const appendRes = await window.renderMarkdown('\nLine 2\n', {
            ...baseOpts,
            followAppendBase: baseline.length,
            followAutomaticUpdate: true,
        });
        expect(appendRes).toBeUndefined();
        expect(preview.querySelector('.mermaid')).toBe(firstHost);
        expect(mermaidRenderMock).toHaveBeenCalledTimes(callsBeforeAppend);
        expect(preview.textContent).toContain('Line 2');

        // Paused automatic append MUST still be rejected with pausedWhileWaiting.
        Object.defineProperty(document.documentElement, 'scrollHeight', { configurable: true, value: 2000 });
        Object.defineProperty(window, 'innerHeight', { configurable: true, value: 600 });
        Object.defineProperty(window, 'scrollY', { configurable: true, value: 100 });
        window.dispatchEvent(new WheelEvent('wheel', { deltaY: -40 }));
        const pausedRes = await window.renderMarkdown('\nLine 3\n', {
            ...baseOpts,
            followAppendBase: (baseline + '\nLine 2\n').length,
            followAutomaticUpdate: true,
        });
        expect(pausedRes).toEqual({ pausedWhileWaiting: true });
        expect(preview.textContent).not.toContain('Line 3');
    });

    test('W25-02 & W27-11: inline triple-backtick code span does not enter fence state or hide an unclosed $$ opener during Follow', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w25-02',
            documentGeneration: 'gen-w25-02',
        };
        // Warm same document, enable Follow, and prove a resolved baseline with inline ```sample```
        // accepts a genuine incremental delta (same documentId + documentGeneration)!
        await window.renderMarkdown('Seed', baseOpts);
        window.setQuickLookFollow(true);
        const resolvedBase = '```sample```\n\nParagraph 1\n';
        await window.renderMarkdown(resolvedBase, baseOpts);
        const resolvedDelta = await window.renderMarkdown('\nParagraph 2\n', {
            ...baseOpts,
            followAppendBase: resolvedBase.length,
            followAutomaticUpdate: true,
        });
        expect(resolvedDelta).toBeUndefined();
        expect(preview.textContent).toContain('Paragraph 2');

        // Now change ONLY to an unresolved display-math opener after inline ```sample``` with the
        // EXACT same Follow key (`documentId` + `documentGeneration`) so only `hasUnresolvedPrefixContext`
        // causes fallback to full render!
        const snap = '```sample```\n\n$$\nx\n\n+y\n';
        expect(detectUnresolvedPrefixContext(snap, 5)).toBe(true);
        await window.renderMarkdown(snap, baseOpts);
        const appendRes = await window.renderMarkdown('$$\n', {
            ...baseOpts,
            followAppendBase: snap.length,
            followAutomaticUpdate: true,
        });
        expect(appendRes).toEqual({ needsFullRender: true });
        await window.renderMarkdown(snap + '$$\n', baseOpts);
        expect(preview.querySelectorAll('.flux-math')).toHaveLength(1);
        expect(preview.querySelector('code')?.textContent).toBe('sample');
    });

    test('W25-03: cancelling a deferred reload reconciles theme-changed diagrams and unblocks HTML export', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // 1. Simple document without theme change: cancel deferred reload -> prepareExport & HTML export both succeed.
        await window.renderMarkdown('# Alpha\n\nBody text.', {
            context: 'quicklook',
            theme: 'default',
            documentId: 'doc-w25-03-a',
            documentGeneration: 'gen-w25-03-a1',
        });
        const pText = preview.querySelector('p')!.firstChild as Text;
        selectTextNode(pText);
        const pendingSimple = window.renderMarkdown('# Beta\n\nNew body.', {
            context: 'quicklook',
            theme: 'default',
            documentId: 'doc-w25-03-a',
            documentGeneration: 'gen-w25-03-a2',
        });
        expect(window.cancelPendingRender('gen-w25-03-a2')).toEqual({ cancelled: true, committed: false });
        await pendingSimple;
        window.getSelection()?.removeAllRanges();

        const prepSimple = await window.prepareExport();
        expect(prepSimple.status).toBe('ready');
        const pkgSimple = await window.exportHTMLPackage();
        expect(pkgSimple.status).toBe('ok');
        expect(() => exportDocumentHTML()).not.toThrow();

        // 2. Preview with Mermaid diagram + theme switch while deferred reload B is pending, then cancel B!
        mermaidRenderMock.mockClear();
        await window.renderMarkdown('Intro text.\n\n```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'quicklook',
            theme: 'default',
            documentId: 'doc-w25-03-b',
            documentGeneration: 'gen-w25-03-b1',
        });
        expect(preview.querySelector('.mermaid svg')?.getAttribute('data-theme')).toBe('default');
        selectTextNode(preview.querySelector('p')!.firstChild as Text);

        const pendingDiagram = window.renderMarkdown('Reloaded text.\n\n```mermaid\ngraph LR\nC-->D\n```\n', {
            context: 'quicklook',
            theme: 'default',
            documentId: 'doc-w25-03-b',
            documentGeneration: 'gen-w25-03-b2',
        });
        window.updateTheme('dark');
        expect(window.cancelPendingRender('gen-w25-03-b2')).toEqual({ cancelled: true, committed: false });
        await pendingDiagram;
        window.getSelection()?.removeAllRanges();

        const prepDark = await window.prepareExport();
        expect(prepDark.status).toBe('ready');
        expect(preview.querySelector('.mermaid svg')?.getAttribute('data-theme')).toBe('dark');
        const pkgDark = await window.exportHTMLPackage();
        expect(pkgDark.status).toBe('ok');
    });

    test('W25-04: cancelling the second of two chained deferred reloads restores A as completed and navigable', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // Source view chain A -> deferred B -> deferred C -> cancel C
        window.renderSource('Line 1\nLine 2\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w25-04-src',
            documentGeneration: 'gen-w25-04-s1',
        });
        const firstLineText = preview.querySelector('.source-diff-line')!.firstChild as Text;
        selectTextNode(firstLineText);

        const deferB = window.renderSource('Line B1\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w25-04-src',
            documentGeneration: 'gen-w25-04-s2',
        });
        const deferC = window.renderSource('Line C1\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w25-04-src',
            documentGeneration: 'gen-w25-04-s3',
        });
        expect(window.cancelPendingRender('gen-w25-04-s3')).toEqual({ cancelled: true, committed: false });
        await Promise.all([deferB, deferC]);
        window.getSelection()?.removeAllRanges();

        expect(preview.textContent).toContain('Line 1');
        expect(preview.textContent).not.toContain('Line C1');
        expect(window.lastRenderStatus().status).toBe('completed');
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
    });

    test('W25-05: cancelling a deferred reload preserves Find refresh queued while selection was held', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Alpha first.\n\nAlpha second.\n', {
            context: 'quicklook',
            documentId: 'doc-w25-05',
            documentGeneration: 'gen-w25-05-0',
        });
        window.showSearch?.();
        const searchInput = document.querySelector<HTMLInputElement>('#search-container input')!;
        searchInput.value = 'Alpha';
        searchInput.dispatchEvent(new Event('input', { bubbles: true }));
        await flushTimersAndMicrotasks(200);
        expect(preview.querySelectorAll('.search-highlight').length).toBe(2);

        // Reload A with a held async Mermaid render so we can establish a prose selection BEFORE A finishes.
        let releaseMermaidA!: () => void;
        mermaidRenderMock.mockImplementationOnce((id: string) => new Promise(resolve => {
            releaseMermaidA = () => resolve({
                svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
            });
        }));
        const renderA = window.renderMarkdown('Alpha first.\n\nAlpha second.\n\n```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'quicklook',
            documentId: 'doc-w25-05',
            documentGeneration: 'gen-w25-05-1',
        });
        await flushTimersAndMicrotasks(20);
        // Select ordinary prose while Mermaid is still rendering; A completes with Find refresh deferred.
        selectTextNode(preview.querySelector('p')!.firstChild as Text);
        releaseMermaidA();
        await renderA;

        // Start deferred reload B, then cancel B, then clear the selection!
        const renderB = window.renderMarkdown('Beta only.\n', {
            context: 'quicklook',
            documentId: 'doc-w25-05',
            documentGeneration: 'gen-w25-05-2',
        });
        expect(window.cancelPendingRender('gen-w25-05-2')).toEqual({ cancelled: true, committed: false });
        await renderB;
        window.getSelection()?.removeAllRanges();
        await flushTimersAndMicrotasks(120);

        const marks = preview.querySelectorAll('.search-highlight');
        expect(marks.length).toBe(2);
    });

    test('W25-06 & W25-07: copy retry enforces bounded execution timeout and advances clipboard sequence against font-delayed copy', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock
            .mockImplementationOnce(async (id: string) => ({
                svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="katex">x</span></div></foreignObject></svg>`,
            }))
            .mockImplementationOnce(async (id: string) => ({
                svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Plain</text></svg>`,
            }));

        const style = document.createElement('style');
        style.textContent = `@font-face { font-family: 'KaTeX_Main'; src: url('assets/KaTeX_Main-Regular.woff2') format('woff2'); }`;
        document.head.appendChild(style);

        let resolveFontFetch!: (resp: unknown) => void;
        const origFetch = globalThis.fetch;
        globalThis.fetch = jest.fn(() => new Promise(resolve => { resolveFontFetch = resolve; })) as unknown as typeof fetch;

        const posted: Array<{ id: string; generation: string; action: string }> = [];
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                diagramAction: { postMessage: (msg: { id: string; generation: string; action: string }) => posted.push(msg) },
            },
        };

        try {
            await window.renderMarkdown('```mermaid\ngraph LR\nA-->B\n```\n\n```mermaid\ngraph LR\nC-->D\n```\n', {
                context: 'quicklook',
                documentGeneration: 'gen-w25-06',
            });
            const [hostA, hostB] = Array.from(preview.querySelectorAll('.mermaid'));

            // 1. W25-07: Fail Save SVG on B, start font-delayed Copy on A, trigger Copy PNG fallback on B, finish B, then release A's font!
            requestDiagramAction(hostB, 'svg');
            expect(posted).toHaveLength(1);
            const saveB = posted[0];
            diagramActionResult(saveB.id, saveB.generation, 'failed');

            // Start Copy on A (blocks on bundled font fetch)
            requestDiagramAction(hostA, 'copy');
            expect(posted).toHaveLength(1);

            // B's native save-to-copy recovery sends retryingCopy (or retrying + 'copy')
            diagramActionResult(saveB.id, saveB.generation, 'retrying', 'copy');
            diagramActionResult(saveB.id, saveB.generation, 'copied');

            // Release A's font fetch: A MUST be superseded and NEVER post to Swift!
            resolveFontFetch({ ok: true, arrayBuffer: async () => new Uint8Array([1, 2, 3]).buffer });
            await flushTimersAndMicrotasks(30);
            expect(posted).toHaveLength(1);

            // 2. W25-06: Bounded execution timeout unlocks a copy retry whose native receipt never arrives!
            setDiagramExecutionTimeoutForTesting(40);
            requestDiagramAction(hostB, 'svg');
            expect(posted).toHaveLength(2);
            const saveB2 = posted[1];
            diagramActionResult(saveB2.id, saveB2.generation, 'failed');
            diagramActionResult(saveB2.id, saveB2.generation, 'retryingCopy');
            // Blocked while in-flight
            requestDiagramAction(hostB, 'copy');
            expect(posted).toHaveLength(2);
            // After bounded timeout expires, hostB unlocks and accepts a fresh action!
            await flushTimersAndMicrotasks(70);
            requestDiagramAction(hostB, 'copy');
            expect(posted).toHaveLength(3);
        } finally {
            globalThis.fetch = origFetch;
        }
    });

    test('W25-08: currency price before Unicode Greek/symbol formula in CJK prose parses formula cleanly', () => {
        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md, 'w25-08');
        const html = md.render('售价 $5，角度为$θ$。');
        expect(sources.map(s => s.payload)).toEqual(['θ']);
        expect(html).toContain('售价 $5，角度为');
        expect(html).toContain('。');

        // Controls remain intact
        const mdCtrl = new MarkdownIt({ html: true });
        const ctrlSources = installMathSyntax(mdCtrl, 'w25-08-ctrl');
        mdCtrl.render('Value $5 + x$ and $5x$ here');
        expect(ctrlSources.map(s => s.payload)).toEqual(['5 + x', '5x']);
    });

    test('W25-09: unmatched $$ before blank-separated quote/list stops before a paired $$ block with a leading blank line', () => {
        const parse = (src: string) => {
            const md = new MarkdownIt();
            const sources = installMathSyntax(md, 'w25-09');
            const html = md.render(src);
            return { sources, html };
        };
        const quoteBlank = parse('$$unclosed\n\n> Important note\n\n$$\n\nx+1\n$$\n');
        expect(quoteBlank.html).toContain('<blockquote>');
        expect(quoteBlank.sources.map(s => s.payload.trim())).toEqual(['x+1']);

        const listBlank = parse('$$unclosed\n\n- List item\n\n$$\n\ny+2\n$$\n');
        expect(listBlank.html).toContain('<ul>');
        expect(listBlank.sources.map(s => s.payload.trim())).toEqual(['y+2']);

        const validIneq = parse('$$\nx\n> 0\n$$\n\n$$\nz = 1\n$$\n');
        expect(validIneq.sources).toHaveLength(2);
    });

    test('W25-10: line numbering does not join lines in mixed <pre class="hljs"><code>first\\n</code>second</pre>', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = '<pre class="hljs"><code>first\n</code>second</pre>';
        await window.renderMarkdown(doc, { context: 'app', showLineNumbers: false });
        const offText = preview.querySelector('pre')!.textContent;

        await window.renderMarkdown(doc, { context: 'app', showLineNumbers: true });
        const onText = preview.querySelector('pre')!.textContent;
        expect(onText).toBe(offText);
        expect(onText).toBe('first\nsecond');

        const exportedHtml = exportDocumentHTML();
        const parsed = new DOMParser().parseFromString(exportedHtml, 'text/html');
        expect(parsed.querySelector('pre')?.textContent).toBe('first\nsecond');
    });

    test('W25-11: raw HTML <code class="typst-placeholder"> inside mixed <pre> is preserved and does not block export', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = [
            '<pre>Before <code class="typst-placeholder">example</code> After</pre>',
            '',
            '```typst',
            'x + 1',
            '```',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app', enableTypst: true });
        expect(preview.textContent).toContain('Before example After');
        expect(renderTypstBlockMock).toHaveBeenCalledTimes(1);
        expect(renderTypstBlockMock).toHaveBeenCalledWith('x + 1');
        expect(preview.querySelector('.typst-error')).toBeNull();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');
    });

    test('W25-12: source diff removal markers do not alter row fingerprint across diff clear or top insertion', async () => {
        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('alpha\nitem-Y\nomega\n', 'default', 'alpha\nitem-X\nomega\n', {
            context: 'app',
            documentId: 'doc-w25-12',
            documentGeneration: 'gen-w25-12-1',
        });
        const rows = Array.from(preview.querySelectorAll<HTMLElement>('.source-diff-line'));
        rows.forEach((row, i) => {
            const r = new DOMRect(0, i === 1 ? 100 : i * 20, 400, 20);
            row.getBoundingClientRect = () => r;
            row.getClientRects = () => [r] as unknown as DOMRectList;
        });
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 500, 400);
        document.elementFromPoint = () => rows[1];

        const capturedWhileDiffVisible = captureReadingState();
        expect(capturedWhileDiffVisible.sourceLine).toBe(2);

        window.clearDiffMarks();
        const capturedAfterClear = captureReadingState();
        expect(capturedAfterClear.hash).toBe(capturedWhileDiffVisible.hash);

        // Insert 3 lines above `item-Y` so it shifts to line 5, then restore the snapshot!
        window.renderSource('new-1\nnew-2\nnew-3\nalpha\nitem-Y\nomega\n', 'default', undefined, {
            context: 'app',
            documentId: 'doc-w25-12',
            documentGeneration: 'gen-w25-12-2',
        });
        const newRows = Array.from(preview.querySelectorAll<HTMLElement>('.source-diff-line'));
        newRows.forEach((row, i) => {
            const r = new DOMRect(0, (i + 1) * 100, 400, 20);
            row.getBoundingClientRect = () => r;
            row.getClientRects = () => [r] as unknown as DOMRectList;
        });
        (window.scrollBy as jest.Mock).mockClear();
        restoreReadingState(capturedWhileDiffVisible);
        // Target is newRows[4] (top=500, saved top=100 -> delta=400), NOT old line 2 (top=200 -> delta=100)!
        expect(window.scrollBy).toHaveBeenCalledWith(expect.objectContaining({ top: 400 }));
    });

    test('W25-13: pausing Follow during async render keeps in-budget truncated YAML printable and export-ready', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const yamlLines = ['title: Test'];
        let total = yamlLines[0].length;
        let idx = 0;
        while (total < 265_000) {
            const line = `k${idx++}: ${'v'.repeat(80)}`;
            yamlLines.push(line);
            total += line.length + 1;
        }
        yamlLines.push('sentinel_end: FINAL_YAML_MARKER');
        const hugeDoc = `---\n${yamlLines.join('\n')}\n---\n\nBody\n`;

        window.setQuickLookFollow(true);
        await window.renderMarkdown(hugeDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w25-13',
            documentGeneration: 'gen-w25-13-a',
        });
        expect((await window.prepareExport()).status).toBe('ready');

        // Start an automatic update whose async math pauses while user scrolls up!
        let releaseMath!: () => void;
        let markMathStarted!: () => void;
        const mathStarted = new Promise<void>(resolve => { markMathStarted = resolve; });
        renderMathSourcesMock.mockImplementationOnce(() => new Promise(resolve => {
            releaseMath = () => resolve({ css: '', items: [], errors: [] });
            markMathStarted();
        }));
        const pendingUpdate = window.renderMarkdown(hugeDoc + '\n$x$\n', {
            context: 'quicklook',
            followFile: true,
            followAutomaticUpdate: true,
            documentId: 'doc-w25-13',
            documentGeneration: 'gen-w25-13-b',
        });
        await mathStarted;
        await flushTimersAndMicrotasks(20);
        Object.defineProperty(document.documentElement, 'scrollHeight', { configurable: true, value: 2000 });
        Object.defineProperty(window, 'innerHeight', { configurable: true, value: 600 });
        Object.defineProperty(window, 'scrollY', { configurable: true, value: 100 });
        window.dispatchEvent(new WheelEvent('wheel', { deltaY: -40 }));
        releaseMath();
        const res = await pendingUpdate;
        expect(res).toEqual({ pausedWhileWaiting: true });

        expect((await window.prepareExport()).status).toBe('ready');
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.textContent).toContain('FINAL_YAML_MARKER');
        window.dispatchEvent(new Event('afterprint'));
    });

    test('W25-14: at 200% zoom, restoring a heading marks that heading (not the previous section) as active in TOC', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.style.setProperty('zoom', '2');
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 800, 1200);
        preview.innerHTML = '<h1 id="sec-1">One</h1><p>p1</p><h1 id="sec-2">Two</h1><p>p2</p>';
        const h1 = preview.querySelector<HTMLElement>('#sec-1')!;
        const h2 = preview.querySelector<HTMLElement>('#sec-2')!;
        h1.style.scrollMarginTop = '80px';
        h2.style.scrollMarginTop = '80px';
        const r1 = new DOMRect(0, -100, 400, 30);
        const r2 = new DOMRect(0, 160, 400, 30);
        h1.getBoundingClientRect = () => r1;
        h1.getClientRects = () => [r1] as unknown as DOMRectList;
        h2.getBoundingClientRect = () => r2;
        h2.getClientRects = () => [r2] as unknown as DOMRectList;

        setReadingZoom(2, undefined, { silent: true, skipScrollAnchor: true });
        const tocContainer = document.getElementById('toc-container')!;
        const toc = new TableOfContents('toc-container');
        let activeId = '';
        const onHeading = (e: Event) => {
            const detail = (e as CustomEvent).detail as { id?: string } | string;
            activeId = typeof detail === 'object' ? (detail.id ?? '') : detail;
        };
        document.addEventListener('reading-heading', onHeading);
        try {
            toc.render([
                { level: 1, text: 'One', id: 'sec-1', children: [] },
                { level: 1, text: 'Two', id: 'sec-2', children: [] },
            ]);
            jumpToReadingTarget(h2);
            toc.syncActiveHeading();
            expect(tocContainer.querySelector('[aria-current="location"]')?.getAttribute('href')).toBe('#sec-2');
            expect(activeId).toBe('sec-2');
        } finally {
            document.removeEventListener('reading-heading', onHeading);
        }
    });

    test('W25-15: Follow incremental append preserves RTL direction of raw <div class="mermaid"> Arabic prose', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const base = '<div class="mermaid">مرحبا بالعالم</div>\n\nA\n\n';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w25-15',
            documentGeneration: 'gen-w25-15-a',
        };
        await window.renderMarkdown(base, baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, baseOpts);
        expect(preview.getAttribute('dir')).toBe('rtl');
        const rawDiv = preview.querySelector('div.mermaid');
        expect(rawDiv).not.toBeNull();

        const appendRes = await window.renderMarkdown('B\n', {
            ...baseOpts,
            followAppendBase: base.length,
            followAutomaticUpdate: true,
        });
        expect(appendRes).toBeUndefined();
        expect(preview.querySelector('div.mermaid')).toBe(rawDiv);
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W25-16: Typst timeout before diagnostic probe or during synchronous svg() never leaks unhandled rejection', async () => {
        let now = 1000;
        const dateSpy = jest.spyOn(Date, 'now').mockImplementation(() => now);
        const unhandled: unknown[] = [];
        const onUnhandled = (reason: unknown) => { unhandled.push(reason); };
        process.on('unhandledRejection', onUnhandled);

        let instanceCount = 0;
        try {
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
                            if (this.id === 1) {
                                // Consume entire deadline synchronously BEFORE returning a rejected promise!
                                now += 100;
                                return Promise.reject(new Error('late probe/compile failure'));
                            }
                            return Promise.resolve('<svg width="20"><path/></svg>');
                        }
                    },
                }));

                const typstNative = await import('../src/typst-native');
                typstNative.setTypstNativeTimeoutForTesting(50);
                await expect(typstNative.renderTypstViaNative('x + 1', () => true)).rejects.toThrow(/timed out/i);
                await flushTimersAndMicrotasks(20);
                expect(unhandled).toEqual([]);
                const ok = await typstNative.renderTypstViaNative('y + 2', () => true);
                expect(ok).toContain('typst-native');
                expect(instanceCount).toBe(2);
                typstNative.setTypstNativeTimeoutForTesting(15_000);
            });
        } finally {
            process.off('unhandledRejection', onUnhandled);
            jest.dontMock('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs');
            dateSpy.mockRestore();
        }
    });

    test('W25-17: completed diagram actions do not retain detached DOM hosts after document reload', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const posted: Array<{ id: string; generation: string }> = [];
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                diagramAction: { postMessage: (msg: { id: string; generation: string }) => posted.push(msg) },
            },
        };
        await window.renderMarkdown('```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'app',
            documentGeneration: 'gen-w25-17-a',
        });
        const host = preview.querySelector('.mermaid')!;
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(1);
        diagramActionResult(posted[0].id, posted[0].generation, 'copied');
        // Successful completion drops DOM host reference immediately!
        expect(getRetainedDiagramHostCountForTesting()).toBe(0);

        // Reload preview -> still 0 retained hosts; live failed action DOES retain host for retry!
        await window.renderMarkdown('```mermaid\ngraph LR\nC-->D\n```\n', {
            context: 'app',
            documentGeneration: 'gen-w25-17-b',
        });
        expect(getRetainedDiagramHostCountForTesting()).toBe(0);

        const host2 = preview.querySelector('.mermaid')!;
        requestDiagramAction(host2, 'copy');
        diagramActionResult(posted[1].id, posted[1].generation, 'failed');
        expect(getRetainedDiagramHostCountForTesting()).toBe(1);
        diagramActionResult(posted[1].id, posted[1].generation, 'retrying');
        diagramActionResult(posted[1].id, posted[1].generation, 'copied');
        expect(getRetainedDiagramHostCountForTesting()).toBe(0);
    });

    test('W25-19: stale playground render settling after a later render + navigate does not overwrite Navigated status', async () => {
        const html = fs.readFileSync(path.resolve(__dirname, '../acceptance.html'), 'utf8');
        const scriptMatch = /<script type="module">([\s\S]*?)<\/script>/.exec(html);
        expect(scriptMatch).not.toBeNull();
        const bodyScript = scriptMatch![1].replace(/import\s+['"][^'"]+['"];\s*/, '');

        let renderCount = 0;
        let currentGen = 0;
        let currentStatus = 'completed';
        let resolveFirstRender!: () => void;

        const statusEl = { textContent: 'Waiting' };
        const controlsEl = { open: false };
        const renderBtn: { onclick: (() => Promise<void>) | null } = { onclick: null };
        const navBtn: { onclick: (() => void) | null } = { onclick: null };
        const exportBtn: { onclick: (() => Promise<void>) | null } = { onclick: null };
        const fakeDoc = {
            getElementById: (id: string) => {
                if (id === 'input') return { value: '# Hi' };
                if (id === 'status') return statusEl;
                if (id === 'validation-controls') return controlsEl;
                if (id === 'context') return { value: 'app' };
                if (id === 'line') return { value: '1' };
                if (id === 'render') return renderBtn;
                if (id === 'navigate') return navBtn;
                if (id === 'export') return exportBtn;
                return null;
            },
            body: { appendChild: () => {} },
            createElement: () => ({ style: {} }),
        };
        const fakeWin = {
            lastRenderStatus: () => ({ generation: currentGen, status: currentStatus }),
            renderMarkdown: () => {
                renderCount++;
                if (renderCount === 1) {
                    currentGen++;
                    currentStatus = 'pending';
                    return new Promise<void>(resolve => { resolveFirstRender = resolve; });
                }
                currentGen++;
                currentStatus = 'completed';
                return Promise.resolve();
            },
            navigateDocumentPosition: () => true,
            prepareExport: async () => ({ status: 'ready' }),
            exportHTMLPackage: async () => ({ status: 'ok', html: '', slots: [] }),
        };

        vm.runInNewContext(bodyScript, { document: fakeDoc, window: fakeWin, Number, Error });
        // First auto-render A is still pending; trigger Render B and Navigate!
        await renderBtn.onclick!();
        expect(statusEl.textContent).toBe('Rendered');
        navBtn.onclick!();
        expect(statusEl.textContent).toBe('Navigated');

        // Release stale Render A: it MUST NOT overwrite Navigated!
        resolveFirstRender();
        await flushTimersAndMicrotasks(10);
        expect(statusEl.textContent).toBe('Navigated');
    });
});
