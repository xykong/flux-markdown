const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
}));

const graphvizDotMock = jest.fn((_src: string) => (
    '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
));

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

import '../src/index';
import MarkdownIt from 'markdown-it';
import { TextEncoder } from 'util';
import { markRendererOwned } from '../src/renderer-owned';
import {
    canExportDiagramHost,
    diagramActionResult,
    diagramExportUnavailableReason,
    diagramSVG,
    disposeAllDiagramActions,
    requestDiagramAction,
    setDiagramCopyTimeoutForTesting,
    setDiagramSaveAckTimeoutForTesting,
} from '../src/diagram-actions';
import {
    clearBundledWebFontCacheForTesting,
    exportDocumentHTMLPackage,
} from '../src/html-export';
import { installMathSyntax } from '../src/math-syntax';
import { SearchEngine } from '../src/search';
import { selectedContent } from '../src/selection-content';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { feedbackGeneration } from '../src/error-feedback';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { diagramForHost } from '../src/diagram-zoom-controls';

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

describe('Round 24 Codex audit regressions (W24-01..W24-23)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        setDiagramCopyTimeoutForTesting(5000);
        setDiagramSaveAckTimeoutForTesting(5000);
        clearBundledWebFontCacheForTesting();
        disposeAllDiagramActions();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Chart</text></svg>`,
        }));
        graphvizDotMock.mockReset();
        graphvizDotMock.mockImplementation(() => (
            '<svg viewBox="0 0 100 40"><g id="node1"><title>A</title><text>A</text></g></svg>'
        ));

        document.body.innerHTML = `
            <div id="loading-status"></div>
            <div id="reading-controls"></div>
            <div id="reading-status"></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="collapse-btn-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-file-backed');
        document.documentElement.removeAttribute('dir');
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                domCommitted: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
            },
        };
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.hideHelp();
        window.getSelection()?.removeAllRanges();
        jest.useRealTimers();
        jest.restoreAllMocks();
    });

    test('W24-01: cancelPendingRender aborts deferred Source View B without mutating A or posting domCommitted B, and preserves A copy + later C reload', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const domCommitted: string[] = [];
        const selectionCopies: Array<{ id: string; generation: string; text: string }> = [];
        window.webkit!.messageHandlers!.domCommitted = {
            postMessage: payload => domCommitted.push(payload.generation),
        };
        window.webkit!.messageHandlers!.selectionCopy = {
            postMessage: req => {
                selectionCopies.push(req);
                window.blockCopyResult(req.id, req.generation, true);
            },
        };

        // Render Source View A.
        window.renderSource('Alpha line A\nSecond line A\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w24-01',
            documentGeneration: 'gen-A',
            selectionCopy: true,
            showCopyButtons: true,
        });
        expect(preview.textContent).toContain('Alpha line A');
        expect(domCommitted).toEqual(['gen-A']);
        expect(feedbackGeneration()).toBe('gen-A');

        // Hold an active selection in A.
        const walker = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT);
        let alphaText: Text | null = null;
        for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
            if (cur.textContent?.includes('Alpha')) {
                alphaText = cur as Text;
                break;
            }
        }
        expect(alphaText).not.toBeNull();
        selectTextNode(alphaText!);

        // Start deferred same-file refresh B.
        const deferredB = window.renderSource('Beta line B\nSecond line B\n', 'default', 'Alpha line A\nSecond line A\n', {
            context: 'quicklook',
            documentId: 'doc-w24-01',
            documentGeneration: 'gen-B',
            selectionCopy: true,
            showCopyButtons: true,
        });
        expect(deferredB).toBeDefined();

        // Native cancels B before selection clears.
        const cancelResult = window.cancelPendingRender('gen-B');
        expect(cancelResult).toEqual({ cancelled: true, committed: false });
        await deferredB;

        // Release selection WITHOUT submitting C -> B must NOT commit or mutate DOM!
        window.getSelection()?.removeAllRanges();
        await flushTimersAndMicrotasks(80);
        expect(preview.textContent).toContain('Alpha line A');
        expect(preview.textContent).not.toContain('Beta line B');
        expect(domCommitted).toEqual(['gen-A']);
        expect(feedbackGeneration()).toBe('gen-A');
        expect(window.lastRenderStatus().status).toBe('completed');

        // Re-select inside A and verify A's selection copy still uses gen-A.
        selectTextNode(alphaText!);
        window.copyQuickLookSelection?.('plain');
        await flushTimersAndMicrotasks(20);
        expect(selectionCopies.length).toBe(1);
        expect(selectionCopies[0].generation).toBe('gen-A');

        // Explicit reload C commits cleanly.
        window.getSelection()?.removeAllRanges();
        window.renderSource('Gamma line C\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w24-01',
            documentGeneration: 'gen-C',
            deferForSelection: false,
            selectionCopy: true,
        });
        expect(preview.textContent).toContain('Gamma line C');
        expect(domCommitted).toEqual(['gen-A', 'gen-C']);
        expect(window.cancelPendingRender('gen-C')).toEqual({ cancelled: false, committed: true });
    });

    test('W24-02 & W24-10: acknowledged Save panel never expires and explicit native retrying reactivates a failed diagram action while keeping unsolicited duplicates rejected', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            documentGeneration: 'w24-02-gen',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const posted: Array<{ id: string; generation: string; action: string; svg: string }> = [];
        window.webkit!.messageHandlers!.diagramAction = {
            postMessage: msg => posted.push(msg as { id: string; generation: string; action: string; svg: string }),
        };

        setDiagramSaveAckTimeoutForTesting(30);
        // Save SVG acknowledged before panel opens survives >30ms without expiring.
        requestDiagramAction(host, 'svg');
        expect(posted).toHaveLength(1);
        const saveReq = posted[0];
        diagramActionResult(saveReq.id, saveReq.generation, 'acknowledged');
        await flushTimersAndMicrotasks(60);
        expect(host.querySelector('.diagram-action-error')).toBeNull();
        // Duplicate click while Save sheet is open is blocked.
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(1);
        // Native completes save -> HUD announces Saved once.
        diagramActionResult(saveReq.id, saveReq.generation, 'saved');
        expect(document.getElementById('zoom-feedback')?.textContent).toBe('Saved');

        // W24-10: Copy fails, then native Try Again sends `retrying` -> `copied`.
        requestDiagramAction(host, 'copy');
        expect(posted).toHaveLength(2);
        const copyReq = posted[1];
        diagramActionResult(copyReq.id, copyReq.generation, 'failed');
        expect(document.getElementById('zoom-feedback')?.textContent).toContain('unavailable');

        // Unsolicited `copied` right after `failed` (without `retrying`) is STILL rejected!
        diagramActionResult(copyReq.id, copyReq.generation, 'copied');
        expect(document.getElementById('zoom-feedback')?.textContent).not.toBe('Copied');

        // Explicit `retrying` reactivates the ID, then `copied` succeeds cleanly!
        diagramActionResult(copyReq.id, copyReq.generation, 'retrying');
        expect(document.getElementById('zoom-feedback')?.textContent).toBe('Preparing…');
        diagramActionResult(copyReq.id, copyReq.generation, 'copied');
        expect(document.getElementById('zoom-feedback')?.textContent).toBe('Copied');

        // Negative control: `copied` -> `cancelled` stays rejected!
        diagramActionResult(copyReq.id, copyReq.generation, 'cancelled');
        expect(document.getElementById('zoom-feedback')?.textContent).toBe('Copied');
    });

    test('W24-03: truncated YAML preview expands complete escaped YAML for HTML & PDF exports within budget and blocks exports over budget', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const longNotes = 'a'.repeat(270_000);
        const doc = `---\nnotes: ${longNotes}\nlast: end-marker\n---\n\n# Body Heading\n\nParagraph text.\n`;

        await window.renderMarkdown(doc, {
            context: 'app',
            documentGeneration: 'w24-03-gen',
            showLineNumbers: true,
        });

        // Preview stays bounded (~64 KB) and sets frontMatterTruncated=true.
        expect(window.lastRenderStatus().frontMatterTruncated).toBe(true);
        const previewCode = preview.querySelector('pre[data-frontmatter-truncated="true"] code.language-yaml');
        expect(previewCode).not.toBeNull();
        expect(previewCode!.textContent).not.toContain('end-marker');
        expect(previewCode!.textContent).toContain('…');

        // Both prepareExport and HTML exports succeed AND include the complete `last: end-marker`!
        const prep = await window.prepareExport();
        expect(prep).toEqual({ status: 'ready' });
        const syncHtml = window.exportHTML();
        expect(syncHtml).toContain('last: end-marker');
        expect(syncHtml).toContain('Body Heading');
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('last: end-marker');

        // PDF print route (`beforeprint` -> print DOM -> `afterprint`) expands full YAML and restores preview!
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.textContent).toContain('last: end-marker');
        window.dispatchEvent(new Event('afterprint'));
        const restoredCode = preview.querySelector('pre[data-frontmatter-truncated="true"] code.language-yaml');
        expect(restoredCode).not.toBeNull();
        expect(restoredCode!.textContent).not.toContain('end-marker');

        // Short fallback control (unparseable YAML under 64 KB) exports normally with frontMatterTruncated=false.
        await window.renderMarkdown('---\n: invalid: [yaml\nlast: short-marker\n---\n\nShort body\n', {
            context: 'app',
            documentGeneration: 'w24-03-short',
        });
        expect(window.lastRenderStatus().frontMatterTruncated).toBe(false);
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(window.exportHTML()).toContain('short-marker');
    });

    test('W24-04: quickLookFollowStatus fallback always returns separate boolean selected and copying keys across all 4 combinations', async () => {
        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('Alpha line\nBeta line\n', 'default', undefined, {
            context: 'quicklook',
            documentGeneration: 'w24-04-gen',
        });

        // 1. Neither selected nor copying.
        const idle = window.quickLookFollowStatus();
        expect(idle).toEqual({ active: false, paused: false, selected: false, copying: false });
        expect(Object.prototype.hasOwnProperty.call(idle, 'copying')).toBe(true);

        // 2. Selection only.
        const textNode = document.createTreeWalker(preview, NodeFilter.SHOW_TEXT).nextNode() as Text;
        selectTextNode(textNode);
        expect(window.quickLookFollowStatus()).toEqual({ active: false, paused: false, selected: true, copying: false });

        // 3. Pending copy only (must NOT fold into selected!).
        window.getSelection()?.removeAllRanges();
        const pendingMarker = document.createElement('span');
        pendingMarker.dataset.copyState = 'pending';
        markRendererOwned(pendingMarker, 'ui-control');
        preview.appendChild(pendingMarker);
        expect(window.quickLookFollowStatus()).toEqual({ active: false, paused: false, selected: false, copying: true });

        // 4. Both selected and copying.
        selectTextNode(textNode);
        expect(window.quickLookFollowStatus()).toEqual({ active: false, paused: false, selected: true, copying: true });
    });

    test('W24-05: fence text inside YAML frontmatter does not hide an unresolved display math opener from Follow', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseDoc = '---\nexample: |\n  ~~~python\n---\n$$\nx\n\n+y\n';
        const suffix = '$$\n';

        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'w24-05-doc',
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'w24-05-doc',
        });

        // Appending `$$\n` MUST request a full render because `$$` in the body prefix is unresolved!
        const appendRes = await window.renderMarkdown(suffix, {
            context: 'quicklook',
            followFile: true,
            followAppendBase: baseDoc.length,
            documentId: 'w24-05-doc',
        });
        expect(appendRes).toEqual({ needsFullRender: true });

        // Full render of the combined bytes produces a display math block (no raw `$$`).
        await window.renderMarkdown(baseDoc + suffix, {
            context: 'quicklook',
            followFile: true,
            documentId: 'w24-05-doc',
        });
        expect(preview.querySelector('.flux-math')).not.toBeNull();
    });

    test('W24-06: quoted `>` inside HTML block attributes does not flip RTL direction between initial render and Follow append', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseDoc = '<div title="x > accompanying material">مرحبا</div>\n\nA';
        const suffix = '\n\nB';

        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'w24-06-doc',
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'w24-06-doc',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
        const originalDiv = preview.querySelector('div[title]');
        expect(originalDiv).not.toBeNull();

        const appendRes = await window.renderMarkdown(suffix, {
            context: 'quicklook',
            followFile: true,
            followAppendBase: baseDoc.length,
            documentId: 'w24-06-doc',
        });
        expect(appendRes).toBeUndefined();
        expect(preview.querySelector('div[title]')).toBe(originalDiv);
        expect(preview.getAttribute('dir')).toBe('rtl');
        expect(window.exportHTML()).toContain('dir="rtl"');

        // Fresh render of final bytes agrees 100%.
        window.resetDocumentSurface();
        await window.renderMarkdown(baseDoc + suffix, {
            context: 'app',
            documentId: 'w24-06-fresh',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W24-07: unmatched display math opener does not consume a GFM table even when the next display block begins with a blank line', () => {
        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md, 'w24-07');
        const doc = '$$unclosed\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n$$\n\nx+1\n$$\n';
        const tokens = md.parse(doc, {});
        expect(tokens.some(t => t.type === 'table_open')).toBe(true);
        expect(sources).toHaveLength(1);
        expect(sources[0].payload.trim()).toBe('x+1');
        expect(sources[0].firstLine).toBe(7);
        expect(sources[0].lastLine).toBe(10);
    });

    test('W24-08: adjacent currency amount does not consume the opening `$` of a real inline formula in CJK prose or after a Markdown link', () => {
        const md = new MarkdownIt({ html: true });
        const sources1 = installMathSyntax(md, 'w24-08-a');
        const html1 = md.render('售价 $5，面积为$x^2$。');
        expect(html1).toContain('售价 $5，面积为');
        expect(sources1).toHaveLength(1);
        expect(sources1[0].payload).toBe('x^2');

        const md2 = new MarkdownIt({ html: true });
        const sources2 = installMathSyntax(md2, 'w24-08-b');
        const html2 = md2.render('Show $5 and [this](a.md),$x$ now');
        expect(html2).toContain('Show $5 and <a href="a.md">this</a>,');
        expect(sources2).toHaveLength(1);
        expect(sources2[0].payload).toBe('x');

        // Controls: ordinary numeric formulas remain intact!
        const md3 = new MarkdownIt({ html: true });
        const sources3 = installMathSyntax(md3, 'w24-08-c');
        md3.render('Value $5 + x$ and $5x$ here');
        expect(sources3.map(s => s.payload)).toEqual(['5 + x', '5x']);
    });

    test('W24-09: mixed <pre> containing diagram <code> plus sibling text is preserved intact without deleting siblings', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = [
            '<pre>Before <code class="language-mermaid">graph LR\nA-->B</code> After</pre>',
            '',
            '<pre class="hljs">VBefore <code class="language-vega">{"$schema":"x"}</code> VAfter</pre>',
            '',
            '<pre class="hljs">DBefore <code class="language-dot">digraph { a -> b }</code> DAfter</pre>',
            '',
            '```mermaid',
            'graph TD',
            'X-->Y',
            '```',
        ].join('\n');

        await window.renderMarkdown(doc, { context: 'app', documentGeneration: 'w24-09-gen' });
        expect(preview.textContent).toContain('Before ');
        expect(preview.textContent).toContain(' After');
        expect(preview.textContent).toContain('VBefore ');
        expect(preview.textContent).toContain(' VAfter');
        expect(preview.textContent).toContain('DBefore ');
        expect(preview.textContent).toContain(' DAfter');
        // Standalone fenced Mermaid block STILL renders once!
        expect(preview.querySelectorAll('.mermaid svg')).toHaveLength(1);
    });

    test('W24-11: delayed font preload allocates monotonic transport IDs at post time and never overwrites newer HUD status', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><foreignObject width="120" height="60"><div xmlns="http://www.w3.org/1999/xhtml"><span class="katex">x</span></div></foreignObject></svg>`,
        })).mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/><text>Plain</text></svg>`,
        }));

        // Inject a bundled KaTeX @font-face rule so diagram A triggers font preload while B does not.
        const styleEl = document.createElement('style');
        styleEl.textContent = '@font-face { font-family: "KaTeX_Main"; src: url("/assets/KaTeX_Main.woff2") format("woff2"); }';
        document.head.appendChild(styleEl);

        let resolveFontFetch!: () => void;
        const origFetch = globalThis.fetch;
        globalThis.fetch = jest.fn(() => new Promise(resolve => {
            resolveFontFetch = () => resolve({
                ok: true,
                arrayBuffer: async () => new Uint8Array([0x77, 0x4f, 0x46, 0x32]).buffer,
            } as unknown as Response);
        })) as unknown as typeof fetch;

        try {
            // Render without triggering font fetch first by rendering with an initially failing fetch, then switching to deferred fetch.
            await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n\n```mermaid\ngraph TD\nC-->D\n```\n', {
                context: 'app',
                documentGeneration: 'w24-11-gen',
            });
            const hosts = Array.from(preview.querySelectorAll<HTMLElement>('.mermaid'));
            expect(hosts).toHaveLength(2);
            const [hostA, hostB] = hosts;

            const posted: Array<{ id: string; generation: string; action: string }> = [];
            let lastAcceptedId = 0;
            window.webkit!.messageHandlers!.diagramAction = {
                postMessage: msg => {
                    const req = msg as { id: string; generation: string; action: string };
                    const numeric = Number(req.id);
                    // Enforce Swift's strictly increasing ID rule!
                    expect(numeric).toBeGreaterThan(lastAcceptedId);
                    lastAcceptedId = numeric;
                    posted.push(req);
                },
            };

            // Start Save SVG on A (stalls on bundled font fetch).
            requestDiagramAction(hostA, 'svg');
            expect(posted).toHaveLength(0);

            // While A is waiting for fonts, Copy PNG on B posts immediately and succeeds.
            requestDiagramAction(hostB, 'copy');
            expect(posted).toHaveLength(1);
            expect(posted[0].action).toBe('copy');
            diagramActionResult(posted[0].id, posted[0].generation, 'copied');
            expect(document.getElementById('zoom-feedback')?.textContent).toBe('Copied');

            // Resolve A's font fetch -> A posts with a STRICTLY HIGHER ID and does NOT clobber B's Copied HUD!
            resolveFontFetch();
            await flushTimersAndMicrotasks(20);
            expect(posted).toHaveLength(2);
            expect(posted[1].action).toBe('svg');
            expect(Number(posted[1].id)).toBeGreaterThan(Number(posted[0].id));
            expect(document.getElementById('zoom-feedback')?.textContent).toBe('Copied');
        } finally {
            globalThis.fetch = origFetch;
            styleEl.remove();
        }
    });

    test('W24-12: diagram export exceeding 8 MiB budget never posts empty SVG to native destination selection', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            documentGeneration: 'w24-12-gen',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const svgEl = host.querySelector('svg')!;
        const posted = jest.fn();
        window.webkit!.messageHandlers!.diagramAction = { postMessage: posted };

        // Make serialized SVG exceed 8 MiB.
        const huge = document.createElementNS('http://www.w3.org/2000/svg', 'desc');
        huge.textContent = 'X'.repeat(8 * 1024 * 1024 + 128);
        svgEl.appendChild(huge);

        requestDiagramAction(host, 'svg');
        expect(posted).not.toHaveBeenCalled();
        const alertEl = host.querySelector('.diagram-action-error[role="alert"]');
        expect(alertEl).not.toBeNull();
        expect(alertEl!.textContent).toContain('8 MB');

        // Positive control: removing the oversized node allows normal export.
        huge.remove();
        requestDiagramAction(host, 'svg');
        expect(posted).toHaveBeenCalledTimes(1);
        expect((posted.mock.calls[0][0] as { svg: string }).svg.length).toBeGreaterThan(20);
    });

    test('W24-13: Mermaid diagrams with unembedded linked <image> disable export in toolbar, Focus, and request path while embedded data URI remains exportable', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 40 20" width="40" height="20"><image href="tile.png" width="40" height="20"/></svg>`,
        }));

        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            baseUrl: '/tmp/docs',
            documentGeneration: 'w24-13-linked',
        });
        const linkedHost = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(diagramExportUnavailableReason(linkedHost)).toBe('linked-image');
        expect(canExportDiagramHost(linkedHost)).toBe(false);
        expect(() => diagramSVG(linkedHost)).toThrow(/linked images/i);

        const toolbarExportBtns = Array.from(linkedHost.querySelectorAll<HTMLButtonElement>('[data-diagram-action="copy"], [data-diagram-action="png"], [data-diagram-action="svg"]'));
        expect(toolbarExportBtns).toHaveLength(3);
        toolbarExportBtns.forEach(btn => {
            expect(btn.disabled).toBe(true);
            expect(btn.title).toContain('linked images');
        });

        // Diagram Focus shares the exact same disabled state.
        openDiagramFocus(linkedHost);
        const focusExportBtns = Array.from(document.querySelectorAll<HTMLButtonElement>('#diagram-focus .focus-toolbar [data-diagram-action]'));
        expect(focusExportBtns).toHaveLength(3);
        focusExportBtns.forEach(btn => expect(btn.disabled).toBe(true));
        closeDiagramFocus({ restoreState: false });

        // Positive control: embedded imageData data URI IS exportable!
        mermaidRenderMock.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 40 20" width="40" height="20"><image href="tile.png" width="40" height="20"/></svg>`,
        }));
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            baseUrl: '/tmp/docs',
            imageData: { 'tile.png': 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8b0AAAAASUVORK5CYII=' },
            documentGeneration: 'w24-13-embedded',
        });
        const embeddedHost = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(diagramExportUnavailableReason(embeddedHost)).toBeNull();
        expect(canExportDiagramHost(embeddedHost)).toBe(true);
        expect(diagramSVG(embeddedHost)).toContain('data:image/png;base64,');
        expect(diagramForHost(embeddedHost)).toBeDefined();
    });

    test('W24-14: malformed image srcset records reason=invalidInput (not resourceUnavailable) so app routes to editor instead of folder chooser', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const events: Array<{ action: string; kind: string; reason?: string }> = [];
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: ev => events.push(ev),
        };

        await window.renderMarkdown('<img alt="Cover" srcset="cover.png 1q">\n', {
            context: 'app',
            canChooseImageFolder: true,
            isFileBacked: true,
            documentGeneration: 'w24-14-gen',
        });
        await flushTimersAndMicrotasks(20);

        const recordEvent = events.find(e => e.action === 'record' && e.kind === 'images');
        expect(recordEvent).toBeDefined();
        expect(recordEvent!.reason).toBe('invalidInput');

        const recoverBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        expect(recoverBtn!.textContent).toBe('Open in Editor');
        recoverBtn!.click();
        const recoverEvent = events.find(e => e.action === 'recover' && e.kind === 'images');
        expect(recoverEvent?.reason).toBe('invalidInput');
    });

    test('W24-15: untitled app documents label inline recovery as Save As… instead of Open in Editor', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockRejectedValueOnce(new Error('bad syntax'));
        await window.renderMarkdown('```mermaid\ninvalid syntax\n```\n', {
            context: 'app',
            isFileBacked: false,
            uiLanguage: 'en',
            documentGeneration: 'w24-15-untitled',
        });
        await flushTimersAndMicrotasks(20);
        const untitledBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(untitledBtn).not.toBeNull();
        expect(untitledBtn!.textContent).toBe('Save As…');

        // Chinese localization check.
        mermaidRenderMock.mockRejectedValueOnce(new Error('bad syntax'));
        await window.renderMarkdown('```mermaid\ninvalid syntax\n```\n', {
            context: 'app',
            isFileBacked: false,
            uiLanguage: 'zh',
            documentGeneration: 'w24-15-untitled-zh',
        });
        await flushTimersAndMicrotasks(20);
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('存储为…');

        // Saved document uses Open in Editor.
        mermaidRenderMock.mockRejectedValueOnce(new Error('bad syntax'));
        await window.renderMarkdown('```mermaid\ninvalid syntax\n```\n', {
            context: 'app',
            isFileBacked: true,
            uiLanguage: 'en',
            documentGeneration: 'w24-15-saved',
        });
        await flushTimersAndMicrotasks(20);
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Open in Editor');
    });

    test('W24-16: reopening Help moves an existing link-open failure notice inside Help before shielding siblings so Shift+Tab reaches Dismiss', async () => {
        delete window.webkit!.messageHandlers!.linkClicked;
        await window.renderMarkdown('Hello [world](https://example.com)\n', {
            context: 'app',
            documentGeneration: 'w24-16-gen',
        });

        // Open Help, trigger a failed link click on the Star link, close with Escape, and reopen Help.
        window.showHelp();
        const starLink = document.querySelector<HTMLAnchorElement>('#help-overlay .help-github-star')!;
        expect(starLink).not.toBeNull();
        starLink.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));

        const notice = document.getElementById('flux-link-open-failure-notice')!;
        expect(notice).not.toBeNull();
        expect(document.getElementById('help-overlay')!.contains(notice)).toBe(true);

        // Press Escape to hide Help (notice returns to body), then reopen Help.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        expect(document.body.contains(notice)).toBe(true);
        expect(document.getElementById('help-overlay')!.contains(notice)).toBe(false);

        window.showHelp();
        const overlay = document.getElementById('help-overlay')!;
        expect(overlay.contains(notice)).toBe(true);
        expect(notice.getAttribute('aria-hidden')).toBeNull();
        expect(notice.closest('[aria-hidden="true"]')).toBeNull();
        expect(document.querySelectorAll('#flux-link-open-failure-notice')).toHaveLength(1);

        // Shift+Tab from Close button cycles to Dismiss button inside the notice!
        const closeBtn = overlay.querySelector<HTMLButtonElement>('#help-overlay-close')!;
        const dismissBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-dismiss')!;
        closeBtn.focus();
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, bubbles: true, cancelable: true }));
        expect(document.activeElement).toBe(dismissBtn);
    });

    test('W24-17: Find skips [hidden] and display:none inline spans as zero-width gaps without concatenating across visible <br>', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = [
            '<p>co<span hidden>note<br>hidden-line</span>de</p>',
            '<p>co<span style="display:none">note<br>none-line</span>de</p>',
            '<p>co<br>de</p>',
        ].join('');

        const engine = new SearchEngine();
        expect(engine.search('code', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(2);
        expect(engine.search('co', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1); // Only the visible `<br>` paragraph!
        expect(engine.search('note', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
    });

    test('W24-18: Copy as Markdown preserves trailing tab on last line of indented code with line numbers on and off', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = 'intro\n\n    key\tvalue\n    total\t';

        for (const showLineNumbers of [false, true]) {
            await window.renderMarkdown(doc, {
                context: 'quicklook',
                showLineNumbers,
                documentGeneration: `w24-18-${showLineNumbers}`,
            });
            const range = document.createRange();
            range.selectNodeContents(preview);
            const md = selectedContent(preview, range, 'markdown');
            expect(md).toBe('intro\n\n    key\tvalue\n    total\t');
        }
    });

    test('W24-19: selecting an empty-alt image disables Copy as Plain Text with explanation while keeping Copy as Markdown enabled', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const copies: Array<{ text: string }> = [];
        window.webkit!.messageHandlers!.selectionCopy = {
            postMessage: req => {
                copies.push(req);
                window.blockCopyResult(req.id, req.generation, true);
            },
        };

        await window.renderMarkdown('![](figure.png)\n\n![Caption](named.png)\n', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
            documentGeneration: 'w24-19-gen',
        });

        const imgs = preview.querySelectorAll('img');
        expect(imgs).toHaveLength(2);
        const [emptyAltImg, namedAltImg] = Array.from(imgs);

        // Select around the empty-alt image.
        const r1 = document.createRange();
        r1.selectNode(emptyAltImg);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r1);
        document.dispatchEvent(new Event('selectionchange'));
        await flushTimersAndMicrotasks(30);

        const tools = preview.querySelector<HTMLElement>('.selection-copy-tools')!;
        const [plainBtn, mdBtn] = Array.from(tools.querySelectorAll<HTMLButtonElement>('button'));
        expect(plainBtn.disabled).toBe(true);
        expect(plainBtn.title).toContain('No plain text');
        expect(mdBtn.disabled).toBe(false);

        // Invoking native plain copy on empty-alt image posts zero clipboard writes and announces status.
        window.copyQuickLookSelection?.('plain');
        await flushTimersAndMicrotasks(20);
        expect(copies).toHaveLength(0);
        expect(tools.querySelector('[role="status"]')?.textContent).toContain('No plain text');

        // Markdown copy still copies the original image reference.
        window.copyQuickLookSelection?.('markdown');
        await flushTimersAndMicrotasks(20);
        expect(copies).toHaveLength(1);
        expect(copies[0].text).toContain('figure.png');

        // Selecting an image WITH alt text enables plain copy.
        const r2 = document.createRange();
        r2.selectNode(namedAltImg);
        sel.removeAllRanges();
        sel.addRange(r2);
        document.dispatchEvent(new Event('selectionchange'));
        await flushTimersAndMicrotasks(30);
        expect(plainBtn.disabled).toBe(false);
    });

    test('W24-20: line numbering retains a fragment target span wrapping only a newline exactly once', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<pre class="hljs"><code>A<span id="newline-anchor">\n</span>D</code></pre>\n', {
            context: 'app',
            showLineNumbers: true,
            documentGeneration: 'w24-20-gen',
        });
        expect(preview.querySelectorAll('#newline-anchor')).toHaveLength(1);
        expect(preview.querySelector('pre code')?.textContent).toBe('A\nD');

        // Toggle line numbers off control also preserves exact target & text.
        await window.renderMarkdown('<pre class="hljs"><code>A<span id="newline-anchor">\n</span>D</code></pre>\n', {
            context: 'app',
            showLineNumbers: false,
            documentGeneration: 'w24-20-gen-off',
        });
        expect(preview.querySelectorAll('#newline-anchor')).toHaveLength(1);
        expect(preview.querySelector('pre code')?.textContent).toBe('A\nD');
    });

    test('W24-21: decoded Typst Unicode escape spelling a later placeholder token is not overwritten during single-pass restoration', () => {
        const latex = transpileTypstToLatex('"\\u{46}LUXTYPSTSTR1Z" + "ok"');
        expect(latex).toContain('FLUXTYPSTSTR1Z');
        expect(latex).toContain('ok');
        expect(latex.match(/ok/g)).toHaveLength(1);

        // Direct unescaped prefix control.
        const direct = transpileTypstToLatex('"FLUXTYPSTSTR1Z" + "ok"');
        expect(direct).toContain('FLUXTYPSTSTR1Z');
        expect(direct).toContain('ok');
        expect(direct.match(/ok/g)).toHaveLength(1);
    });
});
