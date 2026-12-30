const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
}));

const graphvizDotMock = jest.fn((_src: string) => (
    '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
));

let mathRenderOverride: ((sources: ReadonlyArray<{ id: string; payload: string }>) => Promise<{ items: Array<{ id: string; html: string }>; errors: never[]; css: string }>) | null = null;
let vegaToSVGOverride: (() => Promise<string>) | null = null;
let typstBlockOverride: ((source: string) => Promise<string>) | null = null;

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

jest.mock('../src/typst-renderer', () => {
    const actual = jest.requireActual('../src/typst-renderer');
    return {
        ...actual,
        renderTypstBlock: jest.fn((...args: Parameters<typeof actual.renderTypstBlock>) => {
            if (typstBlockOverride) return typstBlockOverride(String(args[0]));
            return actual.renderTypstBlock(...args);
        }),
    };
});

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
import MarkdownIt from 'markdown-it';
import { TextEncoder } from 'util';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { diagramForHost } from '../src/diagram-zoom-controls';
import {
    diagramSVG,
    requestDiagramAction,
    diagramActionResult,
    setDiagramCopyTimeoutForTesting,
    setDiagramSaveAckTimeoutForTesting,
    disposeAllDiagramActions,
} from '../src/diagram-actions';
import { renderTypstDiagrams } from '../src/diagram-engines';
import {
    exportDocumentHTML,
    exportDocumentHTMLPackage,
    clearBundledWebFontCacheForTesting,
} from '../src/html-export';
import { installMathSyntax } from '../src/math-syntax';
import { separateMathLinks } from '../src/math-reference-links';
import { prepareMathPrint } from '../src/math-print';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { getCurrentReadingZoom } from '../src/reading-zoom';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { jumpToReadingTarget, navigateReadingHistory } from '../src/reading-state';
import { SearchEngine } from '../src/search';
import { markRendererOwned } from '../src/renderer-owned';

Object.assign(globalThis, { TextEncoder });

function flushTimersAndMicrotasks(ms = 0): Promise<void> {
    return new Promise(resolve => setTimeout(resolve, ms));
}

function makeClipboardEvent(setData: jest.Mock): ClipboardEvent {
    const ev = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
    Object.defineProperty(ev, 'clipboardData', {
        value: { setData },
        configurable: true,
    });
    return ev;
}

