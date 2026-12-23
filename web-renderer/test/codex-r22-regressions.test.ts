const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
}));

const graphvizDotMock = jest.fn((_src: string) => (
    '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
));

let mathRenderOverride: ((sources: ReadonlyArray<{ id: string; payload: string }>) => Promise<{ items: Array<{ id: string; html: string }>; errors: never[]; css: string }>) | null = null;
let typstRenderOverride: ((src: string) => Promise<string>) | null = null;
let vegaToSVGOverride: (() => Promise<string>) | null = null;

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

jest.mock('@hpcc-js/wasm-graphviz', () => ({
    __esModule: true,
    Graphviz: {
        load: jest.fn(async () => ({
            dot: (src: string) => graphvizDotMock(src),
        })),
    },
}));

jest.mock('vega', () => {
    const actual = jest.requireActual('vega');
    return {
        ...actual,
        parse: jest.fn((spec: unknown) => (vegaToSVGOverride ? spec : actual.parse(spec))),
        View: jest.fn().mockImplementation((runtime: unknown, opts: unknown) => {
            if (vegaToSVGOverride) {
                return {
                    toSVG: () => vegaToSVGOverride!(),
                    finalize: jest.fn(),
                };
            }
            return new actual.View(runtime, opts);
        }),
    };
});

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

jest.mock('../src/typst-native', () => ({
    __esModule: true,
    renderTypstViaNative: jest.fn((src: string) => {
        if (typstRenderOverride) return typstRenderOverride(src);
        return Promise.resolve('<div class="typst-math-block typst-native"><svg viewBox="0 0 40 20"><text>typst</text></svg></div>');
    }),
}));

let capturedCopyController: import('../src/block-copy').CopyController | null = null;
jest.mock('../src/block-copy', () => {
    const actual = jest.requireActual('../src/block-copy');
    return {
        ...actual,
        installBlockCopy: jest.fn((...args: Parameters<typeof actual.installBlockCopy>) => {
            const controller = actual.installBlockCopy(...args);
            capturedCopyController = controller;
            return controller;
        }),
    };
});

import '../src/index';
import * as fs from 'fs';
import * as path from 'path';
import MarkdownIt from 'markdown-it';
import { TextEncoder } from 'util';
import { setReadingZoom, requestReadingZoom, requestPinchZoom, getCurrentReadingZoom } from '../src/reading-zoom';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { diagramForHost } from '../src/diagram-zoom-controls';
import { diagramSVG, requestDiagramAction, diagramActionResult } from '../src/diagram-actions';
import { rebindMermaidSVG } from '../src/mermaid-layout';
import { resolveSVGExportDimensions } from '../src/svg-image-layout';
import { findElementByAnchor } from '../src/anchor-navigation';
import {
    exportDocumentHTML,
    exportDocumentHTMLPackage,
    preloadBundledWebFonts,
    clearBundledWebFontCacheForTesting,
} from '../src/html-export';
import { installMathSyntax } from '../src/math-syntax';
import { separateMathLinks } from '../src/math-reference-links';
import { prepareMathPrint } from '../src/math-print';
import { rememberMathSource } from '../src/math-source-store';
import { feedbackGeneration, pendingFeedbackGeneration } from '../src/error-feedback';
import { jumpToReadingTarget, resetReadingHistory } from '../src/reading-state';
import { DiffAnimator } from '../src/diff-animator';
import { renderTypstViaNative } from '../src/typst-native';

Object.assign(globalThis, { TextEncoder });

function flushTimersAndMicrotasks(): Promise<void> {
    return new Promise(resolve => setTimeout(resolve, 0));
}

