const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
}));

const graphvizDotMock = jest.fn((_src: string) => (
    '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
));

let mathRenderOverride: ((sources: ReadonlyArray<{ id: string; payload: string }>) => Promise<{ items: Array<{ id: string; html: string }>; errors: never[]; css: string }>) | null = null;
let typstRenderOverride: ((src: string) => Promise<string>) | null = null;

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
import { setReadingZoom } from '../src/reading-zoom';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { selectedContent, copySelectionWithFormat } from '../src/selection-content';
import { installSelectionCopy } from '../src/selection-copy';
import { diagramForHost } from '../src/diagram-zoom-controls';
import { findElementByAnchor } from '../src/anchor-navigation';
import { exportDocumentHTML } from '../src/html-export';
import { installMathSyntax } from '../src/math-syntax';
import { feedbackGeneration } from '../src/error-feedback';
import { jumpToReadingTop } from '../src/reading-state';

Object.assign(globalThis, { TextEncoder });

const TINY_PNG_DATA_URI =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==';

describe('Round 21 Codex audit regressions (W21-01..W21-19)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        mathRenderOverride = null;
        typstRenderOverride = null;
        capturedCopyController = null;
        resetReadingGeometryProbeForTesting();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
        }));
        graphvizDotMock.mockReset();
        graphvizDotMock.mockImplementation(() => (
            '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
        ));
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        document.body.innerHTML =
            '<div id="markdown-preview"></div>' +
            '<div id="toc-container"></div>' +
            '<div id="search-container"></div>' +
            '<div id="reading-controls"></div>' +
            '<div id="reading-status"></div>' +
            '<div id="collapse-btn-container"></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        delete (window as { webkit?: unknown }).webkit;
        document.documentElement.dataset.uiLanguage = 'en';
        window.__fluxLang = 'en';
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.hideHelp?.();
        mathRenderOverride = null;
        typstRenderOverride = null;
        resetReadingGeometryProbeForTesting();
    });

    test('W21-01: different-document setFeedbackGeneration clears Follow baseline so late append returns needsFullRender without committing old text', async () => {
        const domCommittedPosts: unknown[] = [];
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                domCommitted: { postMessage: (msg: unknown) => domCommittedPosts.push(msg) },
            },
        };
        const opts = { context: 'quicklook' as const, followFile: true };
        window.setFeedbackGeneration('gen-A');
        await window.renderMarkdown('AAA', opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown('AAA', opts);
        domCommittedPosts.length = 0;

        window.setFeedbackGeneration('gen-B', { sameDocument: false });
        const result = await window.renderMarkdown('Z', { ...opts, followAppendBase: 3 });

        expect(result).toEqual({ needsFullRender: true });
        expect(domCommittedPosts).toEqual([]);
        expect(document.getElementById('markdown-preview')?.textContent).not.toContain('AAAZ');
    });

    test('W21-02: committing render B does not consume a newer staged same-document feedback generation C', async () => {
        const domCommittedPosts: Array<{ generation?: string }> = [];
        const blockCopyPosts: Array<{ id: string; generation: string; text: string }> = [];
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                domCommitted: { postMessage: (msg: { generation?: string }) => domCommittedPosts.push(msg) },
                blockCopy: {
                    postMessage: (req: { id: string; generation: string; text: string }) => {
                        blockCopyPosts.push(req);
                        window.blockCopyResult(req.id, req.generation, true);
                    },
                },
            },
        };

        const baseOpts = { context: 'app' as const, documentId: 'doc-w21-02', showCopyButtons: true };
        await window.renderMarkdown('# A\n\n```txt\nalpha\n```', { ...baseOpts, documentGeneration: 'gen-A' });
        expect(feedbackGeneration()).toBe('gen-A');

        let releaseMathB!: () => void;
        mathRenderOverride = async (sources) => {
            await new Promise<void>(resolve => { releaseMathB = resolve; });
            return { items: sources.map(s => ({ id: s.id, html: `<span>${s.payload}</span>` })), errors: [], css: '' };
        };

        window.setFeedbackGeneration('gen-B', { sameDocument: true });
        const renderB = window.renderMarkdown('# B $x$\n\n```txt\nbeta\n```', baseOpts);
        await new Promise(r => setTimeout(r, 15));

        // Stage C before B commits.
        window.setFeedbackGeneration('gen-C', { sameDocument: true });
        releaseMathB();
        await renderB;
        expect(feedbackGeneration()).toBe('gen-B');

        // Now render C without explicit documentGeneration: C's staged announcement must survive!
        mathRenderOverride = null;
        domCommittedPosts.length = 0;
        await window.renderMarkdown('# C\n\n```txt\ngamma\n```', baseOpts);

        expect(feedbackGeneration()).toBe('gen-C');
        expect(domCommittedPosts).toEqual([{ generation: 'gen-C' }]);

        const pre = document.querySelector<HTMLElement>('#markdown-preview pre')!;
        expect(capturedCopyController).toBeTruthy();
        await capturedCopyController!.copy(pre);
        expect(blockCopyPosts).toHaveLength(1);
        expect(blockCopyPosts[0].generation).toBe('gen-C');
    });

    test('W21-03: reading history navigation and jumps do not pair new documentId B with old DOM A during delayed file switch', async () => {
        const journeyPosts: Array<Record<string, unknown>> = [];
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                readingJourney: { postMessage: (msg: Record<string, unknown>) => journeyPosts.push(msg) },
            },
        };

        await window.renderMarkdown('# Alpha\n\nBody A', {
            context: 'app',
            documentId: 'doc-A',
            documentGeneration: 'gen-A',
        });
        journeyPosts.length = 0;

        let releaseMathB!: () => void;
        mathRenderOverride = async (sources) => {
            await new Promise<void>(resolve => { releaseMathB = resolve; });
            return { items: sources.map(s => ({ id: s.id, html: `<span>${s.payload}</span>` })), errors: [], css: '' };
        };

        const renderB = window.renderMarkdown('# Beta $y$\n\nBody B', {
            context: 'app',
            documentId: 'doc-B',
            documentGeneration: 'gen-B',
        });
        await new Promise(r => setTimeout(r, 15));

        // Alpha is still mounted while B is pending: neither navigate nor jump may post doc-B with Alpha's DOM.
        window.navigateReadingHistory(-1);
        expect(jumpToReadingTop()).toBe(false);
        expect(journeyPosts).toEqual([]);

        releaseMathB();
        await renderB;
        const saves = journeyPosts.filter(m => m.action === 'save');
        expect(saves.length).toBeGreaterThan(0);
        for (const msg of saves) {
            expect(msg.documentId).toBe('doc-B');
            expect(msg.generation).toBe('gen-B');
        }
    });

    test('W21-04: completing a render while sole Mermaid chart is in Diagram Focus retains imageData for theme refresh and export readiness', async () => {
        const originalImage = globalThis.Image;
        class ImmediateImage {
            complete = true;
            naturalWidth = 40;
            naturalHeight = 20;
            onload: (() => void) | null = null;
            onerror: (() => void) | null = null;
            private _src = '';
            get src() { return this._src; }
            set src(v: string) {
                this._src = v;
                queueMicrotask(() => this.onload?.());
            }
        }
        (globalThis as unknown as { Image: unknown }).Image = ImmediateImage;
        try {
            mermaidRenderMock.mockImplementation(async (id: string) => ({
                svg: `<svg id="${id}" viewBox="0 0 40 20" width="40" height="20"><image href="tile.png" width="40" height="20"/></svg>`,
            }));

            let releaseTypst!: (svg: string) => void;
            typstRenderOverride = () => new Promise<string>(resolve => { releaseTypst = resolve; });

            const renderPromise = window.renderMarkdown(
                '```mermaid\ngraph LR\nA-->B\n```\n\n```typst\n= Hello\n```\n',
                {
                    context: 'app',
                    documentId: 'doc-w21-04',
                    documentGeneration: 'gen-w21-04',
                    enableTypst: true,
                    imageData: { 'tile.png': TINY_PNG_DATA_URI },
                }
            );

            // Wait until Mermaid mounts and Typst is pending.
            await new Promise(r => setTimeout(r, 25));
            const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
            expect(host).toBeTruthy();
            expect(host.querySelector('image')?.getAttribute('href')).toBe(TINY_PNG_DATA_URI);

            expect(openDiagramFocus(host)).toBe(true);
            releaseTypst('<div class="typst-math-block typst-native"><svg viewBox="0 0 40 20"><text>done</text></svg></div>');
            await renderPromise;

            // Theme refresh while focused must still inline tile.png from retained imageData cache!
            window.updateTheme('dark');
            await new Promise(r => setTimeout(r, 30));

            const focusedImg = document.querySelector('#diagram-focus .mermaid svg image');
            expect(focusedImg?.getAttribute('href')).toBe(TINY_PNG_DATA_URI);

            const readiness = await window.prepareExport();
            expect(readiness.status).toBe('ready');
        } finally {
            (globalThis as unknown as { Image: unknown }).Image = originalImage;
        }
    });

    test('W21-05: appending prose after an unchanged final Mermaid fence preserves host identity, zoom, scroll, and controls', async () => {
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'doc-w21-05' };
        const initial = '```mermaid\ngraph LR\nA-->B\n```\n\n';
        await window.renderMarkdown(initial, opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, opts);

        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.mermaid')!;
        const viewport = host.querySelector<HTMLElement>('.mermaid-viewport')!;
        const entry = diagramForHost(host)!;
        expect(entry).toBeTruthy();
        entry.controls.setFactor(1.25);
        viewport.scrollLeft = 42;
        const callsBeforeAppend = mermaidRenderMock.mock.calls.length;

        const appendResult = await window.renderMarkdown('Appended paragraph.\n', {
            ...opts,
            followAppendBase: initial.length,
        });
        expect(appendResult).toBeUndefined();
        expect(root.querySelector<HTMLElement>('.mermaid')).toBe(host);
        expect(mermaidRenderMock.mock.calls.length).toBe(callsBeforeAppend);
        expect(diagramForHost(host)?.controls.factor).toBeCloseTo(1.25, 4);
        expect(viewport.scrollLeft).toBe(42);
        expect(host.querySelectorAll('.mermaid-tools')).toHaveLength(1);

        // Negative control: editing an open Mermaid fence must re-render it.
        const openFence = '```mermaid\ngraph LR\nA-->B\n';
        await window.renderMarkdown(openFence, opts);
        const callsBeforeEdit = mermaidRenderMock.mock.calls.length;
        await window.renderMarkdown('B-->C\n```\n', { ...opts, followAppendBase: openFence.length });
        expect(mermaidRenderMock.mock.calls.length).toBe(callsBeforeEdit + 1);
    });

    test('W21-06: Graphviz and Mermaid theme-refresh SVG IDs never collide with matching Markdown heading fragments', async () => {
        // Pre-probe: create headings matching exact prefixed IDs for both Graphviz and Mermaid theme refresh.
        const md = [
            '```dot',
            'digraph G { a -> b }',
            '```',
            '',
            '```mermaid',
            'graph LR',
            'A-->B',
            '```',
            '',
            '# Flux GV 1 node1',
            '',
            '# Mermaid theme 1',
            '',
            '[Jump GV](#flux-gv-1-node1) [Jump Mermaid](#mermaid-theme-1)',
        ].join('\n');

        // Also seed headings matching the next few counter values to be independent of prior test counter increments.
        const extraHeadings: string[] = [];
        for (let i = 1; i <= 40; i++) {
            extraHeadings.push(`# Flux GV ${i} node1`);
            extraHeadings.push(`# Mermaid theme ${i}`);
        }
        await window.renderMarkdown(`${md}\n\n${extraHeadings.join('\n\n')}`, {
            context: 'app',
            documentId: 'doc-w21-06',
        });

        // Switch theme to trigger Mermaid theme-refresh ID allocation.
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 30));

        const root = document.getElementById('markdown-preview')!;
        const gvGroup = root.querySelector('.graphviz-diagram svg g[id]')!;
        const mermaidSvg = root.querySelector('.mermaid svg[id]')!;
        expect(gvGroup).toBeTruthy();
        expect(mermaidSvg).toBeTruthy();

        const headingIds = new Set(Array.from(root.querySelectorAll('h1[id]')).map(h => h.id));
        const headingSlugs = new Set(Array.from(root.querySelectorAll('h1[data-heading-slug]')).map(h => h.getAttribute('data-heading-slug')!));

        expect(headingIds.has(gvGroup.id)).toBe(false);
        expect(headingSlugs.has(gvGroup.id)).toBe(false);
        expect(headingIds.has(mermaidSvg.id)).toBe(false);
        expect(headingSlugs.has(mermaidSvg.id)).toBe(false);

        // Anchor navigation to `#flux-gv-1-node1` and `#mermaid-theme-1` resolves to headings, not diagrams!
        expect(findElementByAnchor('flux-gv-1-node1')?.tagName).toBe('H1');
        expect(findElementByAnchor('mermaid-theme-1')?.tagName).toBe('H1');

        // HTML export has zero duplicate IDs.
        const exported = exportDocumentHTML();
        const doc = new DOMParser().parseFromString(exported, 'text/html');
        const seen = new Set<string>();
        for (const el of Array.from(doc.querySelectorAll('[id]'))) {
            expect(seen.has(el.id)).toBe(false);
            seen.add(el.id);
        }
    });

    test('W21-07: closing Diagram Focus during a delayed dark-theme refresh preserves active Find match 3/3', async () => {
        await window.renderMarkdown('hit hit hit', { context: 'app', documentId: 'doc-w21-07' });
        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = 'hit';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container button[aria-label="Next match"]')!;
        nextBtn.click();
        nextBtn.click();
        expect(document.getElementById('search-match-counter')?.textContent).toBe('3/3');

        // Reload same document with a Mermaid diagram + delayed Typst block, open Focus before Typst finishes.
        let releaseTypst!: (svg: string) => void;
        typstRenderOverride = () => new Promise<string>(resolve => { releaseTypst = resolve; });
        const reload = window.renderMarkdown('hit hit hit\n\n```mermaid\ngraph LR\nA-->B\n```\n\n```typst\n= T\n```\n', {
            context: 'app',
            documentId: 'doc-w21-07',
            enableTypst: true,
        });
        await new Promise(r => setTimeout(r, 25));
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        releaseTypst('<div class="typst-math-block typst-native"><svg viewBox="0 0 20 10"><text>ok</text></svg></div>');
        await reload;

        // Start a delayed dark-theme refresh while Focus is still open.
        let releaseDarkMermaid!: (res: { svg: string }) => void;
        mermaidRenderMock.mockImplementationOnce((id: string) => new Promise(resolve => {
            releaseDarkMermaid = () => resolve({
                svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
            });
        }));
        window.updateTheme('dark');
        await new Promise(r => setTimeout(r, 10));

        // Close Focus BEFORE the dark SVG resolves, then resolve it.
        expect(closeDiagramFocus()).toBe(true);
        releaseDarkMermaid({ svg: '' });
        await new Promise(r => setTimeout(r, 25));

        expect(document.getElementById('search-match-counter')?.textContent).toBe('3/3');
    });

    test('W21-08: Copy as Markdown does not widen a text-only selection to include an unselected textless inline SVG', async () => {
        await window.renderMarkdown('Hello <svg width="20" height="20"><rect width="20" height="20"/></svg>', {
            context: 'app',
            documentId: 'doc-w21-08',
        });
        const root = document.getElementById('markdown-preview')!;
        const p = root.querySelector('p')!;
        const textNode = p.firstChild as Text;
        const partialRange = document.createRange();
        partialRange.setStart(textNode, 0);
        partialRange.setEnd(textNode, 5);

        expect(selectedContent(root, partialRange, 'markdown')).toBe('Hello');

        // Clipboard event path also returns only "Hello".
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(partialRange);
        let copiedPlain = '';
        const copyEvent = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
        Object.defineProperty(copyEvent, 'clipboardData', {
            value: { setData: (_type: string, data: string) => { copiedPlain = data; } },
        });
        copySelectionWithFormat(copyEvent, root, 'markdown');
        expect(copiedPlain).toBe('Hello');

        // Positive control: selecting the entire paragraph still preserves the SVG markup.
        const wholeRange = document.createRange();
        wholeRange.selectNodeContents(p);
        expect(selectedContent(root, wholeRange, 'markdown')).toContain('<svg');
    });

    test('W21-09: print round-trip preserves forward and backward selections ending after a textless SVG', async () => {
        await window.renderMarkdown('A<svg width="10" height="10"><rect width="10" height="10"/></svg>', {
            context: 'app',
            documentId: 'doc-w21-09',
        });
        const root = document.getElementById('markdown-preview')!;
        const p = root.querySelector('p')!;
        const svg = p.querySelector('svg')!;
        const textNode = p.firstChild as Text;
        const sel = window.getSelection()!;

        // 1) Forward whole selection including textless SVG (with Find open so unit-indexed restoration is exercised too!)
        expect(window.showSearch()).toBe(true);
        const searchInput = document.querySelector<HTMLInputElement>('.search-input')!;
        searchInput.value = 'A';
        searchInput.dispatchEvent(new Event('input', { bubbles: true }));

        const whole = document.createRange();
        whole.selectNodeContents(p);
        sel.removeAllRanges();
        sel.addRange(whole);
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(sel.rangeCount).toBe(1);
        expect(sel.getRangeAt(0).intersectsNode(svg)).toBe(true);

        // 2) Text-only selection ending before SVG must NOT include SVG after print round-trip.
        const liveTextNode = document.createTreeWalker(p, NodeFilter.SHOW_TEXT).nextNode() as Text;
        const beforeSvg = document.createRange();
        beforeSvg.setStart(liveTextNode, 0);
        beforeSvg.setEnd(liveTextNode, 1);
        sel.removeAllRanges();
        sel.addRange(beforeSvg);
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(sel.rangeCount).toBe(1);
        expect(sel.getRangeAt(0).intersectsNode(svg)).toBe(false);

        // 3) Backward selection from after SVG back to start of paragraph (without Find).
        window.hideSearch();
        sel.setBaseAndExtent(p, p.childNodes.length, p, 0);
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(sel.rangeCount).toBe(1);
        expect(sel.getRangeAt(0).intersectsNode(svg)).toBe(true);
    });

    test('W21-10: deletion before a collapsed Markdown quote (single and nested) places visible marker before outermost placeholder', async () => {
        await window.renderMarkdown('> Kept', {
            context: 'app',
            prevContent: 'Gone\n\n> Kept',
            collapseBlockquotes: true,
        });
        const root = document.getElementById('markdown-preview')!;
        const placeholder = root.querySelector<HTMLButtonElement>('.blockquote-placeholder')!;
        const marker = root.querySelector<HTMLElement>('.render-diff-deleted-marker')!;
        expect(placeholder).toBeTruthy();
        expect(marker).toBeTruthy();
        expect(marker.closest('blockquote')).toBeNull();
        expect(marker.nextElementSibling).toBe(placeholder);

        // Nested Markdown quote also places deletion marker outside the outermost collapsed quote.
        await window.renderMarkdown('> > Nested', {
            context: 'app',
            prevContent: 'Gone\n\n> > Nested',
            collapseBlockquotes: true,
        });
        const nestedPlaceholder = root.querySelector<HTMLButtonElement>(':scope > .blockquote-placeholder')!;
        const nestedMarker = root.querySelector<HTMLElement>(':scope > .render-diff-deleted-marker')!;
        expect(nestedPlaceholder).toBeTruthy();
        expect(nestedMarker).toBeTruthy();
        expect(nestedMarker.nextElementSibling).toBe(nestedPlaceholder);
    });

    test('W21-11: currency price does not steal opener of inline math wrapped in <em> or <strong>', () => {
        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md, 'w21-11');

        const emHtml = md.render('Only $5 for <em>$x$</em>.');
        expect(emHtml).toContain('Only $5 for <em>');
        expect(emHtml).toContain('</em>.');
        expect(sources.map(s => s.payload)).toEqual(['x']);

        sources.length = 0;
        const strongHtml = md.render('Costs $12 with <strong>$y + 1$</strong>.');
        expect(strongHtml).toContain('Costs $12 with <strong>');
        expect(sources.map(s => s.payload)).toEqual(['y + 1']);

        // Controls: real math with operators and relational `<` remain valid.
        sources.length = 0;
        md.render('Check $5 + x$ and $x < y$.');
        expect(sources.map(s => s.payload)).toEqual(['5 + x', 'x < y']);
    });

    test('W21-12: hidden HTML prose does not flip visible Arabic direction in full render, Follow append, or export', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            uiLanguage: 'ar',
            documentId: 'doc-w21-12',
        };
        const initial = '<div hidden>abcdefghijklmnop</div>\n\nمرحبا\n\n';
        await window.renderMarkdown(initial, opts);
        const root = document.getElementById('markdown-preview')!;
        expect(root.getAttribute('dir')).toBe('rtl');
        expect(exportDocumentHTML()).toContain('dir="rtl"');

        // Incremental Follow numeric append retains RTL.
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, opts);
        await window.renderMarkdown('12345\n', { ...opts, followAppendBase: initial.length });
        expect(root.getAttribute('dir')).toBe('rtl');

        // Inline hidden span is also ignored.
        await window.renderMarkdown('<span hidden>abcdefghijklmnop</span> مرحبا', { context: 'app', uiLanguage: 'ar' });
        expect(root.getAttribute('dir')).toBe('rtl');
    });

    test('W21-13: link open failure notice stays inside active Help and Diagram Focus keyboard Tab loops and restores focus on dismiss', async () => {
        await window.renderMarkdown('[Doc](https://example.com)', {
            context: 'app',
            documentGeneration: 'gen-w21-13',
        });
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                // linkClicked intentionally omitted to trigger link failure notice
            },
        };

        expect(window.showHelp()).toBe(true);
        const helpOverlayEl = document.getElementById('help-overlay')!;
        const starLink = helpOverlayEl.querySelector<HTMLAnchorElement>('.help-github-star')!;
        starLink.focus();
        starLink.click();

        const notice = document.getElementById('flux-link-open-failure-notice')!;
        expect(notice).toBeTruthy();
        expect(helpOverlayEl.contains(notice)).toBe(true);

        const copyBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-copy')!;
        const dismissBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-dismiss')!;
        expect(document.activeElement).toBe(copyBtn);

        // Shift+Tab from Close wraps back to Dismiss inside the notice, and Tab from Dismiss wraps to Close.
        const closeBtn = document.getElementById('help-overlay-close')!;
        closeBtn.focus();
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true }));
        expect(document.activeElement).toBe(dismissBtn);

        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true }));
        expect(document.activeElement).toBe(closeBtn);

        // Dismiss returns focus to the Star link in Help.
        dismissBtn.click();
        expect(document.getElementById('flux-link-open-failure-notice')).toBeNull();
        expect(document.activeElement).toBe(starLink);
    });

    test('W21-14: code-block copy failures carry their own source line ranges and distinct incident IDs', async () => {
        const feedbackPosts: Array<Record<string, unknown>> = [];
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: (msg: Record<string, unknown>) => feedbackPosts.push(msg) },
                blockCopy: {
                    postMessage: (req: { id: string; generation: string }) => {
                        window.blockCopyResult(req.id, req.generation, false);
                    },
                },
            },
        };

        await window.renderMarkdown('```js\nconst a = 1;\n```\n\n```js\nconst b = 2;\n```\n', {
            context: 'app',
            documentGeneration: 'gen-w21-14',
            showCopyButtons: true,
        });
        const pres = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview pre'));
        expect(pres).toHaveLength(2);
        expect(capturedCopyController).toBeTruthy();
        for (const pre of pres) {
            await capturedCopyController!.copy(pre);
        }
        await new Promise(r => setTimeout(r, 30));

        const copyRecords = feedbackPosts.filter(m => m.action === 'record' && m.kind === 'copy');
        expect(copyRecords).toHaveLength(2);
        expect(copyRecords[0].id).not.toBe(copyRecords[1].id);
        expect(copyRecords[0]).toMatchObject({ lineStart: 1, lineEnd: 3 });
        expect(copyRecords[1]).toMatchObject({ lineStart: 5, lineEnd: 7 });
        // Must not add duplicate [data-source-line] elements.
        expect(document.querySelectorAll('.block-copy-error[data-source-line]')).toHaveLength(0);
    });

    test('W21-15: clearDiffMarks clears diff styling on a Mermaid diagram currently open in Diagram Focus', async () => {
        await window.renderMarkdown('Intro\n\n```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'app',
            prevContent: 'Intro\n',
        });
        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.mermaid')!;
        expect(host.classList.contains('render-diff-block-enter')).toBe(true);

        expect(openDiagramFocus(host)).toBe(true);
        window.clearDiffMarks();
        expect(closeDiagramFocus()).toBe(true);

        expect(host.classList.contains('render-diff-block-enter')).toBe(false);
        expect(host.style.backgroundColor).toBe('');
    });

    test('W21-16: queued pinch frame is cancelled by Focus 100% toolbar button and Command-0 keyboard reset', async () => {
        await window.renderMarkdown('```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'app',
            documentId: 'doc-w21-16',
        });
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        const entry = diagramForHost(host)!;
        entry.controls.setFactor(1);

        const drawing = entry.drawing;
        jest.spyOn(drawing, 'getBoundingClientRect').mockReturnValue({
            left: 0, top: 0, right: 200, bottom: 100, width: 200, height: 100, x: 0, y: 0, toJSON: () => ({}),
        } as DOMRect);

        const origElementFromPoint = Object.getOwnPropertyDescriptor(document, 'elementFromPoint');
        Object.defineProperty(document, 'elementFromPoint', {
            configurable: true,
            value: () => drawing,
        });
        const queued: FrameRequestCallback[] = [];
        const rafSpy = jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            queued.push(cb);
            return queued.length;
        });

        try {
            // 1) Queue a pinch to 150%, then click the Focus 100% toolbar button before RAF runs.
            window.requestPinchZoom(1, 0.5, { x: 50, y: 50, gesture: 1 });
            const actualBtn = Array.from(document.querySelectorAll<HTMLButtonElement>('#diagram-focus .focus-toolbar button'))
                .find(b => b.textContent?.includes('100%'))!;
            expect(actualBtn).toBeTruthy();
            actualBtn.click();
            queued.splice(0).forEach(cb => cb(performance.now()));
            expect(entry.controls.factor).toBeCloseTo(1, 4);

            // 2) Queue another pinch to 150%, then trigger Command-0 keyboard reset.
            window.requestPinchZoom(1, 0.5, { x: 50, y: 50, gesture: 2 });
            document.dispatchEvent(new KeyboardEvent('keydown', { key: '0', metaKey: true, bubbles: true, cancelable: true }));
            queued.splice(0).forEach(cb => cb(performance.now()));
            expect(entry.controls.factor).toBeCloseTo(1, 4);
        } finally {
            rafSpy.mockRestore();
            if (origElementFromPoint) Object.defineProperty(document, 'elementFromPoint', origElementFromPoint);
            else Reflect.deleteProperty(document, 'elementFromPoint');
        }
    });

    test('W21-17: secondary-button pointerup does not relocate the selection copy toolbar', async () => {
        document.body.innerHTML = '<main><p>a very long selected line of text</p></main>';
        const root = document.querySelector('main')!;
        const p = root.querySelector('p')!;
        const origRects = Object.getOwnPropertyDescriptor(Range.prototype, 'getClientRects');
        Object.defineProperty(Range.prototype, 'getClientRects', {
            configurable: true,
            value: () => [{ left: 20, right: 300, top: 40, bottom: 60 }],
        });
        const dispose = installSelectionCopy(root, 'w21-17', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
        });
        try {
            const range = document.createRange();
            range.selectNodeContents(p);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(range);
            document.dispatchEvent(new Event('selectionchange'));
            await new Promise(resolve => requestAnimationFrame(resolve));

            const tools = root.querySelector<HTMLElement>('.selection-copy-tools')!;
            expect(tools.hidden).toBe(false);
            const initialLeft = tools.style.left;
            const initialTop = tools.style.top;

            p.dispatchEvent(new MouseEvent('pointerdown', { bubbles: true, button: 2, clientX: 280, clientY: 50 }));
            window.dispatchEvent(new MouseEvent('pointerup', { bubbles: true, button: 2, clientX: 280, clientY: 50 }));
            await new Promise(resolve => requestAnimationFrame(resolve));

            expect(tools.hidden).toBe(false);
            expect(tools.style.left).toBe(initialLeft);
            expect(tools.style.top).toBe(initialTop);
        } finally {
            dispose();
            if (origRects) Object.defineProperty(Range.prototype, 'getClientRects', origRects);
            else Reflect.deleteProperty(Range.prototype, 'getClientRects');
        }
    });

    test('W21-18: Finder context rejects showSearch and clears prior open Find state on transition', async () => {
        // Verify production CSS really hides #search-container in Finder.
        const finderCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/finder-pane.css'), 'utf8');
        expect(finderCss).toMatch(/html\[data-context="finder"\]\s*>\s*body\s*>\s*#search-container[\s\S]*display:\s*none\s*!important/);

        await window.renderMarkdown('# One', { context: 'finder' });
        expect(window.showSearch()).toBe(false);
        expect(document.getElementById('search-container')?.style.display).not.toBe('flex');

        // Promote to Quick Look -> Find works.
        await window.renderMarkdown('# One', { context: 'quicklook' });
        expect(window.showSearch()).toBe(true);
        expect(document.getElementById('search-container')?.style.display).toBe('flex');

        // Return to Finder -> clears open Find state and rejects showSearch.
        await window.renderMarkdown('# One', { context: 'finder' });
        expect(document.getElementById('search-container')?.style.display).toBe('none');
        expect(window.showSearch()).toBe(false);
    });

    test('W21-19: Help TOC guidance does not claim top-right when Contents is placed on the left across all 6 locales', async () => {
        const locales = ['en', 'zh', 'de', 'fr', 'es', 'ar'] as const;
        for (const lang of locales) {
            for (const side of ['left', 'right'] as const) {
                window.hideHelp();
                await window.renderMarkdown('# One', {
                    context: 'app',
                    contentsSide: side,
                    uiLanguage: lang,
                });
                expect(window.showHelp()).toBe(true);
                const firstGroup = document.querySelector('#help-overlay .help-group');
                const labels = Array.from(firstGroup?.querySelectorAll('.help-label') ?? []);
                const tocItem = labels[labels.length - 1]?.textContent ?? '';
                expect(tocItem.trim().length).toBeGreaterThan(0);
                expect(tocItem).not.toMatch(/top-right|右上角|oben rechts|en haut à droite|أعلى اليمين/i);
            }
        }
    });
});