describe('Round 23 Codex audit regressions (W23-01..W23-25)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        mathRenderOverride = null;
        vegaToSVGOverride = null;
        typstBlockOverride = null;
        capturedCopyController = null;
        setDiagramCopyTimeoutForTesting(5000);
        setDiagramSaveAckTimeoutForTesting(5000);
        clearBundledWebFontCacheForTesting();
        resetReadingGeometryProbeForTesting();
        disposeAllDiagramActions();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
        }));
        graphvizDotMock.mockReset();
        graphvizDotMock.mockImplementation(() => (
            '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
        ));
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        document.body.innerHTML =
            '<div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>' +
            '<div id="search-container"></div>' +
            '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        Object.defineProperty(window, 'scrollY', { value: 0, writable: true, configurable: true });
        Object.defineProperty(window, 'scrollX', { value: 0, writable: true, configurable: true });
        Object.defineProperty(window, 'innerWidth', { value: 1200, writable: true, configurable: true });
        Object.defineProperty(window, 'innerHeight', { value: 800, writable: true, configurable: true });
        window.getSelection()?.removeAllRanges();
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
            },
        };
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.hideHelp();
        window.getSelection()?.removeAllRanges();
        disposeAllDiagramActions();
        setDiagramCopyTimeoutForTesting(5000);
        setDiagramSaveAckTimeoutForTesting(5000);
    });

    test('W23-01: sync exportHTML rejects pending math, incomplete progressive slices, and invalidated state', async () => {
        await window.renderMarkdown('# Document A\n\nSentinelA', { context: 'app', documentId: 'w23-01-a' });
        expect(window.exportHTML()).toContain('SentinelA');

        // Hold B's math promise while A is still mounted.
        let releaseMath!: () => void;
        const mathGate = new Promise<void>(resolve => { releaseMath = resolve; });
        mathRenderOverride = async (sources) => {
            await mathGate;
            return {
                items: sources.map(s => ({ id: s.id, html: `<mjx-container>${s.payload}</mjx-container>` })),
                errors: [],
                css: '',
            };
        };
        const renderB = window.renderMarkdown('# Document B\n\n$$x+1$$\n\nSentinelB', { context: 'app', documentId: 'w23-01-b' });
        expect(() => window.exportHTML()).toThrow(/not completed/i);
        releaseMath();
        await renderB;
        expect(window.exportHTML()).toContain('SentinelB');

        // Progressive render: reject between first and second slices, then succeed at completion.
        mathRenderOverride = null;
        const bigPara = 'A'.repeat(25_000);
        const progMd = `${bigPara}\n\n${bigPara}\n\n# FinalProgressiveHeading`;
        const progPromise = window.renderMarkdown(progMd, { context: 'app', documentId: 'w23-01-prog', progressive: true });
        // Immediately after first slice is inserted, render is still pending.
        expect(() => window.exportHTML()).toThrow(/not completed/i);
        await progPromise;
        expect(window.exportHTML()).toContain('FinalProgressiveHeading');

        // Invalidation must also reject synchronous exportHTML.
        window.invalidateRender();
        expect(() => window.exportHTML()).toThrow(/not completed/i);
    });

    test('W23-02: exportDocumentHTMLPackage materializes blob URLs inside mixed srcset slots and fails on revoked blobs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md =
            '<img srcset="small.png 1x, large.png 2x" src="large.png" alt="mixed">\n\n' +
            '<picture><source srcset="small.png 1x, large.png 2x"><img src="large.png" alt="pic"></picture>\n';
        await window.renderMarkdown(md, {
            context: 'app',
            baseUrl: 'file:///docs/',
            imageData: { 'small.png': 'blob:https://app.local/small-1' },
            documentId: 'w23-02',
        });

        const imgs = Array.from(preview.querySelectorAll<HTMLImageElement>('img'));
        expect(imgs.length).toBe(2);
        for (const img of imgs) {
            Object.defineProperty(img, 'currentSrc', {
                value: 'blob:https://app.local/small-1',
                configurable: true,
            });
        }

        const origFetch = (globalThis as { fetch?: unknown }).fetch;
        try {
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({
                ok: true,
                headers: { get: () => 'image/png' },
                arrayBuffer: async () => new Uint8Array([0x89, 0x50, 0x4e, 0x47]).buffer,
            }));

            const pkg = await exportDocumentHTMLPackage();
            expect(pkg.status).toBe('ok');
            const srcsetSlots = pkg.slots.filter(s => s.attribute === 'srcset');
            expect(srcsetSlots.length).toBe(2);
            for (const slot of srcsetSlots) {
                const first = slot.candidates.find(c => c.descriptor === '1x');
                const second = slot.candidates.find(c => c.descriptor === '2x');
                expect(first?.url).toMatch(/^data:image\/png;base64,/);
                expect(first?.selected).toBe(true);
                expect(first?.isLocal).toBe(false);
                expect(second?.isLocal).toBe(true);
                expect(slot.candidates.some(c => /^blob:/i.test(c.url))).toBe(false);
            }
            expect(pkg.html).not.toContain('blob:');

            // Revoked / unreadable blob must fail packaging explicitly.
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({ ok: false }));
            const failedPkg = await exportDocumentHTMLPackage();
            expect(failedPkg.status).toBe('failed');
            expect(failedPkg.error).toBe('blob-image-unavailable');
        } finally {
            (globalThis as { fetch?: unknown }).fetch = origFetch;
        }
    });

    test('W23-03: standalone diagram SVG refuses unembedded bundled KaTeX fonts, retries cleanly, and does not block non-math diagrams', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const style = document.createElement('style');
        style.textContent =
            '@font-face { font-family: "KaTeX_Main"; src: url("flux-renderer://bundle/KaTeX_Main.woff2"); }' +
            '.katex .mfrac { position: relative; }';
        document.head.appendChild(style);

        const origFetch = (globalThis as { fetch?: unknown }).fetch;
        const posted: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.diagramAction = { postMessage: (msg) => posted.push(msg) };

        try {
            // Simulate failed KaTeX font preload during render.
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({ ok: false }));
            mermaidRenderMock
                .mockResolvedValueOnce({
                    svg: '<svg viewBox="0 0 200 100" width="200" height="100"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="katex"><span class="mfrac">a/b</span></span></div></foreignObject></svg>',
                })
                .mockResolvedValueOnce({
                    svg: '<svg viewBox="0 0 120 60" width="120" height="60"><foreignObject width="80" height="30"><div xmlns="http://www.w3.org/1999/xhtml"><span>Plain label</span></div></foreignObject></svg>',
                });

            await window.renderMarkdown(
                '```mermaid\ngraph TD\nA["$$\\frac{a}{b}$$"]\n```\n\n```mermaid\ngraph TD\nB["Plain"]\n```\n',
                { context: 'app', documentGeneration: 'w23-03-gen' }
            );
            const hosts = Array.from(preview.querySelectorAll<HTMLElement>('.mermaid'));
            expect(hosts).toHaveLength(2);
            const [mathHost, plainHost] = hosts;

            // Non-math diagram with foreignObject must NOT depend on unrelated KaTeX fonts.
            const plainSvg = diagramSVG(plainHost);
            expect(plainSvg).not.toContain('flux-renderer://');

            // Math diagram refuses to emit external flux-renderer font URL.
            expect(() => diagramSVG(mathHost)).toThrow(/bundled web fonts/i);
            requestDiagramAction(mathHost, 'svg');
            await flushTimersAndMicrotasks(20);
            expect(posted).toHaveLength(0);
            expect(mathHost.querySelector('.diagram-action-error')).not.toBeNull();

            // Once font bytes become available, retry embeds data:font/woff2 URI cleanly.
            (globalThis as { fetch?: unknown }).fetch = jest.fn(async () => ({
                ok: true,
                arrayBuffer: async () => new Uint8Array([0x77, 0x4f, 0x46, 0x32]).buffer,
            }));
            mathHost.querySelector<HTMLButtonElement>('.diagram-action-error-retry')!.click();
            await flushTimersAndMicrotasks(20);
            expect(posted).toHaveLength(1);
            expect(String(posted[0].svg)).toContain('data:font/woff2;base64,');
            expect(String(posted[0].svg)).not.toContain('flux-renderer://');

            // Theme-refreshed output also embeds data URI without external font URLs.
            mermaidRenderMock.mockResolvedValue({
                svg: '<svg viewBox="0 0 200 100" width="200" height="100"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="katex"><span class="mfrac">a/b</span></span></div></foreignObject></svg>',
            });
            window.updateTheme('dark');
            await flushTimersAndMicrotasks(20);
            const refreshedSvg = diagramSVG(mathHost);
            expect(refreshedSvg).toContain('data:font/woff2;base64,');
            expect(refreshedSvg).not.toContain('flux-renderer://');
        } finally {
            style.remove();
            (globalThis as { fetch?: unknown }).fetch = origFetch;
        }
    });

    test('W23-04: wide transpiled Typst formula keeps readable print fallback, heading group, and full undo through renderTypstDiagrams wrapper', async () => {
        const root = document.createElement('div');
        root.innerHTML =
            '<h2>Wide Typst Equation</h2>' +
            '<pre><code class="typst-placeholder" data-typst-id="t1" data-typst-lang="typst"></code></pre>';
        document.body.appendChild(root);

        const typstSource = '$ a_1 + a_2 + dots + a_200 $';
        typstBlockOverride = async () =>
            '<div class="typst-math-block typst-transpiled"><mjx-container><svg width="2000px" height="24px"></svg></mjx-container></div>';

        await renderTypstDiagrams(
            [root],
            root,
            'quicklook',
            false,
            () => true,
            () => {},
            undefined,
            { typstSources: new Map([['t1', typstSource]]) }
        );

        const svg = root.querySelector<SVGSVGElement>('mjx-container > svg')!;
        expect(svg).not.toBeNull();
        svg.getBoundingClientRect = () => new DOMRect(0, 0, 2000, 24);

        const undo = prepareMathPrint(root, 500);
        const typstBlock = root.querySelector<HTMLElement>('.typst-math-block.typst-transpiled')!;
        expect(typstBlock.getAttribute('data-math-print-overflow')).toBe('true');
        expect(typstBlock.getAttribute('data-math-print-scale')).toBe('0.250');
        const fallbacks = typstBlock.querySelectorAll('.math-print-overflow-source');
        expect(fallbacks).toHaveLength(1);
        expect(fallbacks[0].textContent).toBe(typstSource);

        // Preceding heading should be grouped with the outer Typst wrapper.
        const group = root.querySelector('.math-print-group');
        expect(group).not.toBeNull();
        expect(group?.querySelector('h2')?.textContent).toBe('Wide Typst Equation');
        expect(group?.querySelector('.typst-math-block.typst-transpiled')).toBe(typstBlock);

        undo();
        expect(root.querySelector('.math-print-group')).toBeNull();
        expect(root.querySelector('.math-print-overflow-source')).toBeNull();
        expect(typstBlock.getAttribute('data-math-print-overflow')).toBeNull();
        expect(typstBlock.getAttribute('data-math-print-scale')).toBeNull();
        root.remove();
    });

    test('W23-05 & W23-18: unmatched display opener stops before Markdown table, and literal \\$ before $$ is recognized', () => {
        // W23-05: unmatched opener + table + paired equation.
        const md = new MarkdownIt();
        const sources = installMathSyntax(md);
        const tokens = md.parse('$$unclosed\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n$$\nx+1\n$$\n', {});
        expect(tokens.some(t => t.type === 'table_open')).toBe(true);
        expect(sources).toHaveLength(1);
        expect(sources[0].payload.trim()).toBe('x+1');
        expect(sources[0].firstLine).toBe(7);
        expect(sources[0].lastLine).toBe(9);
        expect(sources[0].payload).not.toContain('| A | B |');

        // Control: valid TeX absolute-value display still parses as math.
        const mdAbs = new MarkdownIt();
        const absSources = installMathSyntax(mdAbs);
        mdAbs.parse('$$\n|x| + |y| = |z|\n$$\n', {});
        expect(absSources).toHaveLength(1);
        expect(absSources[0].payload.trim()).toBe('|x| + |y| = |z|');

        // W23-18: literal dollar immediately before closing $$ (single-line and multiline).
        const mdSingle = new MarkdownIt();
        const singleSources = installMathSyntax(mdSingle);
        mdSingle.parse('$$x=\\$$$\n', {});
        expect(singleSources).toHaveLength(1);
        expect(singleSources[0].payload).toBe('x=\\$');

        const mdMulti = new MarkdownIt();
        const multiSources = installMathSyntax(mdMulti);
        mdMulti.parse('$$\nx=\\$$$\n', {});
        expect(multiSources).toHaveLength(1);
        expect(multiSources[0].payload.trim()).toBe('x=\\$');

        // Controls: escaped dollar with no closer, even backslashes, and TeX comment delimiter.
        const mdEscNoClose = new MarkdownIt();
        const escNoCloseSources = installMathSyntax(mdEscNoClose);
        mdEscNoClose.parse('$$x=\\$$\n', {});
        expect(escNoCloseSources).toHaveLength(0);

        const mdEvenSlash = new MarkdownIt();
        const evenSlashSources = installMathSyntax(mdEvenSlash);
        mdEvenSlash.parse('$$x=\\\\$$\n', {});
        expect(evenSlashSources).toHaveLength(1);
        expect(evenSlashSources[0].payload).toBe('x=\\\\');

        const mdComment = new MarkdownIt();
        const commentSources = installMathSyntax(mdComment);
        mdComment.parse('$$x=1 % $$\n', {});
        expect(commentSources).toHaveLength(0);
    });

    test('W23-06: unrelated Quick Look selection does not block Vega/Graphviz mount or export, while intersecting fence selection defers', async () => {
        const preview = document.getElementById('markdown-preview')!;
        let releaseVega!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(resolve => { releaseVega = resolve; });

        const md =
            'Intro paragraph text.\n\n' +
            '```vega-lite\n{"mark":"point"}\n```\n\n' +
            '```dot\ndigraph { a -> b }\n```\n';

        const renderPromise = window.renderMarkdown(md, { context: 'quicklook', documentId: 'w23-06' });
        await flushTimersAndMicrotasks(20);

        // Select text in unrelated intro paragraph while Vega is still resolving.
        const introText = preview.querySelector('p')!.firstChild as Text;
        const range = document.createRange();
        range.setStart(introText, 0);
        range.setEnd(introText, 5);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range);

        releaseVega('<svg viewBox="0 0 80 40"><rect width="80" height="40"/></svg>');
        await renderPromise;

        expect(preview.querySelector('.vega-diagram svg')).not.toBeNull();
        expect(preview.querySelector('.graphviz-diagram svg')).not.toBeNull();
        expect(window.getSelection()!.toString()).toBe('Intro');
        const exportState = await window.prepareExport();
        expect(exportState.status).toBe('ready');

        // Now verify selecting text INSIDE the Vega fence DOES defer replacement until cleared.
        let releaseVega2!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(resolve => { releaseVega2 = resolve; });
        const renderPromise2 = window.renderMarkdown(
            'Intro paragraph text.\n\n```vega-lite\n{"mark":"bar"}\n```\n',
            { context: 'quicklook', documentId: 'w23-06-b' }
        );
        await flushTimersAndMicrotasks(20);
        const fenceCode = preview.querySelector('pre code.language-vega-lite')!;
        const fenceText = fenceCode.firstChild as Text;
        const fenceRange = document.createRange();
        fenceRange.setStart(fenceText, 0);
        fenceRange.setEnd(fenceText, 6);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(fenceRange);

        releaseVega2('<svg viewBox="0 0 80 40"><circle r="10"/></svg>');
        await flushTimersAndMicrotasks(80);
        // Still deferred because selection is inside the replaced fence.
        expect(preview.querySelector('.vega-diagram')).toBeNull();

        window.getSelection()!.removeAllRanges();
        await renderPromise2;
        expect(preview.querySelector('.vega-diagram svg')).not.toBeNull();
    });

    test('W23-07: theme swaps preserve backward diagram text selection in App preview, Diagram Focus, and Vega without delaying on prose', async () => {
        const preview = document.getElementById('markdown-preview')!;
        let themeCount = 0;
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><style>#${id}{fill:${++themeCount === 1 ? 'black' : 'white'};padding:1px}</style><text>Alpha Beta</text></svg>`,
        }));
        vegaToSVGOverride = async () =>
            '<svg viewBox="0 0 120 60"><style>.v{stroke:blue}</style><text>Metric Value</text></svg>';

        await window.renderMarkdown(
            'Prose line.\n\n```mermaid\ngraph TD\nA-->B\n```\n\n```vega-lite\n{"mark":"text"}\n```\n',
            { context: 'app', theme: 'default', documentId: 'w23-07' }
        );

        const selectBackward = (textNode: Text, start: number, end: number) => {
            const sel = window.getSelection()!;
            if (typeof sel.setBaseAndExtent === 'function') {
                sel.setBaseAndExtent(textNode, end, textNode, start);
            } else {
                sel.collapse(textNode, end);
                sel.extend(textNode, start);
            }
        };

        // 1. Normal preview Mermaid backward selection.
        const mermaidHost = preview.querySelector<HTMLElement>('.mermaid')!;
        const mermaidText = mermaidHost.querySelector('svg text')!.firstChild as Text;
        selectBackward(mermaidText, 0, 5); // "Alpha" backward
        window.updateTheme('dark');
        await flushTimersAndMicrotasks(30);
        const sel1 = window.getSelection()!;
        expect(sel1.toString()).toBe('Alpha');
        expect(sel1.anchorNode?.isConnected).toBe(true);
        expect(sel1.anchorOffset).toBeGreaterThan(sel1.focusOffset);

        // 2. Diagram Focus Mermaid backward selection.
        expect(openDiagramFocus(mermaidHost)).toBe(true);
        const focusedText = mermaidHost.querySelector('svg text')!.firstChild as Text;
        selectBackward(focusedText, 6, 10); // "Beta" backward
        window.updateTheme('default');
        await flushTimersAndMicrotasks(30);
        const sel2 = window.getSelection()!;
        expect(sel2.toString()).toBe('Beta');
        expect(sel2.anchorNode?.isConnected).toBe(true);
        expect(sel2.anchorOffset).toBeGreaterThan(sel2.focusOffset);
        closeDiagramFocus({ restoreState: false });

        // 3. Vega chart backward selection.
        const vegaHost = preview.querySelector<HTMLElement>('.vega-diagram')!;
        const vegaText = vegaHost.querySelector('svg text')!.firstChild as Text;
        selectBackward(vegaText, 0, 6); // "Metric" backward
        window.updateTheme('dark');
        await flushTimersAndMicrotasks(30);
        const sel3 = window.getSelection()!;
        expect(sel3.toString()).toBe('Metric');
        expect(sel3.anchorNode?.isConnected).toBe(true);
        expect(sel3.anchorOffset).toBeGreaterThan(sel3.focusOffset);

        // 4. Separate prose selection does NOT delay or get disrupted by theme swap.
        const proseText = preview.querySelector('p')!.firstChild as Text;
        selectBackward(proseText, 0, 5); // "Prose"
        window.updateTheme('default');
        await flushTimersAndMicrotasks(30);
        expect(window.getSelection()!.toString()).toBe('Prose');
        expect(document.documentElement.getAttribute('data-theme')).toBe('default');
    });

    test('W23-08: navigateDocumentPosition rejects old uncommitted DOM and pending progressive tail lines', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Only In A\n\nBody A', { context: 'app', documentId: 'w23-08-a' });
        const headingA = preview.querySelector<HTMLElement>('#only-in-a')!;
        const scrollA = jest.fn();
        headingA.scrollIntoView = scrollA;

        // Start file B with deferred math and a saved reading state.
        let releaseMath!: () => void;
        const mathGate = new Promise<void>(resolve => { releaseMath = resolve; });
        mathRenderOverride = async (sources) => {
            await mathGate;
            return {
                items: sources.map(s => ({ id: s.id, html: `<mjx-container>${s.payload}</mjx-container>` })),
                errors: [],
                css: '',
            };
        };
        const renderB = window.renderMarkdown('# Heading B\n\n$$x$$\n\nSaved target paragraph', {
            context: 'app',
            documentId: 'w23-08-b',
            readingState: { id: '', hash: '', index: 0, top: 0, scrollY: 320, zoom: 1.0, mode: 'preview' },
        });
        // Calling navigateDocumentPosition for A-only anchor while B is uncommitted must fail.
        expect(window.navigateDocumentPosition({ anchor: 'only-in-a' })).toBe(false);
        expect(scrollA).not.toHaveBeenCalled();

        releaseMath();
        await renderB;
        // Saved reading state of B was NOT suppressed by the rejected stale navigation.
        expect((window.scrollBy as jest.Mock).mock.calls.length + (window.scrollTo as jest.Mock).mock.calls.length).toBeGreaterThan(0);

        // Progressive render: targeting the final line during slice 0 must return false, then succeed after completion.
        mathRenderOverride = null;
        const chunk = 'P'.repeat(25_000);
        const progLines = `${chunk}\n\n${chunk}\n\n# Final Line Sentinel`;
        const progPromise = window.renderMarkdown(progLines, { context: 'app', documentId: 'w23-08-prog', progressive: true });
        expect(window.navigateDocumentPosition({ line: 5 })).toBe(false);
        await progPromise;
        const finalHeading = preview.querySelector<HTMLElement>('#final-line-sentinel')!;
        const scrollFinal = jest.fn();
        finalHeading.scrollIntoView = scrollFinal;
        expect(window.navigateDocumentPosition({ line: 5 })).toBe(true);
        expect(scrollFinal).toHaveBeenCalledTimes(1);
    });

    test('W23-09: late diagram completion preserves post-commit scrollReadingSurface and Find jumps while restoring control runs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const docText = '# Top\n\nFirst block.\n\nDistant target word.\n\n```vega-lite\n{"mark":"point"}\n```\n';

        // Initial render.
        vegaToSVGOverride = async () => '<svg viewBox="0 0 60 30"><rect width="60" height="30"/></svg>';
        await window.renderMarkdown(docText, { context: 'app', documentId: 'w23-09' });

        // 1. Scroll via scrollReadingSurface after DOM commits while chart is held.
        let releaseChart1!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(resolve => { releaseChart1 = resolve; });
        const refresh1 = window.renderMarkdown(docText, { context: 'app', documentId: 'w23-09' });
        await flushTimersAndMicrotasks(20);
        (window.scrollBy as jest.Mock).mockClear();
        (window.scrollTo as jest.Mock).mockClear();

        window.scrollReadingSurface(0, 900);
        expect(window.scrollBy).toHaveBeenCalledWith(0, 900);
        (window.scrollBy as jest.Mock).mockClear();

        releaseChart1('<svg viewBox="0 0 60 30"><rect width="60" height="30"/></svg>');
        await refresh1;
        // Must NOT call restorative scrollBy back to pre-refresh anchor.
        expect(window.scrollBy).not.toHaveBeenCalled();

        // 2. Find Next after DOM commits while chart is held.
        let releaseChart2!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(resolve => { releaseChart2 = resolve; });
        const refresh2 = window.renderMarkdown(docText, { context: 'app', documentId: 'w23-09' });
        await flushTimersAndMicrotasks(20);
        (window.scrollBy as jest.Mock).mockClear();

        const search = new SearchEngine();
        const count = search.search('Distant', { caseSensitive: false, wholeWord: false, useRegex: false });
        expect(count).toBe(1);
        search.clear();

        releaseChart2('<svg viewBox="0 0 60 30"><rect width="60" height="30"/></svg>');
        await refresh2;
        expect(window.scrollBy).not.toHaveBeenCalled();

        // 3. Control run without user navigation DOES restore pre-refresh anchor.
        let releaseChart3!: (svg: string) => void;
        vegaToSVGOverride = () => new Promise<string>(resolve => { releaseChart3 = resolve; });
        const refresh3 = window.renderMarkdown(docText, { context: 'app', documentId: 'w23-09' });
        await flushTimersAndMicrotasks(20);
        (window.scrollBy as jest.Mock).mockClear();

        releaseChart3('<svg viewBox="0 0 60 30"><rect width="60" height="30"/></svg>');
        await refresh3;
        expect(preview.querySelector('.vega-diagram svg')).not.toBeNull();
        expect(window.scrollBy).toHaveBeenCalled();
    });

    test('W23-10: switching Source to pending Preview preserves Source copy rules until Preview commits', async () => {
        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('alpha beta', 'default', 'alpha OLD beta', { context: 'app', documentId: 'w23-10' });
        expect(preview.classList.contains('source-mode')).toBe(true);
        expect(preview.querySelector('.diff-char-removed')).not.toBeNull();

        // Hold preview replacement on math conversion while requesting markdown copy format.
        let releaseMath!: () => void;
        const mathGate = new Promise<void>(resolve => { releaseMath = resolve; });
        mathRenderOverride = async (sources) => {
            await mathGate;
            return {
                items: sources.map(s => ({ id: s.id, html: `<mjx-container>${s.payload}</mjx-container>` })),
                errors: [],
                css: '',
            };
        };
        const previewPromise = window.renderMarkdown('**Bold**\n\n$$x$$', {
            context: 'app',
            documentId: 'w23-10',
            defaultCopyFormat: 'markdown',
        });

        // Source DOM is still visible: copy must STILL strip removed diff chars and write text/plain.
        expect(preview.classList.contains('source-mode')).toBe(true);
        const row = preview.querySelector('.source-diff-line')!;
        const range = document.createRange();
        range.selectNodeContents(row);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range);
        const setData1 = jest.fn();
        document.dispatchEvent(makeClipboardEvent(setData1));
        expect(setData1).toHaveBeenCalledWith('text/plain', 'alpha beta');

        releaseMath();
        await previewPromise;

        // After commit, preview copy format (`markdown`) is now active.
        expect(preview.classList.contains('source-mode')).toBe(false);
        const strong = preview.querySelector('strong')!;
        const range2 = document.createRange();
        range2.selectNodeContents(strong);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range2);
        const setData2 = jest.fn();
        document.dispatchEvent(makeClipboardEvent(setData2));
        expect(setData2).toHaveBeenCalledWith('text/plain', '**Bold**');
    });

    test('W23-11: omitting inherited Quick Look context preserves selection copy in Preview and Source, absent in Finder and TSV', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const posted: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.selectionCopy = { postMessage: msg => posted.push(msg) };

        // Establish Quick Look context.
        await window.renderMarkdown('Initial QL text', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
            documentGeneration: 'ql-gen-1',
        });

        // Reload Preview omitting `context`.
        await window.renderMarkdown('Preview inherited text', {
            selectionCopy: true,
            showCopyButtons: true,
            documentGeneration: 'ql-gen-2',
        });
        expect(typeof window.copyQuickLookSelection).toBe('function');
        const pText = preview.querySelector('p')!.firstChild as Text;
        const r1 = document.createRange();
        r1.setStart(pText, 0);
        r1.setEnd(pText, 7);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r1);
        window.copyQuickLookSelection!('plain');
        expect(posted).toHaveLength(1);
        expect(posted[0].generation).toBe('ql-gen-2');
        expect(posted[0].text).toBe('Preview');

        // Reload Source omitting `context`.
        window.renderSource('Source inherited text', 'default', undefined, {
            selectionCopy: true,
            showCopyButtons: true,
            documentGeneration: 'ql-gen-3',
        });
        expect(typeof window.copyQuickLookSelection).toBe('function');
        const srcRow = preview.querySelector('.source-diff-line')!;
        const r2 = document.createRange();
        r2.selectNodeContents(srcRow);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r2);
        window.copyQuickLookSelection!('plain');
        expect(posted).toHaveLength(2);
        expect(posted[1].generation).toBe('ql-gen-3');

        // Absent in TSV and Finder.
        await window.renderMarkdown('a\tb\n1\t2', { format: 'tsv', selectionCopy: true, showCopyButtons: true });
        expect(window.copyQuickLookSelection).toBeUndefined();
        await window.renderMarkdown('Finder text', { context: 'finder', selectionCopy: true, showCopyButtons: true });
        expect(window.copyQuickLookSelection).toBeUndefined();
    });

    test('W23-12: wheel, Tab, and button clicks inside Help do not pause Quick Look Follow, while document wheel does', async () => {
        await window.renderMarkdown('Line 1\n\nLine 2', {
            context: 'quicklook',
            followFile: true,
            documentId: 'w23-12',
        });
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().paused).toBe(false);

        expect(window.showHelp()).toBe(true);
        const helpOverlay = document.querySelector<HTMLElement>('#help-overlay')!;
        const helpBody = helpOverlay.querySelector<HTMLElement>('.help-body')!;
        const closeBtn = helpOverlay.querySelector<HTMLButtonElement>('#help-overlay-close')!;

        helpBody.dispatchEvent(new Event('wheel', { bubbles: true }));
        window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', bubbles: true, cancelable: true }));
        closeBtn.dispatchEvent(new Event('pointerdown', { bubbles: true }));
        expect(window.quickLookFollowStatus().paused).toBe(false);

        window.hideHelp();
        expect(window.quickLookFollowStatus().paused).toBe(false);

        // Appended content settles when unpaused.
        (window.scrollTo as jest.Mock).mockClear();
        await window.renderMarkdown('Line 1\n\nLine 2\n\nLine 3', {
            context: 'quicklook',
            followFile: true,
            documentId: 'w23-12',
        });
        expect(window.quickLookFollowStatus().paused).toBe(false);
        expect(window.scrollTo).toHaveBeenCalled();

        // Wheel over the document itself still pauses Follow.
        document.getElementById('markdown-preview')!.dispatchEvent(new Event('wheel', { bubbles: true }));
        expect(window.quickLookFollowStatus().paused).toBe(true);
    });

    test('W23-13: Block Copy excludes display:none code children and hidden table rows/row-groups', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const copied: string[] = [];
        window.webkit!.messageHandlers!.blockCopy = {
            postMessage: (req: { id: string; generation: string; text: string }) => {
                copied.push(req.text);
                window.blockCopyResult(req.id, req.generation, true);
            },
        };

        const md =
            '> Visible quote\n>\n> <pre><code style="display:none">draft</code></pre>\n\n' +
            '> <table><thead><tr><th>H1</th></tr></thead><tbody><tr><td>keep1</td></tr><tr hidden><td>draftRow</td></tr></tbody><tbody style="display:none"><tr><td>draftBody</td></tr></tbody><tbody><tr><td><table><tr><td>nested</td></tr></table></td></tr></tbody></table>\n';

        for (const showLineNumbers of [false, true]) {
            copied.length = 0;
            await window.renderMarkdown(md, {
                context: 'app',
                showCopyButtons: true,
                showLineNumbers,
                documentGeneration: `w23-13-${showLineNumbers}`,
            });
            expect(capturedCopyController).not.toBeNull();
            const quotes = Array.from(preview.querySelectorAll<HTMLElement>('blockquote'));
            expect(quotes).toHaveLength(2);

            await capturedCopyController!.copy(quotes[0]);
            expect(copied[0]).toBe('Visible quote');
            expect(copied[0]).not.toContain('draft');

            await capturedCopyController!.copy(quotes[1]);
            expect(copied[1]).toContain('H1');
            expect(copied[1]).toContain('keep1');
            expect(copied[1]).toContain('nested');
            expect(copied[1]).not.toContain('draftRow');
            expect(copied[1]).not.toContain('draftBody');
        }

        // Direct unit check on <pre><code style="visibility:hidden"> with visible child override.
        const pre = document.createElement('pre');
        pre.innerHTML = '<code style="visibility:hidden">draft<span style="visibility:visible">keep</span></code>';
        expect(blockPlainText(pre)).toBe('keep');
    });

    test('W23-14: Copy as Markdown excludes visibility:hidden text while preserving visibility:visible descendants and footnotes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md =
            'A<span style="visibility:hidden">draft</span>B\n\n' +
            'C<span style="visibility:hidden">secret<b style="visibility:visible">keep</b></span>D[^fn]\n\n' +
            '[^fn]: Footnote <span style="visibility:hidden">hiddenNote</span>visibleNote\n';
        await window.renderMarkdown(md, {
            context: 'app',
            defaultCopyFormat: 'markdown',
            documentId: 'w23-14',
        });

        const paragraphs = Array.from(preview.querySelectorAll('p'));
        const r1 = document.createRange();
        r1.selectNodeContents(paragraphs[0]);
        expect(selectedContent(preview, r1, 'markdown')).toBe('AB');

        // Cmd+C with defaultCopyFormat: 'markdown' on paragraph 1.
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r1);
        const setData = jest.fn();
        document.dispatchEvent(makeClipboardEvent(setData));
        expect(setData).toHaveBeenCalledWith('text/plain', 'AB');

        // Paragraph 2 + named footnote section.
        const r2 = document.createRange();
        r2.setStart(paragraphs[1], 0);
        r2.setEndAfter(preview.querySelector('section.footnotes')!);
        const mdCopy = selectedContent(preview, r2, 'markdown')!;
        expect(mdCopy).toContain('C**keep**D[^fn]');
        expect(mdCopy).toContain('visibleNote');
        expect(mdCopy).not.toContain('secret');
        expect(mdCopy).not.toContain('hiddenNote');
    });

    test('W23-15: fragment link activated inside Diagram Focus closes Focus, jumps foreground, and Back returns to chart', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const svgData = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><g id="local-node"><rect width="40" height="20"/></g></svg>');
        await window.renderMarkdown(
            `# Intro\n\nParagraph.\n\n[![chart](${svgData})](#intro)\n`,
            { context: 'app', documentId: 'w23-15' }
        );

        const intro = preview.querySelector<HTMLElement>('#intro')!;
        const introScroll = jest.fn();
        intro.scrollIntoView = introScroll;

        const host = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
        expect(host).not.toBeNull();
        // Give distinct geometry so Back differs from destination.
        intro.getBoundingClientRect = () => new DOMRect(0, -600, 600, 40);
        host.getBoundingClientRect = () => new DOMRect(0, 120, 600, 200);
        Object.defineProperty(window, 'scrollY', { value: 600, writable: true, configurable: true });

        // 1. Activate by click.
        expect(openDiagramFocus(host)).toBe(true);
        expect(isDiagramFocusOpen()).toBe(true);
        const link = document.querySelector<HTMLAnchorElement>('#diagram-focus a[href="#intro"]')!;
        expect(link).not.toBeNull();
        link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
        expect(isDiagramFocusOpen()).toBe(false);
        expect(introScroll).toHaveBeenCalledTimes(1);

        // Navigate Back -> restores original chart position (`scrollBy` / `scrollTo`).
        (window.scrollBy as jest.Mock).mockClear();
        (window.scrollTo as jest.Mock).mockClear();
        navigateReadingHistory(-1);
        expect((window.scrollBy as jest.Mock).mock.calls.length + (window.scrollTo as jest.Mock).mock.calls.length).toBeGreaterThan(0);

        // 2. Activate by keyboard Enter.
        expect(openDiagramFocus(host)).toBe(true);
        const link2 = document.querySelector<HTMLAnchorElement>('#diagram-focus a[href="#intro"]')!;
        link2.focus();
        link2.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
        expect(isDiagramFocusOpen()).toBe(false);
        expect(introScroll).toHaveBeenCalledTimes(2);
    });

    test('W23-16: unacknowledged Save recovers without permanent lock, rejects late receipts, while acknowledged panel stays protected', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            documentGeneration: 'w23-16-gen',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const posted: Array<{ id: string; generation: string; action: string }> = [];
        window.webkit!.messageHandlers!.diagramAction = {
            postMessage: (msg) => posted.push(msg as { id: string; generation: string; action: string }),
        };

        setDiagramSaveAckTimeoutForTesting(40);
        // Save SVG with lost receipt expires and unlocks host.
        requestDiagramAction(host, 'svg');
        expect(posted).toHaveLength(1);
        const lostSave = posted[0];

        await flushTimersAndMicrotasks(70);
        expect(host.querySelector('.diagram-action-error')).not.toBeNull();

        // Copy on same mounted host now succeeds.
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(2);
        const copyReq = posted[1];
        diagramActionResult(copyReq.id, copyReq.generation, 'copied');
        const feedbackEl = document.querySelector<HTMLElement>('body > #zoom-feedback');
        expect(feedbackEl).not.toBeNull();
        expect(feedbackEl!.hidden).toBe(false);
        expect(feedbackEl!.textContent).toContain('Copied');

        // Late old receipt for expired Save must be ignored and must not overwrite Copy result.
        diagramActionResult(lostSave.id, lostSave.generation, 'saved');
        expect(document.querySelector<HTMLElement>('body > #zoom-feedback')).toBe(feedbackEl);
        expect(feedbackEl!.hidden).toBe(false);
        expect(feedbackEl!.textContent).toContain('Copied');

        // Acknowledged open Save panel does NOT expire and blocks duplicate submission until terminal receipt.
        requestDiagramAction(host, 'png');
        expect(posted).toHaveLength(3);
        const ackSave = posted[2];
        diagramActionResult(ackSave.id, ackSave.generation, 'acknowledged');
        await flushTimersAndMicrotasks(70);
        expect(host.querySelector('.diagram-action-error')).toBeNull();
        // Duplicate attempt while panel is open must be blocked.
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(3);
        // Terminal receipt releases host.
        diagramActionResult(ackSave.id, ackSave.generation, 'cancelled');
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(4);
    });

    test('W23-17 & W24-22: RTL detection agrees across initial parse, genuine incremental Follow append, fresh render, and HTML exports for visibility:visible inside visibility:hidden', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseDoc = 'A<span style="visibility:hidden">draft<b style="visibility:visible">مرحبا بالعالم</b></span>\n\nend';
        const suffix = '!';
        const appendedDoc = `${baseDoc}${suffix}`;

        // Mount FollowFile, enable Follow, then prime the baseline snapshot so the subsequent
        // suffix append genuinely reuses the retained DOM prefix via `followAppendBase` (W24-22).
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            uiLanguage: 'en',
            documentId: 'w23-17',
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            uiLanguage: 'en',
            documentId: 'w23-17',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
        const retainedPrefixNode = preview.firstElementChild;
        expect(retainedPrefixNode).not.toBeNull();

        // Incremental Follow suffix append with `followAppendBase` reuses the prefix node and keeps dir="rtl".
        const appendResult = await window.renderMarkdown(suffix, {
            context: 'quicklook',
            followFile: true,
            followAppendBase: baseDoc.length,
            uiLanguage: 'en',
            documentId: 'w23-17',
        });
        expect(appendResult).toBeUndefined();
        expect(preview.firstElementChild).toBe(retainedPrefixNode);
        expect(preview.getAttribute('dir')).toBe('rtl');
        expect(window.exportHTML()).toContain('dir="rtl"');
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('dir="rtl"');

        // Fresh render of identical final bytes agrees.
        window.resetDocumentSurface();
        await window.renderMarkdown(appendedDoc, {
            context: 'app',
            uiLanguage: 'en',
            documentId: 'w23-17-fresh',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');

        // Control: display:none ancestor still suppresses descendant visibility:visible.
        await window.renderMarkdown(
            'A<span style="display:none">draft<b style="visibility:visible">مرحبا بالعالم</b></span>\n\nend',
            { context: 'app', uiLanguage: 'en', documentId: 'w23-17-ctrl' }
        );
        expect(preview.getAttribute('dir')).toBeNull();
    });

    test('W23-19: separateMathLinks preserves nested formatting around all three pieces and keeps nested anchor IDs unique', () => {
        const container = document.createElement('div');
        container.innerHTML =
            '<a href="#outer"><em id="lemma"><span id="keep-pre">before</span> ' +
            '<span class="flux-math"></span> ' +
            '<span id="keep-post">after</span></em></a>';
        const innerLink = document.createElement('a');
        innerLink.className = 'math-reference-link';
        innerLink.href = '#eq-1';
        innerLink.textContent = '(1)';
        container.querySelector('.flux-math')!.appendChild(innerLink);
        document.body.appendChild(container);

        separateMathLinks(container.querySelector('.flux-math')!);

        expect(container.querySelectorAll('#lemma')).toHaveLength(1);
        expect(container.querySelectorAll('#keep-pre')).toHaveLength(1);
        expect(container.querySelectorAll('#keep-post')).toHaveLength(1);
        expect(container.querySelectorAll('a[href="#outer"]')).toHaveLength(2);
        const eqLink = container.querySelector<HTMLAnchorElement>('a[href="#eq-1"]')!;
        expect(eqLink).not.toBeNull();
        // Formatting ancestor `<em>` is preserved around prefix, formula, and suffix.
        expect(eqLink.closest('em')).not.toBeNull();
        expect(container.querySelectorAll('a[href="#outer"] em')).toHaveLength(2);
        container.remove();
    });

    test('W23-20: afterprint Find restoration keeps manually collapsed blockquotes closed while Next still reveals them', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Alpha outside\n\n> Alpha inside quote\n', {
            context: 'app',
            documentId: 'w23-20',
            collapseBlockquotes: false,
        });
        expect(window.showSearch()).toBe(true);
        const searchInput = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        searchInput.value = 'Alpha';
        searchInput.dispatchEvent(new Event('input', { bubbles: true }));
        // Advance to match #2 (inside quote).
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container .search-button-next')!;
        nextBtn.click();
        expect(document.querySelector('#search-container .search-match-counter')?.textContent).toBe('2/2');

        // Manually collapse all quotes via aggregate toggle.
        const collapseBtn = document.querySelector<HTMLButtonElement>('#collapse-btn-container button')!;
        collapseBtn.click();
        expect(collapseBtn.getAttribute('aria-expanded')).toBe('false');
        expect(preview.querySelector('.blockquote-placeholder')).not.toBeNull();

        // Print round trip must NOT reopen the collapsed quote.
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(collapseBtn.getAttribute('aria-expanded')).toBe('false');
        expect(preview.querySelector('.blockquote-placeholder')).not.toBeNull();
        expect(document.querySelector('#search-container .search-match-counter')?.textContent).toBe('2/2');

        // Pressing Next explicitly reveals the match in the quote.
        nextBtn.click(); // wraps to 1/2
        nextBtn.click(); // navigates to 2/2 inside quote
        expect(preview.querySelector('.blockquote-placeholder')).toBeNull();
    });

    test('W23-21: narrow Contents yields Escape to Find input during IME composition and active Find', async () => {
        Object.defineProperty(window, 'innerWidth', { value: 700, writable: true, configurable: true });
        await window.renderMarkdown('# Section One\n\nSome searchable body text\n', {
            context: 'app',
            documentId: 'w23-21',
        });

        // Open narrow Contents overlay.
        const tocBtn = document.querySelector<HTMLButtonElement>('#toc-button-container .toc-toggle')!;
        tocBtn.click();
        const tocNav = document.querySelector<HTMLElement>('#toc-navigation')!;
        expect(tocNav.hidden).toBe(false);

        // Open Find via Cmd+F.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'f', metaKey: true, bubbles: true, cancelable: true }));
        const searchInput = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        expect(document.activeElement).toBe(searchInput);

        // Start IME composition and send Escape from Find input: neither Contents nor Find closes.
        searchInput.dispatchEvent(new Event('compositionstart'));
        searchInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        expect(tocNav.hidden).toBe(false);
        expect(document.activeElement).toBe(searchInput);

        // End composition and send Escape: dismisses Find, leaving Contents open.
        searchInput.dispatchEvent(new Event('compositionend'));
        searchInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        expect(document.getElementById('search-container')!.style.display).toBe('none');
        expect(tocNav.hidden).toBe(false);

        // Next Escape now closes Contents.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        expect(tocNav.hidden).toBe(true);
    });

    test('W23-22: Find matches single-space phrases in white-space:pre-line while preserving newlines and pre-wrap', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<div id="pl" style="white-space:pre-line">alpha   beta\ngamma</div>\n\n' +
            '<div id="pw" style="white-space:pre-wrap">alpha   beta</div>\n',
            { context: 'app', documentId: 'w23-22' }
        );

        const engine = new SearchEngine();
        // Single-space phrase matches 3 spaces in pre-line, NOT in pre-wrap.
        expect(engine.search('alpha beta', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        const mark = preview.querySelector<HTMLElement>('#pl .search-highlight')!;
        expect(mark).not.toBeNull();
        expect(mark.textContent).toBe('alpha   beta');
        expect(preview.querySelector('#pw .search-highlight')).toBeNull();
        engine.clear();

        // Phrase crossing preserved newline in pre-line does NOT match.
        expect(engine.search('beta gamma', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        engine.clear();

        // Regex search stays exact (no implicit whitespace collapsing).
        expect(engine.search('alpha beta', { caseSensitive: false, wholeWord: false, useRegex: true })).toBe(0);
        engine.clear();
    });

    test('W23-23: delayed image error inside authored #toc-container lookalike gets feedback while real shell churn is ignored', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const feedbackPosts: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: msg => feedbackPosts.push(msg) };

        await window.renderMarkdown(
            '<div id="toc-container"><img id="inside-lookalike" src="missing.png" alt="Figure"></div>\n\n' +
            '<img id="normal-sibling" src="missing2.png" alt="Sibling">\n',
            { context: 'app', documentGeneration: 'w23-23-gen', baseUrl: 'file:///docs/' }
        );
        await flushTimersAndMicrotasks(20);
        feedbackPosts.length = 0;

        const imgInside = preview.querySelector<HTMLImageElement>('#inside-lookalike')!;
        const imgSibling = preview.querySelector<HTMLImageElement>('#normal-sibling')!;
        imgInside.classList.add('image-load-failed');
        markRendererOwned(imgInside, 'error-node');
        imgSibling.classList.add('image-load-failed');
        markRendererOwned(imgSibling, 'error-node');
        await flushTimersAndMicrotasks(20);

        const records = feedbackPosts.filter(m => m.action === 'record' && m.kind === 'images');
        expect(records).toHaveLength(2);
        expect(imgInside.closest('.error-feedback-region')?.querySelector('.error-feedback-controls')).not.toBeNull();
        expect(imgSibling.closest('.error-feedback-region')?.querySelector('.error-feedback-controls')).not.toBeNull();

        // Mutating the real shell #toc-container does not produce spurious records.
        const realShellToc = document.querySelector<HTMLElement>('#reading-layout > #toc-container')!;
        const countBefore = feedbackPosts.length;
        const churn = document.createElement('span');
        realShellToc.appendChild(churn);
        await flushTimersAndMicrotasks(20);
        expect(feedbackPosts.length).toBe(countBefore);
    });

    test('W23-24: Diagram Focus Cmd++/Cmd+-, stepReadingZoom, and toolbar +/- all step by exact 1.25x without zooming document', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', { context: 'app', documentId: 'w23-24' });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        const entry = diagramForHost(host)!;

        // Zoom in via all 3 routes from factor 1.0 -> exact 1.25 (125%).
        entry.controls.setFactor(1);
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '+', metaKey: true, bubbles: true, cancelable: true }));
        expect(entry.controls.factor).toBeCloseTo(1.25, 6);
        expect(getCurrentReadingZoom()).toBe(1.0);

        entry.controls.setFactor(1);
        window.stepReadingZoom(0.1);
        expect(entry.controls.factor).toBeCloseTo(1.25, 6);
        expect(getCurrentReadingZoom()).toBe(1.0);

        entry.controls.setFactor(1);
        const plusBtn = host.querySelectorAll<HTMLButtonElement>('.mermaid-tools button')[2];
        plusBtn.click();
        expect(entry.controls.factor).toBeCloseTo(1.25, 6);

        // Zoom out via all 3 routes from factor 1.0 -> exact 0.8 (80%).
        entry.controls.setFactor(1);
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '-', metaKey: true, bubbles: true, cancelable: true }));
        expect(entry.controls.factor).toBeCloseTo(0.8, 6);
        expect(getCurrentReadingZoom()).toBe(1.0);

        entry.controls.setFactor(1);
        window.stepReadingZoom(-0.1);
        expect(entry.controls.factor).toBeCloseTo(0.8, 6);

        entry.controls.setFactor(1);
        const minusBtn = host.querySelectorAll<HTMLButtonElement>('.mermaid-tools button')[0];
        minusBtn.click();
        expect(entry.controls.factor).toBeCloseTo(0.8, 6);
    });

    test('W23-25: reading history captures return origin BEFORE expanding collapsed ancestors above the viewport', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const journeyPosts: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.readingJourney = { postMessage: msg => journeyPosts.push(msg) };

        await window.renderMarkdown(
            '> ## Inside Quote\n>\n> Tall quoted content.\n\n<p id="origin-para">Origin paragraph below quote</p>\n',
            { context: 'app', documentId: 'w23-25', collapseBlockquotes: true }
        );

        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        const placeholder = preview.querySelector<HTMLElement>('.blockquote-placeholder')!;
        const heading = preview.querySelector<HTMLElement>('#inside-quote')!;
        const originPara = preview.querySelector<HTMLElement>('#origin-para')!;
        expect(quote.style.display).toBe('none');

        // Model dynamic layout: while quote is collapsed, originPara sits at top=100;
        // once quote expands (style.display !== 'none'), quote expands by +1200px pushing originPara to top=1300.
        const isExpanded = () => quote.style.display !== 'none';
        placeholder.getBoundingClientRect = () => (isExpanded() ? new DOMRect(0, 0, 0, 0) : new DOMRect(0, -100, 600, 40));
        quote.getBoundingClientRect = () => (isExpanded() ? new DOMRect(0, -100, 600, 1200) : new DOMRect(0, 0, 0, 0));
        heading.getBoundingClientRect = () => (isExpanded() ? new DOMRect(0, -80, 600, 40) : new DOMRect(0, 0, 0, 0));
        originPara.getBoundingClientRect = () => (isExpanded() ? new DOMRect(0, 1300, 600, 40) : new DOMRect(0, 100, 600, 40));

        journeyPosts.length = 0;
        expect(jumpToReadingTarget(heading)).toBe(true);

        const jumpPost = journeyPosts.find(p => p.action === 'jump') as {
            before?: { id?: string; top?: number };
            after?: { index?: number; scrollY?: number };
        } | undefined;
        expect(jumpPost).toBeDefined();
        expect(jumpPost?.before?.id).toBe('origin-para');
        expect(jumpPost?.before?.top).toBe(100);
        expect(jumpPost?.after?.index).toBe(0);

        // Open-ancestor control: when quote is already open and scrolled above viewport, jump captures origin accurately.
        journeyPosts.length = 0;
        quote.getBoundingClientRect = () => new DOMRect(0, -1300, 600, 1200);
        heading.getBoundingClientRect = () => new DOMRect(0, -1280, 600, 40);
        originPara.getBoundingClientRect = () => new DOMRect(0, 200, 600, 40);
        expect(jumpToReadingTarget(heading)).toBe(true);
        const openJump = journeyPosts.find(p => p.action === 'jump') as { before?: { id?: string } } | undefined;
        expect(openJump?.before?.id).toBe('origin-para');
    });
});