describe('Round 22 Codex audit regressions (W22-01..W22-40)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        mathRenderOverride = null;
        typstRenderOverride = null;
        vegaToSVGOverride = null;
        capturedCopyController = null;
        clearBundledWebFontCacheForTesting();
        resetReadingGeometryProbeForTesting();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
        }));
        graphvizDotMock.mockReset();
        graphvizDotMock.mockImplementation(() => (
            '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
        ));
        (renderTypstViaNative as jest.Mock).mockClear();
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        document.body.innerHTML =
            '<div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>' +
            '<div id="search-container"></div>' +
            '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        delete (window as { webkit?: unknown }).webkit;
        document.documentElement.dataset.uiLanguage = 'en';
        window.__fluxLang = 'en';
    });

    afterEach(() => {
        jest.useRealTimers();
        closeDiagramFocus({ restoreState: false });
        window.hideHelp?.();
        mathRenderOverride = null;
        typstRenderOverride = null;
        vegaToSVGOverride = null;
        clearBundledWebFontCacheForTesting();
        resetReadingGeometryProbeForTesting();
    });

    test('W22-01: deferred Source commit retires A, commits B, and preserves a newer staged C announcement', async () => {
        const domCommits: string[] = [];
        const selectionCopies: Array<{ id: string; generation: string; text: string }> = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: {
                domCommitted: { postMessage: (msg: { generation: string }) => domCommits.push(msg.generation) },
                selectionCopy: {
                    postMessage: (msg: { id: string; generation: string; text: string }) => {
                        selectionCopies.push(msg);
                        window.blockCopyResult?.(msg.id, msg.generation, true);
                    },
                },
            },
        };

        const baseOpts = {
            context: 'quicklook' as const,
            documentId: 'doc-w22-01',
            showCopyButtons: true,
            selectionCopy: true,
        };
        window.renderSource('Alpha line', 'default', undefined, { ...baseOpts, documentGeneration: 'gen-A' });
        expect(feedbackGeneration()).toBe('gen-A');
        expect(pendingFeedbackGeneration()).toBeNull();

        const preview = document.getElementById('markdown-preview')!;
        const textNode = preview.querySelector('.source-diff-line')!.firstChild!;
        const r = document.createRange();
        r.setStart(textNode, 0);
        r.setEnd(textNode, 5);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r);

        // Request deferred Source B with explicit generation, then announce C before releasing selection.
        const deferredB = window.renderSource('Beta line', 'default', 'Alpha line', { ...baseOpts, documentGeneration: 'gen-B' });
        expect(deferredB).toBeInstanceOf(Promise);
        window.setFeedbackGeneration('gen-C', { sameDocument: true });
        expect(pendingFeedbackGeneration()).toBe('gen-C');

        sel.removeAllRanges();
        await deferredB;

        expect(feedbackGeneration()).toBe('gen-B');
        expect(pendingFeedbackGeneration()).toBe('gen-C');
        expect(domCommits[domCommits.length - 1]).toBe('gen-B');

        // Render C without explicit documentGeneration: must inherit staged gen-C for both commit and selectionCopy.
        window.renderSource('Gamma line', 'default', 'Beta line', { ...baseOpts });
        expect(feedbackGeneration()).toBe('gen-C');
        expect(pendingFeedbackGeneration()).toBeNull();
        expect(domCommits[domCommits.length - 1]).toBe('gen-C');

        const gammaLineEl = preview.querySelector('.source-diff-line[data-source-line]')!;
        const r2 = document.createRange();
        r2.selectNodeContents(gammaLineEl);
        const origGetClientRects = Range.prototype.getClientRects;
        Range.prototype.getClientRects = (() => [{ top: 10, bottom: 24, left: 10, right: 50, width: 40, height: 14 }]) as unknown as typeof Range.prototype.getClientRects;
        try {
            sel.removeAllRanges();
            sel.addRange(r2);
            document.dispatchEvent(new Event('selectionchange'));
            await new Promise(resolve => requestAnimationFrame(() => resolve(undefined)));
            window.copyQuickLookSelection?.('plain');
            expect(selectionCopies.some(c => c.generation === 'gen-C')).toBe(true);
        } finally {
            Range.prototype.getClientRects = origGetClientRects;
        }

        // Control: deferred D alone with implicit generation clears pending cleanly after commit.
        window.setFeedbackGeneration('gen-D', { sameDocument: true });
        const deferredD = window.renderSource('Delta line', 'default', 'Gamma line', { ...baseOpts });
        sel.removeAllRanges();
        await deferredD;
        expect(feedbackGeneration()).toBe('gen-D');
        expect(pendingFeedbackGeneration()).toBeNull();
    });

    test('W22-02: half-open intervals parse cleanly across $, \\(...\\), surrounding links, and real unclosed labels', async () => {
        const parse = (src: string) => {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'w22-02');
            const html = md.render(src);
            return { sources, html };
        };

        const r1 = parse('Intervals $[0,1)$ and $(0,1]$');
        expect(r1.sources.map(s => s.payload)).toEqual(['[0,1)', '(0,1]']);

        const r2 = parse('Intervals \\([0,1)\\) and \\((0,1]\\)');
        expect(r2.sources.map(s => s.payload)).toEqual(['[0,1)', '(0,1]']);

        const r3 = parse('[Intervals $[0,1)$](path.md) and $(0,1]$');
        expect(r3.sources.map(s => s.payload)).toEqual(['[0,1)', '(0,1]']);
        expect(r3.html).toContain('href="path.md"');

        const r4 = parse('[unclosed label $(0,1]$');
        expect(r4.sources).toHaveLength(0);

        await window.renderMarkdown('Intervals $[0,1)$ and $(0,1]$', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelectorAll('mjx-container')).toHaveLength(2);
        expect(preview.querySelector('.math-error')).toBeNull();
    });

    test('W22-03: DOM insertion batches via DocumentFragment without exceeding small argument ceilings', async () => {
        const MAX_ARGS = 8;
        const preview = document.getElementById('markdown-preview')!;
        const origAppend = preview.append.bind(preview);
        const origPrepend = preview.prepend.bind(preview);
        const origReplace = preview.replaceChildren.bind(preview);
        const guard = (fn: (...nodes: (string | Node)[]) => void) =>
            jest.fn((...args: (string | Node)[]) => {
                if (args.length > MAX_ARGS) throw new RangeError('Maximum call stack size exceeded');
                return fn(...args);
            });
        preview.append = guard(origAppend) as unknown as typeof preview.append;
        preview.prepend = guard(origPrepend) as unknown as typeof preview.prepend;
        preview.replaceChildren = guard(origReplace) as unknown as typeof preview.replaceChildren;

        const manyParagraphs = Array.from({ length: 60 }, (_, i) => `P${i}`).join('\n\n') + '\n\n$x$\n';
        await window.renderMarkdown(manyParagraphs, { context: 'app', progressive: false });
        expect(preview.querySelector('.render-error')).toBeNull();
        expect(preview.querySelectorAll('p')).toHaveLength(61);

        // Tail-first progressive and incremental Follow also obey argument ceiling.
        const before = Array.from({ length: 30 }, (_, i) => `Line ${i}`).join('\n\n') + '\n\n';
        const qlOpts = { context: 'quicklook' as const, followFile: true, documentId: 'doc-w22-03' };
        await window.renderMarkdown(before, qlOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(before, qlOpts);
        const tail = Array.from({ length: 30 }, (_, i) => `Tail ${i}`).join('\n\n') + '\n';
        await window.renderMarkdown(tail, { ...qlOpts, followAppendBase: before.length });
        expect(preview.querySelector('.render-error')).toBeNull();
        expect(preview.querySelectorAll('p')).toHaveLength(60);
    });

    test('W22-04: omitted context resolves consistently for Typst engine selection and Quick Look selection guards', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // Establish explicit app shell context, then omit context: Typst must still invoke native compiler (not quicklook fallback).
        await window.renderMarkdown('# App init', { context: 'app', documentId: 'doc-w22-04-init' });
        await window.renderMarkdown('```typst\nx^2\n```');
        expect(document.documentElement.getAttribute('data-context')).toBe('app');
        expect(renderTypstViaNative).toHaveBeenCalledTimes(1);

        // After an explicit Quick Look render, reloading the same documentId with omitted context keeps Quick Look selection protection.
        await window.renderMarkdown('Hold this text', { context: 'quicklook', documentId: 'doc-w22-04' });
        const textNode = preview.querySelector('p')!.firstChild!;
        const r = document.createRange();
        r.setStart(textNode, 0);
        r.setEnd(textNode, 4);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r);

        let settled = false;
        const reload = window.renderMarkdown('Replaced text', { documentId: 'doc-w22-04' }).then(() => { settled = true; });
        await flushTimersAndMicrotasks();
        expect(settled).toBe(false);
        expect(preview.textContent).toContain('Hold this text');

        sel.removeAllRanges();
        await reload;
        expect(settled).toBe(true);
        expect(preview.textContent).toContain('Replaced text');
    });

    test('W22-05: Follow append heading colliding with retained Graphviz SVG ID falls back to unique IDs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const base = '```dot\ndigraph G { A -> B }\n```\n\nTail paragraph.\n\n';
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'doc-w22-05' };
        await window.renderMarkdown(base, opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, opts);

        const retainedGroup = preview.querySelector<SVGGElement>('.graphviz-diagram g[id]')!;
        const collidedId = retainedGroup.getAttribute('id')!;
        expect(collidedId).toMatch(/^flux-gv-\d+-node1$/);

        const appended = `## ${collidedId}\n\n[Jump](#${collidedId})\n`;
        await window.renderMarkdown(appended, { ...opts, followAppendBase: base.length });

        const matches = preview.querySelectorAll(`[id="${collidedId}"]`);
        expect(matches).toHaveLength(1);
        expect(matches[0].tagName).toBe('H2');
        expect(findElementByAnchor(collidedId)?.tagName).toBe('H2');

        const exportedDoc = new DOMParser().parseFromString(exportDocumentHTML(), 'text/html');
        expect(exportedDoc.querySelectorAll(`[id="${collidedId}"]`)).toHaveLength(1);
    });

    test('W22-06: raw HTML <div class="mermaid"> behaves identically across raw-only, Follow append, and fresh render', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const rawOnly = '<div class="mermaid">graph LR\nA-->B</div>\n\nTail paragraph.\n\n';
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'doc-w22-06' };

        await window.renderMarkdown(rawOnly, opts);
        expect(preview.querySelectorAll('.mermaid svg')).toHaveLength(0);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(rawOnly, opts);

        const fenced = '```mermaid\ngraph TD\nX-->Y\n```\n';
        await window.renderMarkdown(fenced, { ...opts, followAppendBase: rawOnly.length });
        const followSvgCount = preview.querySelectorAll('.mermaid svg').length;
        expect(followSvgCount).toBe(1);

        await window.renderMarkdown(rawOnly + fenced, { ...opts, followFile: false, documentId: 'doc-w22-06-fresh' });
        expect(preview.querySelectorAll('.mermaid svg')).toHaveLength(followSvgCount);
    });

    test('W22-07: split multi-block hidden HTML yields consistent RTL direction on fresh, Follow, and export', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const base = '<div hidden>\n\nabcdefghijklmnopqrstuvwxyz\n\n</div>\n\nمرحبا\n\nend';
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'doc-w22-07' };

        await window.renderMarkdown(base, opts);
        expect(preview.getAttribute('dir')).toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, opts);
        expect(preview.getAttribute('dir')).toBe('rtl');

        await window.renderMarkdown('!', { ...opts, followAppendBase: base.length });
        expect(preview.getAttribute('dir')).toBe('rtl');
        expect(exportDocumentHTML()).toContain('id="markdown-preview"');
        const exported = new DOMParser().parseFromString(exportDocumentHTML(), 'text/html');
        expect(exported.getElementById('markdown-preview')?.getAttribute('dir')).toBe('rtl');
    });

    test('W22-08: without native documentId, jumping on A while B waits on MathJax does not leak A into B history', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Top A\n\n[Jump](#sec-a)\n\n## Sec A\n\nBody A', { context: 'app', filename: 'a.md' });
        const secA = preview.querySelector<HTMLElement>('#sec-a')!;
        secA.scrollIntoView = jest.fn();

        let resolveMath!: (value: { items: Array<{ id: string; html: string }>; errors: never[]; css: string }) => void;
        mathRenderOverride = () => new Promise(res => { resolveMath = res; });

        const renderB = window.renderMarkdown('# Top B\n\n$x^2$\n\nBody B', { context: 'app', filename: 'b.md' });
        await flushTimersAndMicrotasks();

        // Attempt to jump on A's still-mounted DOM while B is pending.
        expect(jumpToReadingTarget(secA)).toBe(false);

        resolveMath({ items: [{ id: 'placeholder', html: '<mjx-container><svg></svg></mjx-container>' }], errors: [], css: '' });
        await renderB;

        const navButtons = document.querySelectorAll<HTMLButtonElement>('#reading-navigation button');
        expect(navButtons.length).toBeGreaterThanOrEqual(2);
        expect(navButtons[0].disabled).toBe(true);
    });

    test('W22-09: explicit same-file jump after domCommitted is not undone by late diagram completion', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# One\n\nIntro\n\n# Two\n\nBody', { context: 'app', documentId: 'doc-w22-09' });

        let resolveVega!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(res => { resolveVega = res; });

        const reload = window.renderMarkdown(
            '# One\n\nIntro\n\n# Two\n\n```vega-lite\n{"mark":"point"}\n```\n',
            { context: 'app', documentId: 'doc-w22-09' }
        );
        await flushTimersAndMicrotasks();

        const h2 = preview.querySelector<HTMLElement>('#two')!;
        h2.scrollIntoView = jest.fn();
        expect(jumpToReadingTarget(h2)).toBe(true);
        (window.scrollBy as jest.Mock).mockClear();

        resolveVega('<svg viewBox="0 0 100 50"><rect width="100" height="50"/></svg>');
        await reload;

        // Must NOT call restorative scrollBy back to pre-reload anchor.
        expect(window.scrollBy).not.toHaveBeenCalled();

        // Control: without user navigation, reload restores anchor normally.
        vegaToSVGOverride = () => Promise.resolve('<svg viewBox="0 0 100 50"><rect width="100" height="50"/></svg>');
        await window.renderMarkdown(
            '# One\n\nIntro\n\n# Two\n\n```vega-lite\n{"mark":"point"}\n```\n',
            { context: 'app', documentId: 'doc-w22-09' }
        );
        expect(window.scrollBy).toHaveBeenCalled();
    });

    test('W22-10: first-open direct and queued zoom gestures survive delayed diagram completion', async () => {
        let resolveTypst!: (html: string) => void;
        typstRenderOverride = () => new Promise<string>(res => { resolveTypst = res; });

        const firstDirect = window.renderMarkdown('```typst\nx+1\n```', {
            context: 'app',
            documentId: 'doc-w22-10-a',
            initialZoom: 1.0,
        });
        await flushTimersAndMicrotasks();
        setReadingZoom(1.6, undefined, { silent: true, skipScrollAnchor: true });
        resolveTypst('<div class="typst-math-block typst-native"><svg viewBox="0 0 40 20"></svg></div>');
        await firstDirect;
        expect(getCurrentReadingZoom()).toBeCloseTo(1.6, 5);

        // Queued zoom frame + stored readingState.
        let resolveTypst2!: (html: string) => void;
        typstRenderOverride = () => new Promise<string>(res => { resolveTypst2 = res; });
        const firstQueued = window.renderMarkdown('```typst\ny+1\n```', {
            context: 'app',
            documentId: 'doc-w22-10-b',
            initialZoom: 1.0,
            readingState: { id: '', hash: '', index: 0, top: 0, scrollY: 0, zoom: 1.0 },
        });
        await flushTimersAndMicrotasks();
        requestReadingZoom(1.5);
        resolveTypst2('<div class="typst-math-block typst-native"><svg viewBox="0 0 40 20"></svg></div>');
        await firstQueued;
        expect(getCurrentReadingZoom()).toBeCloseTo(1.5, 5);

        // Control: untouched document still applies initialZoom.
        typstRenderOverride = null;
        await window.renderMarkdown('# Untouched', {
            context: 'app',
            documentId: 'doc-w22-10-c',
            initialZoom: 1.25,
        });
        expect(getCurrentReadingZoom()).toBeCloseTo(1.25, 5);
    });

    test('W22-11: Quick Look theme swap checks Focus and preview targets atomically so moving selection to chart B is preserved', async () => {
        jest.useFakeTimers();
        const preview = document.getElementById('markdown-preview')!;
        const md = '```mermaid\ngraph TD\nA-->B\n```\n\n```mermaid\ngraph TD\nC-->D\n```\n';
        await window.renderMarkdown(md, { context: 'quicklook', documentId: 'doc-w22-11' });

        const charts = Array.from(preview.querySelectorAll<HTMLElement>('.mermaid'));
        expect(charts).toHaveLength(2);
        const origSvgB = charts[1].querySelector('svg')!;
        expect(openDiagramFocus(charts[0])).toBe(true);

        // Select text inside focused chart A.
        const textA = charts[0].querySelector('svg text')!.firstChild!;
        const sel = window.getSelection()!;
        const rA = document.createRange();
        rA.setStart(textA, 0);
        rA.setEnd(textA, 3);
        sel.removeAllRanges();
        sel.addRange(rA);

        window.updateTheme('dark');
        await Promise.resolve();
        await Promise.resolve();

        // Close Focus and immediately move selection to chart B in preview before the 50ms poll resolves.
        closeDiagramFocus({ restoreState: false });
        const textB = origSvgB.querySelector('text')!.firstChild!;
        const rB = document.createRange();
        rB.setStart(textB, 0);
        rB.setEnd(textB, 3);
        sel.removeAllRanges();
        sel.addRange(rB);

        jest.advanceTimersByTime(150);
        await Promise.resolve();
        await Promise.resolve();
        // Chart B must STILL retain its original SVG while selected!
        expect(charts[1].querySelector('svg')).toBe(origSvgB);

        sel.removeAllRanges();
        jest.advanceTimersByTime(100);
        await Promise.resolve();
        await Promise.resolve();
        expect(charts[1].querySelector('svg')).not.toBe(origSvgB);
    });

    test('W22-12: unrelated Quick Look paragraph selection does not stall theme refresh or export, while chart selection still defers', async () => {
        jest.useFakeTimers();
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Plain paragraph text\n\n```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'quicklook',
            documentId: 'doc-w22-12',
        });
        const chart = preview.querySelector<HTMLElement>('.mermaid')!;
        const origSvg = chart.querySelector('svg')!;
        const pText = preview.querySelector('p')!.firstChild!;
        const sel = window.getSelection()!;
        const rP = document.createRange();
        rP.setStart(pText, 0);
        rP.setEnd(pText, 5);
        sel.removeAllRanges();
        sel.addRange(rP);

        window.updateTheme('dark');
        for (let i = 0; i < 6; i++) await Promise.resolve();
        expect(chart.querySelector('svg')).not.toBe(origSvg);

        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');

        // Control: selection inside chart itself still delays theme swap.
        const darkSvg = chart.querySelector('svg')!;
        const chartText = darkSvg.querySelector('text')!.firstChild!;
        const rC = document.createRange();
        rC.setStart(chartText, 0);
        rC.setEnd(chartText, 3);
        sel.removeAllRanges();
        sel.addRange(rC);

        window.updateTheme('default');
        for (let i = 0; i < 6; i++) await Promise.resolve();
        jest.advanceTimersByTime(150);
        for (let i = 0; i < 6; i++) await Promise.resolve();
        expect(chart.querySelector('svg')).toBe(darkSvg);

        sel.removeAllRanges();
        jest.advanceTimersByTime(100);
        for (let i = 0; i < 6; i++) await Promise.resolve();
        expect(chart.querySelector('svg')).not.toBe(darkSvg);
    });

    test('W22-13: queued diagram pinch does not compute scroll deltas from a detached SVG after rebindMermaidSVG', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', { context: 'app', documentId: 'doc-w22-13' });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const viewport = host.querySelector<HTMLElement>('.mermaid-viewport')!;
        const oldSvg = host.querySelector<SVGSVGElement>('svg')!;
        oldSvg.getBoundingClientRect = jest.fn(() => new DOMRect(10, 20, 120, 60));
        viewport.getBoundingClientRect = () => new DOMRect(0, 0, 200, 100);
        Object.defineProperty(viewport, 'offsetWidth', { value: 200, configurable: true });
        document.elementFromPoint = () => oldSvg;

        const queuedFrames: FrameRequestCallback[] = [];
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            queuedFrames.push(cb);
            return queuedFrames.length;
        });

        requestPinchZoom(1, 0.5, { x: 70, y: 50, gesture: 7 });
        (oldSvg.getBoundingClientRect as jest.Mock).mockClear();
        (window.scrollBy as jest.Mock).mockClear();

        // Replace SVG via theme refresh rebind before the pinch animation frame executes.
        const newSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        newSvg.setAttribute('viewBox', '0 0 120 60');
        newSvg.getBoundingClientRect = () => new DOMRect(10, 20, 180, 90);
        viewport.replaceChildren(newSvg);
        rebindMermaidSVG(host, newSvg);

        while (queuedFrames.length) queuedFrames.shift()!(16);

        expect(oldSvg.getBoundingClientRect).not.toHaveBeenCalled();
        expect(window.scrollBy).not.toHaveBeenCalled();
        expect(viewport.scrollLeft).toBe(0);
    });

    test('W22-14: separateMathLinks preserves SVG-only prefix and handles whitespace-only enclosing links', () => {
        const makeNestedLink = (href: string, prefixNodes: Node[], suffixNodes: Node[], eqHref: string) => {
            const wrap = document.createElement('div');
            const outer = document.createElement('a');
            outer.href = href;
            prefixNodes.forEach(n => outer.appendChild(n));
            const formula = document.createElement('span');
            formula.className = 'flux-math-source';
            const inner = document.createElement('a');
            inner.className = 'math-reference-link';
            inner.href = eqHref;
            inner.textContent = '(1)';
            formula.appendChild(inner);
            outer.appendChild(formula);
            suffixNodes.forEach(n => outer.appendChild(n));
            wrap.appendChild(outer);
            return { wrap, formula };
        };

        const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        svg.setAttribute('width', '16');
        svg.setAttribute('height', '16');
        const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
        rect.setAttribute('width', '16');
        rect.setAttribute('height', '16');
        svg.appendChild(rect);
        const iconCase = makeNestedLink('https://example.com/icon', [svg], [], '#eq-1');
        separateMathLinks(iconCase.formula);
        expect(iconCase.wrap.querySelectorAll('svg rect')).toHaveLength(1);
        expect(iconCase.wrap.querySelector('a[href="https://example.com/icon"] svg')).not.toBeNull();
        expect(iconCase.wrap.querySelector('a[href="#eq-1"]')).not.toBeNull();

        const wsCase = makeNestedLink(
            'https://example.com/only-ws',
            [document.createTextNode('   ')],
            [document.createTextNode('   ')],
            '#eq-2'
        );
        separateMathLinks(wsCase.formula);
        const extLinks = Array.from(wsCase.wrap.querySelectorAll<HTMLAnchorElement>('a[href="https://example.com/only-ws"]'));
        expect(extLinks).toHaveLength(1);
        expect(extLinks[0].textContent?.trim()).toBe('https://example.com/only-ws');
    });

    test('W22-15: unmatched $$ opener stops before blank-separated quote or list while preserving valid multiline inequalities', () => {
        const parse = (src: string) => {
            const md = new MarkdownIt();
            const sources = installMathSyntax(md, 'w22-15');
            const html = md.render(src);
            return { sources, html };
        };

        const quoteCase = parse('$$unclosed\n\n> Important note\n\n$$\nx+1\n$$\n');
        expect(quoteCase.html).toContain('<blockquote>');
        expect(quoteCase.sources.map(s => s.payload.trim())).toEqual(['x+1']);

        const listCase = parse('$$unclosed\n\n- List item\n\n$$\ny+2\n$$\n');
        expect(listCase.html).toContain('<ul>');
        expect(listCase.sources.map(s => s.payload.trim())).toEqual(['y+2']);

        const validMultiline = parse('$$\nx\n> 0\n$$\n\n$$\nz = 1\n$$\n');
        expect(validMultiline.sources).toHaveLength(2);
        expect(validMultiline.sources[0].payload).toContain('> 0');
    });

    test('W22-16 & W22-37: prepareMathPrint fits transpiled Typst and reports honest scale + readable fallback for 4x wide formulas', () => {
        const root = document.createElement('div');
        root.innerHTML =
            '<div class="flux-math-source" id="ordinary"><mjx-container><svg width="2000px" height="20px"></svg></mjx-container></div>' +
            '<div class="typst-math-block typst-transpiled" id="typst"><mjx-container><svg width="800px" height="20px"></svg></mjx-container></div>';
        document.body.appendChild(root);
        const ordinary = root.querySelector<HTMLElement>('#ordinary')!;
        const typst = root.querySelector<HTMLElement>('#typst')!;
        rememberMathSource(ordinary, '$$a_1 + a_2 + \\dots + a_{100}$$');
        const ordinarySvg = ordinary.querySelector<SVGSVGElement>('svg')!;
        const typstSvg = typst.querySelector<SVGSVGElement>('svg')!;
        ordinarySvg.getBoundingClientRect = () => new DOMRect(0, 0, 2000, 20);
        typstSvg.getBoundingClientRect = () => new DOMRect(0, 0, 800, 20);

        const undo = prepareMathPrint(root, 500);
        expect(typst.getAttribute('data-math-print-scale')).toBe('0.625');
        expect(typstSvg.style.width).toBe('500px');
        expect(typstSvg.style.maxWidth).toBe('100%');
        expect(typst.getAttribute('data-math-print-overflow')).toBeNull();

        expect(ordinary.getAttribute('data-math-print-scale')).toBe('0.250');
        expect(ordinarySvg.style.width).toBe('500px');
        expect(ordinary.getAttribute('data-math-print-overflow')).toBe('true');
        expect(ordinary.querySelector('.math-print-overflow-source')?.textContent).toContain('a_{100}');

        undo();
        expect(typst.getAttribute('data-math-print-scale')).toBeNull();
        expect(ordinary.getAttribute('data-math-print-scale')).toBeNull();
        expect(ordinary.getAttribute('data-math-print-overflow')).toBeNull();
        expect(ordinary.querySelector('.math-print-overflow-source')).toBeNull();
        root.remove();

        const typstCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/typst.css'), 'utf8');
        expect(typstCss).toContain('.typst-math-block.typst-transpiled mjx-container > svg');
    });

    test('W22-17: dark transparent Vega chart gets print dark backdrop while white chart does not', async () => {
        const preview = document.getElementById('markdown-preview')!;
        vegaToSVGOverride = () => Promise.resolve('<svg viewBox="0 0 100 50"><text fill="#e6edf3">Axis</text></svg>');
        const md =
            '```vega-lite\n{"background":"transparent","mark":"text"}\n```\n\n' +
            '```vega-lite\n{"background":"white","mark":"text"}\n```\n';
        await window.renderMarkdown(md, { context: 'app', theme: 'dark', documentId: 'doc-w22-17' });

        const diagrams = Array.from(preview.querySelectorAll<HTMLElement>('.vega-diagram'));
        expect(diagrams).toHaveLength(2);
        expect(diagrams[0].getAttribute('data-vega-dark-backdrop')).toBe('true');
        expect(diagrams[1].getAttribute('data-vega-dark-backdrop')).toBeNull();

        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).toContain('.vega-diagram[data-vega-dark-backdrop="true"]');

        window.updateTheme('default');
        await flushTimersAndMicrotasks();
        expect(diagrams[0].getAttribute('data-vega-dark-backdrop')).toBeNull();
    });

    test('W22-18: resolveSVGExportDimensions respects inline auto height/width overriding numeric attributes', () => {
        const mk = (markup: string) => {
            const tpl = document.createElement('template');
            tpl.innerHTML = markup;
            return tpl.content.firstElementChild as SVGSVGElement;
        };
        const autoH = mk('<svg viewBox="0 0 100 50" width="100" height="50" style="width:200px;height:auto"></svg>');
        expect(resolveSVGExportDimensions(autoH)).toEqual({ width: 200, height: 100 });

        const autoW = mk('<svg viewBox="0 0 100 50" width="100" height="50" style="width:auto;height:100px"></svg>');
        expect(resolveSVGExportDimensions(autoW)).toEqual({ width: 200, height: 100 });

        const explicitBoth = mk('<svg viewBox="0 0 100 50" width="200" height="50"></svg>');
        expect(resolveSVGExportDimensions(explicitBoth)).toEqual({ width: 200, height: 50 });
    });

    test('W22-19: standalone Mermaid SVG export embeds KaTeX stylesheet rules and font-face for foreignObject labels', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const style = document.createElement('style');
        style.textContent =
            '@font-face { font-family: "KaTeX_Test"; src: url("data:font/woff2;base64,AAAA"); }' +
            '.katex .mfrac { position: relative; top: -0.4em; border-bottom: 1px solid currentColor; }';
        document.head.appendChild(style);
        try {
            mermaidRenderMock.mockResolvedValueOnce({
                svg: '<svg viewBox="0 0 200 100" width="200" height="100"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="katex"><span class="mfrac">a/b</span></span></div></foreignObject></svg>',
            });
            await window.renderMarkdown('```mermaid\ngraph TD\nA["$$\\frac{a}{b}$$"]\n```\n', { context: 'app' });
            const host = preview.querySelector<HTMLElement>('.mermaid')!;
            const serialized = diagramSVG(host);
            expect(serialized).toContain('@font-face');
            expect(serialized).toContain('data:font/woff2;base64,AAAA');
            expect(serialized).toContain('.katex .mfrac');
            expect(serialized).toContain('position: relative');
        } finally {
            style.remove();
        }
    });

    test('W22-20: sync exportHTML fails explicitly on uncached bundled KaTeX font and succeeds once preloaded', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# KaTeX font test', { context: 'app' });
        preview.innerHTML = '<div class="mermaid"><span class="katex">x</span></div>';
        const style = document.createElement('style');
        style.textContent = '@font-face { font-family: "KaTeX_Main"; src: url("flux-renderer://bundle/KaTeX_Main.woff2"); }';
        document.head.appendChild(style);

        const origFetch = (globalThis as { fetch?: unknown }).fetch;
        try {
            expect(() => exportDocumentHTML()).toThrow(/bundled web fonts/i);

            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({
                ok: true,
                arrayBuffer: async () => new Uint8Array([0x77, 0x4f, 0x46, 0x32]).buffer,
            }));
            expect(await preloadBundledWebFonts()).toBe(true);
            const html = exportDocumentHTML();
            expect(html).toContain('data:font/woff2;base64,');
            expect(html).not.toContain('flux-renderer://bundle/KaTeX_Main.woff2');
        } finally {
            style.remove();
            (globalThis as { fetch?: unknown }).fetch = origFetch;
        }
    });

    test('W22-21: exportDocumentHTMLPackage materializes blob SVG images into data URIs or fails explicitly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Blob test', { context: 'app' });
        preview.innerHTML = '<svg viewBox="0 0 10 10"><image href="blob:https://app.local/tile-1"></image></svg>';

        const origFetch = (globalThis as { fetch?: unknown }).fetch;
        try {
            // Sync export refuses transient blob URL.
            expect(() => exportDocumentHTML()).toThrow(/blob/i);

            // Async package materializes valid blob bytes into self-contained data URI.
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({
                ok: true,
                headers: { get: () => 'image/png' },
                arrayBuffer: async () => new Uint8Array([137, 80, 78, 71]).buffer,
            }));
            const okPkg = await exportDocumentHTMLPackage();
            expect(okPkg.status).toBe('ok');
            expect(okPkg.html).toContain('data:image/png;base64,');
            expect(okPkg.html).not.toContain('blob:https://app.local/tile-1');

            // Unreadable blob causes explicit package failure.
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({ ok: false }));
            const failPkg = await exportDocumentHTMLPackage();
            expect(failPkg.status).toBe('failed');
            expect(failPkg.error).toBe('blob-image-unavailable');
        } finally {
            (globalThis as { fetch?: unknown }).fetch = origFetch;
        }
    });

    test('W22-22: fuzzy anchor repair indexes clone once in O(H + L) and leaves ambiguous variants unchanged', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Anchor repair test', { context: 'app' });
        const buildDoc = (count: number) => {
            const headings = Array.from({ length: count }, (_, i) => `<h2 id="sec-${i}">Sec ${i}</h2>`).join('');
            const ambig = '<h2 id="foo-bar">Foo Bar</h2><h2 id="Foo-Bar">Foo Bar 2</h2>';
            const links = Array.from({ length: count }, (_, i) => `<a href="#missing-${i}">m</a><a href="#SEC_${i}">f</a>`).join('')
                + '<a id="ambig-link" href="#foobar">Ambig</a>';
            return headings + ambig + links;
        };

        preview.innerHTML = buildDoc(25);
        const origQSA = Element.prototype.querySelectorAll;
        let anchorQueries = 0;
        const spy = jest.spyOn(Element.prototype, 'querySelectorAll').mockImplementation(function (this: Element, sel: string) {
            if (sel === '[id], [data-heading-slug]') anchorQueries++;
            return origQSA.call(this, sel);
        });
        try {
            const html = exportDocumentHTML();
            expect(anchorQueries).toBe(1);
            const parsed = new DOMParser().parseFromString(html, 'text/html');
            expect(parsed.getElementById('ambig-link')?.getAttribute('href')).toBe('#foobar');
            expect(parsed.querySelector('a[href="#sec-0"]')).not.toBeNull();
        } finally {
            spy.mockRestore();
        }
    });

    test('W22-23: clearing Find marks in Preview and diff marks in Source preserves live backward selection', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Alpha beta gamma delta', { context: 'app' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container .search-input')!;
        input.value = 'beta';
        input.dispatchEvent(new Event('input'));

        const hl = preview.querySelector<HTMLElement>('.search-highlight')!;
        const hlText = hl.firstChild as Text;
        const sel = window.getSelection()!;
        sel.setBaseAndExtent(hlText, 3, hlText, 1); // backward "et"
        window.hideSearch();
        expect(sel.isCollapsed).toBe(false);
        expect(sel.toString()).toBe('et');
        expect(sel.anchorOffset).toBeGreaterThan(sel.focusOffset);

        // Source view diff-char-added backward selection across clearDiffMarks.
        window.renderSource('hello world', 'default', 'hello earth', { context: 'app', documentId: 'doc-w22-23-src' });
        const added = preview.querySelector<HTMLElement>('.diff-char-added')!;
        const addedText = added.firstChild as Text;
        sel.setBaseAndExtent(addedText, addedText.data.length, addedText, 1);
        const expectedBefore = sel.toString();
        window.clearDiffMarks();
        expect(sel.isCollapsed).toBe(false);
        expect(sel.toString()).toBe(expectedBefore);
        expect(sel.anchorOffset).toBeGreaterThan(sel.focusOffset);
    });

    test('W22-24: root-boundary Preview selection around heading next to display math survives print', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Heading\n\n$$\nx+1\n$$\n', { context: 'app' });
        const h1 = preview.querySelector('h1')!;
        const r = document.createRange();
        r.selectNode(h1);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r);
        expect(sel.anchorNode).toBe(preview);

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));

        expect(sel.isCollapsed).toBe(false);
        expect(sel.anchorNode).toBe(preview);
        expect(sel.toString().trim()).toBe('Heading');
    });

    test('W22-25: backward SVG text selection inside Diagram Focus survives print', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', { context: 'app' });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        const stage = document.querySelector<HTMLElement>('#diagram-focus .focus-stage')!;
        stage.scrollLeft = 24;
        stage.scrollTop = 12;

        const svgText = host.querySelector('svg text')!.firstChild as Text;
        const sel = window.getSelection()!;
        sel.setBaseAndExtent(svgText, 4, svgText, 1); // backward "har"

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));

        expect(sel.isCollapsed).toBe(false);
        expect(sel.toString()).toBe('har');
        expect(sel.anchorOffset).toBeGreaterThan(sel.focusOffset);
        expect(stage.scrollLeft).toBe(24);
        expect(stage.scrollTop).toBe(12);
    });

    test('W22-26: whole named footnote Markdown copy filters hidden descendants', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Body[^n]\n\n[^n]: visible <span hidden>draft</span>\n', { context: 'app' });
        const note = preview.querySelector<HTMLElement>('section.footnotes li.footnote-item')!;
        const r = document.createRange();
        r.selectNodeContents(note);
        const md = selectedContent(preview, r, 'markdown');
        expect(md).toContain('[^n]:');
        expect(md).toContain('visible');
        expect(md).not.toContain('draft');
    });

    test('W22-27: Block Copy and selected plain text agree on visibility:hidden descendants and visible overrides', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<pre><code>visible<span style="visibility:hidden">draft<span style="visibility:visible">keep</span></span></code></pre>',
            { context: 'app', showCopyButtons: true }
        );
        const pre = preview.querySelector<HTMLElement>('pre')!;
        const r = document.createRange();
        r.selectNodeContents(pre.querySelector('code')!);
        const plainSelected = selectedContent(preview, r, 'plain');
        const blockCopied = blockPlainText(pre);
        expect(plainSelected).toBe('visiblekeep');
        expect(blockCopied).toBe(plainSelected);
    });

    test('W22-28: inline formula copy failures retain distinct source line ranges without extra DOM gutter targets', async () => {
        const recorded: Array<{ id: string; lineStart?: number; lineEnd?: number }> = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: {
                errorFeedback: {
                    postMessage: (msg: { action?: string; id?: string; lineStart?: number; lineEnd?: number }) => {
                        if (msg.action === 'record' && msg.id) {
                            recorded.push({ id: msg.id, lineStart: msg.lineStart, lineEnd: msg.lineEnd });
                        }
                    },
                },
            },
        };
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('One $x$\n\nTwo $y$', {
            context: 'app',
            showCopyButtons: true,
            documentGeneration: 'gen-w22-28',
        });
        const inlineMath = Array.from(preview.querySelectorAll<HTMLElement>('span.flux-math-source'));
        expect(inlineMath).toHaveLength(2);
        // No extra `[data-source-line]` added onto inline math spans.
        expect(inlineMath[0].hasAttribute('data-source-line')).toBe(false);
        expect(inlineMath[1].hasAttribute('data-source-line')).toBe(false);

        await capturedCopyController!.copy(inlineMath[0]);
        await capturedCopyController!.copy(inlineMath[1]);
        await flushTimersAndMicrotasks();

        const lines = recorded.filter(r => r.lineStart !== undefined);
        expect(lines.map(l => l.lineStart)).toEqual(expect.arrayContaining([1, 3]));
        const ids = new Set(lines.map(l => l.id));
        expect(ids.size).toBe(2);
    });

    test('W22-29: pre-resolved local-md SVG image failures keep local provenance and recovery action', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<svg viewBox="0 0 10 10"><image href="LOCAL-MD:///figures/plot.png"></image></svg>', {
            context: 'app',
            canChooseImageFolder: true,
            documentGeneration: 'gen-w22-29a',
        });
        let img = preview.querySelector('svg image')!;
        img.dispatchEvent(new Event('error'));
        await flushTimersAndMicrotasks();
        expect(img.getAttribute('data-image-provenance')).toBe('local');
        expect(preview.querySelector('[data-feedback-action="recover"]')?.textContent).toBe('Choose Image Folder…');

        await window.renderMarkdown('<svg viewBox="0 0 10 10"><image href="local-md:///figures/plot.png"></image></svg>', {
            context: 'app',
            canChooseImageFolder: false,
            documentGeneration: 'gen-w22-29b',
        });
        img = preview.querySelector('svg image')!;
        img.dispatchEvent(new Event('error'));
        await flushTimersAndMicrotasks();
        expect(preview.querySelector('[data-feedback-action="recover"]')?.textContent).toBe('Open in Editor');
    });

    test('W22-30: scrollReadingSurface routes to Help modal without scrolling background or pausing Follow', async () => {
        await window.renderMarkdown('Long content\n\n'.repeat(20), {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w22-30',
        });
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().paused).toBe(false);

        expect(window.showHelp()).toBe(true);
        const helpBody = document.querySelector<HTMLElement>('#help-overlay .help-body')!;
        helpBody.scrollBy = jest.fn();
        (window.scrollBy as jest.Mock).mockClear();

        window.scrollReadingSurface(0, 120);
        expect(window.scrollBy).not.toHaveBeenCalled();
        expect(helpBody.scrollBy).toHaveBeenCalledWith(0, 120);
        expect(window.quickLookFollowStatus().paused).toBe(false);
    });

    test('W22-31: diagramActionResult ignores contradictory receipts after terminal outcome while allowing openApp transition', async () => {
        const posted: Array<{ id: string; generation: string }> = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: {
                diagramAction: { postMessage: (msg: { id: string; generation: string }) => posted.push(msg) },
            },
        };
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', { context: 'app', documentGeneration: 'gen-w22-31' });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;

        requestDiagramAction(host, 'copy');
        const first = posted[posted.length - 1];
        diagramActionResult(first.id, first.generation, 'copied');
        const hud = document.getElementById('zoom-feedback')!;
        const copiedText = hud.textContent;
        diagramActionResult(first.id, first.generation, 'cancelled');
        expect(hud.textContent).toBe(copiedText);

        // openApp handoff can transition to saved, then rejects later contradiction.
        requestDiagramAction(host, 'png');
        const second = posted[posted.length - 1];
        diagramActionResult(second.id, second.generation, 'openApp');
        diagramActionResult(second.id, second.generation, 'saved');
        const savedText = hud.textContent;
        diagramActionResult(second.id, second.generation, 'cancelled');
        expect(hud.textContent).toBe(savedText);
    });

    test('W22-32: multi-line highlighted HTML keeps authored anchor ID on first line clone only', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<pre class="hljs"><code><span id="example-range">one\ntwo</span></code></pre>', {
            context: 'app',
            showLineNumbers: true,
        });
        expect(preview.querySelectorAll('#example-range')).toHaveLength(1);
        expect(preview.textContent).toContain('one');
        expect(preview.textContent).toContain('two');
    });

    test('W22-33: authored raw HTML heading does not clear TOC active item or desync breadcrumb', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# First\n\n<h2 id="aside-heading">Aside</h2>\n\nBody paragraph', { context: 'app' });
        const h1 = preview.querySelector<HTMLElement>('#first')!;
        const h2 = preview.querySelector<HTMLElement>('#aside-heading')!;
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 800, 1200);
        h1.getBoundingClientRect = () => new DOMRect(0, -200, 800, 30);
        h2.getBoundingClientRect = () => new DOMRect(0, -20, 800, 24);
        h1.getClientRects = () => [new DOMRect(0, -200, 800, 30)] as unknown as DOMRectList;
        h2.getClientRects = () => [new DOMRect(0, -20, 800, 24)] as unknown as DOMRectList;

        window.dispatchEvent(new Event('scroll'));
        await new Promise(resolve => requestAnimationFrame(() => resolve(undefined)));

        const activeLinks = document.querySelectorAll('#toc-container .toc-link[aria-current="location"]');
        expect(activeLinks).toHaveLength(1);
        expect(activeLinks[0].getAttribute('href')).toBe('#first');
        expect(document.querySelector('#reading-status .reading-current')?.textContent).toBe('First');
    });

    test('W22-34: help-overlay.css declares physical top/right/bottom/left fallbacks before inset', () => {
        const css = fs.readFileSync(path.resolve(__dirname, '../src/styles/help-overlay.css'), 'utf8');
        const idxTop = css.indexOf('top: 0;');
        const idxRight = css.indexOf('right: 0;');
        const idxBottom = css.indexOf('bottom: 0;');
        const idxLeft = css.indexOf('left: 0;');
        const idxInset = css.indexOf('inset: 0;');
        expect(idxTop).toBeGreaterThan(-1);
        expect(idxRight).toBeGreaterThan(idxTop);
        expect(idxBottom).toBeGreaterThan(idxRight);
        expect(idxLeft).toBeGreaterThan(idxBottom);
        expect(idxInset).toBeGreaterThan(idxLeft);
    });

    test('W22-35: Help Cmd/Ctrl hold timer is cancelled by wheel or scrollReadingSurface while pure hold still opens Help', async () => {
        jest.useFakeTimers();
        await window.renderMarkdown('# Hold test', { context: 'app' });

        // Hold interrupted by wheel must NOT open Help.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Meta', bubbles: true }));
        jest.advanceTimersByTime(1000);
        window.dispatchEvent(new Event('wheel'));
        jest.advanceTimersByTime(1500);
        expect(document.querySelector('#help-overlay.help-overlay-visible')).toBeNull();
        document.dispatchEvent(new KeyboardEvent('keyup', { key: 'Meta', bubbles: true }));

        // Hold interrupted by native scrollReadingSurface must NOT open Help.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Control', bubbles: true }));
        jest.advanceTimersByTime(1000);
        window.scrollReadingSurface(0, 40);
        jest.advanceTimersByTime(1500);
        expect(document.querySelector('#help-overlay.help-overlay-visible')).toBeNull();
        document.dispatchEvent(new KeyboardEvent('keyup', { key: 'Control', bubbles: true }));

        // Pure 2s hold DOES open Help.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Meta', bubbles: true }));
        jest.advanceTimersByTime(2100);
        expect(document.querySelector('#help-overlay.help-overlay-visible')).not.toBeNull();
    });

    test('W22-36: native history availability received before toolbar mount or remount is preserved', async () => {
        resetReadingHistory();
        window.updateReadingNavigation(false, false);

        await window.renderMarkdown('# Nav test', { context: 'app', documentId: 'doc-w22-36' });
        let btns = document.querySelectorAll<HTMLButtonElement>('#reading-navigation button');
        expect(btns).toHaveLength(2);
        expect(btns[0].disabled).toBe(true);
        expect(btns[1].disabled).toBe(true);

        // Update to (true, false), tear down toolbar, remount on next render.
        window.updateReadingNavigation(true, false);
        document.getElementById('reading-navigation')?.remove();
        await window.renderMarkdown('# Nav test 2', { context: 'app', documentId: 'doc-w22-36' });
        btns = document.querySelectorAll<HTMLButtonElement>('#reading-navigation button');
        expect(btns[0].disabled).toBe(false);
        expect(btns[1].disabled).toBe(true);
    });

    test('W22-38: visibility:hidden blockquote does not receive Expand quote button or aggregate toggle', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<blockquote style="visibility:hidden">Draft quote</blockquote>\n\nمرحبا', {
            context: 'app',
            collapseBlockquotes: true,
        });
        expect(preview.querySelector('.blockquote-placeholder')).toBeNull();
        expect(document.getElementById('collapse-btn-container')?.hidden).toBe(true);
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W22-39: descendant animationend events do not end parent diff animation early and clear unregisters listeners', () => {
        const container = document.createElement('div');
        document.body.appendChild(container);
        const animator = new DiffAnimator();
        const diffs = [{ type: 'modified' as const, oldLineNumber: 1, newLineNumber: 1, content: 'new text', oldContent: 'old text', newContent: 'new text' }];
        container.innerHTML = animator.buildSourceHTML(diffs, 'default', false);
        animator.attachSourceMarkListeners(container);

        const row = container.querySelector<HTMLElement>('.source-diff-line.diff-entering')!;
        const childAdded = row.querySelector<HTMLElement>('.diff-char-added')!;
        const childRemoved = row.querySelector<HTMLElement>('.diff-char-removed')!;

        // Bubbled child events must NOT freeze the parent row animation.
        const ev1 = new Event('animationend', { bubbles: true });
        Object.defineProperty(ev1, 'animationName', { value: 'diff-char-enter' });
        childAdded.dispatchEvent(ev1);
        childRemoved.dispatchEvent(ev1);
        expect(row.style.animation).not.toBe('none');

        // Own matching animations complete the parent row.
        const evEnter = new Event('animationend', { bubbles: true });
        Object.defineProperty(evEnter, 'animationName', { value: 'diff-line-enter' });
        row.dispatchEvent(evEnter);
        expect(row.style.animation).not.toBe('none');

        const evPulse = new Event('animationend', { bubbles: true });
        Object.defineProperty(evPulse, 'animationName', { value: 'diff-mod-pulse' });
        row.dispatchEvent(evPulse);
        expect(row.style.animation).toBe('none');
        container.remove();
    });

    test('W22-40: closing Find returns keyboard focus to invoking link and ignores detached links after rerender', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('[Target Link](https://example.com)', { context: 'app' });
        const link = preview.querySelector<HTMLAnchorElement>('a')!;
        link.focus();
        expect(document.activeElement).toBe(link);

        // Open Find twice (repeated Cmd+F) then Escape: must restore focus to original link.
        window.showSearch();
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        expect(document.activeElement).toBe(input);
        input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
        expect(document.activeElement).toBe(link);

        // Reopen from link, replace document (detaching link), then hide: detached link must not receive focus.
        window.showSearch();
        const detachedSpy = jest.spyOn(link, 'focus');
        await window.renderMarkdown('# New Document', { context: 'app', documentId: 'doc-w22-40-new' });
        window.hideSearch();
        expect(detachedSpy).not.toHaveBeenCalled();
    });
});
