/**
 * Round 33 Web Renderer regression tests (W-01..W-11).
 */
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });

const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" viewBox="0 0 100 40" width="100" height="40"><rect width="100" height="40"/></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

const renderMathSourcesMock = jest.fn(async (sources: Array<{ id: string; raw: string; payload: string; display: boolean }>) => ({
    items: sources.map(s => ({
        id: s.id,
        html: `<svg data-math="${s.id}" viewBox="0 0 10 10"><text>${s.raw}</text></svg>`,
    })),
    errors: [],
    css: '',
}));

jest.mock('../src/math-engine', () => ({
    __esModule: true,
    renderMathSources: (...args: unknown[]) => (renderMathSourcesMock as (...a: unknown[]) => unknown)(...args),
    disposeMathEngine: jest.fn(),
}));

const vegaParseMock = jest.fn();
jest.mock('vega', () => ({
    __esModule: true,
    parse: (...args: unknown[]) => vegaParseMock(...args),
    View: jest.fn(),
}));

const graphvizDotMock = jest.fn(() => {
    throw new Error('syntax error in line 1 near bad');
});
jest.mock('@hpcc-js/wasm-graphviz', () => ({
    __esModule: true,
    Graphviz: {
        load: jest.fn(async () => ({
            dot: graphvizDotMock,
        })),
    },
}));

import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { SearchEngine } from '../src/search';
import { selectedContent } from '../src/selection-content';
import { requestDiagramAction } from '../src/diagram-actions';
import { headingPath } from '../src/reading-status';
import { blockPlainText, installBlockCopy } from '../src/block-copy';

function setupDom(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="markdown-preview"></div>
        <div id="search-container"></div>
        <div id="toc-sidebar"><div id="toc-content"></div></div>
        <div id="reading-status"></div>
    `;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            domCommitted: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            readingToolsLayout: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            diagramAction: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
        },
    } as unknown as typeof window.webkit;
    Object.defineProperty(window, 'matchMedia', {
        writable: true,
        configurable: true,
        value: jest.fn().mockImplementation((query: string) => ({
            matches: query.includes('reduce'),
            media: query,
            onchange: null,
            addListener: jest.fn(),
            removeListener: jest.fn(),
            addEventListener: jest.fn(),
            removeEventListener: jest.fn(),
            dispatchEvent: jest.fn(),
        })),
    });
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
}

describe('Round 33 Web Renderer regressions (W-01..W-11)', () => {
    beforeAll(async () => {
        setupDom();
        await import('../src/index');
    });

    beforeEach(() => {
        jest.clearAllMocks();
        window.__fluxLang = 'en';
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-can-open-in-host-app');
        document.documentElement.removeAttribute('data-file-backed');
        Object.defineProperty(window, 'scrollY', { configurable: true, writable: true, value: 0 });
        Object.defineProperty(window, 'scrollX', { configurable: true, writable: true, value: 0 });
        window.hideHelp?.();
        window.closeDiagramFocus?.();
    });

    test('W33-01: export and render readiness succeed on A when replacement B is superseded by C and C is cancelled while B math stays held', async () => {
        let resolveBMath!: () => void;
        const bMathGate = new Promise<void>(resolve => { resolveBMath = resolve; });
        let markBMathEntered!: () => void;
        const bMathEntered = new Promise<void>(resolve => { markBMathEntered = resolve; });
        let bMathFinished = false;
        let resolveCMath!: () => void;
        const cMathGate = new Promise<void>(resolve => { resolveCMath = resolve; });
        let mathCalls = 0;

        renderMathSourcesMock.mockImplementation(async (sources: Array<{ id: string; raw: string; payload: string; display: boolean }>) => {
            mathCalls++;
            const myCall = mathCalls;
            if (myCall === 1) {
                markBMathEntered();
                await bMathGate;
                bMathFinished = true;
            } else if (myCall === 2) {
                await cMathGate;
            }
            return {
                items: sources.map(s => ({
                    id: s.id,
                    html: `<svg data-math="${s.id}" viewBox="0 0 10 10"><text>${s.raw}</text></svg>`,
                })),
                errors: [],
                css: '',
            };
        });

        // First establish Quick Look preview context for doc-w33-01.
        await window.renderMarkdown('# Init\n', {
            context: 'quicklook',
            documentId: 'doc-w33-01',
            documentGeneration: 'gen-init',
            progressive: false,
        });

        // Start progressive render A that publishes batch 0 then yields before batch 1.
        const longPara = 'Alpha '.repeat(4500);
        const docA = `${longPara}\n\nFinal paragraph A.\n`;
        const renderA = window.renderMarkdown(docA, {
            context: 'quicklook',
            documentId: 'doc-w33-01',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        await new Promise(resolve => setTimeout(resolve, 0));

        // Start replacement B with math and wait until B ACTUALLY enters renderMathSources
        // (and remains unresolved while held at bMathGate).
        const renderB = window.renderMarkdown('$$b$$\n', {
            context: 'quicklook',
            documentId: 'doc-w33-01',
            documentGeneration: 'gen-B',
            enableKatex: true,
            progressive: false,
        });
        await bMathEntered;
        expect(mathCalls).toBeGreaterThanOrEqual(1);
        expect(bMathFinished).toBe(false);

        window.updateTheme('dark');

        // Start replacement C with math (superseding B before A finishes), then cancel C.
        const renderC = window.renderMarkdown('$$c$$\n', {
            context: 'quicklook',
            documentId: 'doc-w33-01',
            documentGeneration: 'gen-C',
            enableKatex: true,
            progressive: false,
        });

        const cancelRes = window.cancelPendingRender('gen-C');
        expect(cancelRes).toEqual({ cancelled: true, committed: false });
        await renderA;

        // Readiness MUST settle while B's math job is STILL held unresolved!
        expect(bMathFinished).toBe(false);
        await expect(window.waitForExportReady(200)).resolves.toBeUndefined();
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
        expect(bMathFinished).toBe(false);

        resolveBMath();
        resolveCMath();
        await Promise.all([renderB, renderC]);
        expect(bMathFinished).toBe(true);
    });

    test('W33-02: YAML fallback Copy button copies full YAML (with and without line numbers) and blocks >4 MiB without truncation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const yamlPayload = `notes: ${'a'.repeat(270_000)}\nlast: end-marker`;
        const md = `---\n${yamlPayload}\n---\n\n# Body\n`;

        for (const showLineNumbers of [true, false]) {
            await window.renderMarkdown(md, {
                context: 'app',
                documentId: `doc-w33-02-${showLineNumbers}`,
                documentGeneration: `gen-w33-02-${showLineNumbers}`,
                showLineNumbers,
                showCopyButtons: true,
                progressive: false,
            });
            const pre = preview.querySelector<HTMLElement>('pre[data-frontmatter-truncated="true"]');
            expect(pre).not.toBeNull();
            expect(blockPlainText(pre!)).toBe(yamlPayload);
            expect(blockPlainText(pre!)).toContain('last: end-marker');
            expect(blockPlainText(pre!).endsWith('…')).toBe(false);

            const copiedPayloads: string[] = [];
            const controller = installBlockCopy(preview, `gen-w33-02-${showLineNumbers}`, async req => {
                copiedPayloads.push(req.text);
                return true;
            });
            await controller.copy(pre!);
            controller.dispose();

            expect(copiedPayloads).toHaveLength(1);
            expect(copiedPayloads[0]).toBe(yamlPayload);
        }

        // Oversized (>4 MiB) YAML frontmatter MUST NOT call native copy or offer Select Text on truncated preview!
        const hugeYaml = `notes: ${'b'.repeat(4 * 1024 * 1024 + 128)}\nlast: end-marker`;
        const hugeSend = jest.fn(async () => true);
        await window.renderMarkdown(`---\n${hugeYaml}\n---\n\n# Body\n`, {
            context: 'app',
            documentId: 'doc-w33-02-huge',
            documentGeneration: 'gen-w33-02-huge',
            showLineNumbers: true,
            showCopyButtons: false,
            progressive: false,
        });
        const hugePre = preview.querySelector<HTMLElement>('pre[data-frontmatter-truncated="true"]')!;
        expect(blockPlainText(hugePre)).toBe(hugeYaml);
        const hugeController = installBlockCopy(preview, 'gen-w33-02-huge', hugeSend);
        await hugeController.copy(hugePre);
        await new Promise(resolve => setTimeout(resolve, 0));

        expect(hugeSend).not.toHaveBeenCalled();
        const errNode = hugePre.parentElement!.querySelector('.block-copy-error');
        expect(errNode?.getAttribute('data-copy-oversized')).toBe('true');
        const statusNode = hugePre.parentElement!.querySelector('.block-copy-tools [role="status"]');
        expect(statusNode?.textContent).toContain('4 MB copy limit');
        const recoverBtn = hugePre.parentElement!.querySelector<HTMLButtonElement>('.error-feedback-recover');
        expect(recoverBtn).not.toBeNull();
        expect(recoverBtn?.textContent).not.toBe('Select Text');
        hugeController.dispose();
    });

    test('W33-03: price followed by plus sign does not turn a Markdown link destination with $ into inline math', () => {
        const md = new MarkdownIt({ html: false });
        const sources = installMathSyntax(md, 'w33-03');

        const html = md.render('Price $5 + tax. See [docs](rates/$USD.md).');
        expect(sources).toHaveLength(0);
        expect(html).toContain('href="rates/$USD.md"');

        // Positive control: genuine math `$5 + x$` still parses as math!
        const md2 = new MarkdownIt({ html: false });
        const sourcesMath = installMathSyntax(md2, 'w33-03-ctrl');
        md2.render('Check $5 + x$ and [docs](rates/$USD.md).');
        expect(sourcesMath).toHaveLength(1);
        expect(sourcesMath[0].raw).toBe('$5 + x$');
    });

    test('W33-04: unmatched display opener declines across blank-separated thematic break before paired display equation', () => {
        const md = new MarkdownIt({ html: false });
        const sources = installMathSyntax(md, 'w33-04');

        const html = md.render('$$open\n\n***\n\n[Manual](guide.md)\n\n$$\nx+1\n$$\n');
        expect(html).toContain('<hr>');
        expect(html).toContain('href="guide.md"');
        expect(sources).toHaveLength(1);
        expect(sources[0].raw.trim()).toContain('x+1');
        expect(sources[0].raw).not.toContain('Manual');
    });

    test('W33-05: anchor jump during progressive render keeps collapsed blockquote target open across resulting scroll event', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const filler = Array.from({ length: 120 }, (_, i) => `Paragraph ${i}: ${'word '.repeat(50)}`).join('\n\n');
        const md = `[jump](#quoted-chapter)\n\n${filler}\n\n> # Quoted chapter\n>\n> Quoted body\n`;

        const origScrollIntoView = HTMLElement.prototype.scrollIntoView;
        HTMLElement.prototype.scrollIntoView = jest.fn(function (this: HTMLElement) {
            Object.defineProperty(window, 'scrollY', { configurable: true, writable: true, value: 430 });
        });
        const origGetBoundingClientRect = HTMLElement.prototype.getBoundingClientRect;
        HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
            if (this.id === 'quoted-chapter') {
                return { top: 430, bottom: 460, left: 0, right: 200, width: 200, height: 30, x: 0, y: 430, toJSON: () => ({}) } as DOMRect;
            }
            return { top: 0, bottom: 20, left: 0, right: 200, width: 200, height: 20, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
        };
        try {
            const renderPromise = window.renderMarkdown(md, {
                context: 'quicklook',
                documentId: 'doc-w33-05',
                documentGeneration: 'gen-w33-05',
                progressive: true,
                collapseBlockquotes: true,
            });
            await new Promise(resolve => setTimeout(resolve, 0));
            const link = preview.querySelector<HTMLAnchorElement>('a[href="#quoted-chapter"]');
            expect(link).not.toBeNull();
            link!.click();

            // Simulate the browser firing scroll at 430px after scrollIntoView before initial collapse completes.
            window.dispatchEvent(new Event('scroll'));
            await renderPromise;

            const quote = preview.querySelector<HTMLElement>('blockquote');
            expect(quote).not.toBeNull();
            expect(quote!.getAttribute('data-flux-collapsed')).not.toBe('true');
        } finally {
            HTMLElement.prototype.scrollIntoView = origScrollIntoView;
            HTMLElement.prototype.getBoundingClientRect = origGetBoundingClientRect;
        }
    });

    test('W33-06: Find does not join prose across a visible inline math source when KaTeX is disabled', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('alpha $x$ beta\n', {
            context: 'app',
            documentId: 'doc-w33-06',
            documentGeneration: 'gen-w33-06',
            enableKatex: false,
            showCopyButtons: false,
            progressive: false,
        });
        const engine = new SearchEngine();
        expect(engine.search('alpha beta', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(0);
        expect(engine.search('$x$', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(1);
        expect(engine.search('alpha', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(1);
        expect(engine.search('beta', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(1);
        engine.clear();
        expect(preview.querySelector('.flux-math-source')).not.toBeNull();
    });

    test('W33-07: failed local unconditional <picture> source with remote <img> fallback still resolves as local with Choose Image Folder', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<picture><source srcset="cover.png 1x"><img alt="Cover" src="https://example.org/fallback.png"></picture>',
            {
                context: 'app',
                baseUrl: '/docs',
                canChooseImageFolder: true,
                documentId: 'doc-w33-07',
                documentGeneration: 'gen-w33-07',
                progressive: false,
            }
        );
        const img = preview.querySelector<HTMLImageElement>('picture img')!;
        Object.defineProperty(img, 'currentSrc', { configurable: true, get: () => '' });
        img.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));

        expect(img.dataset.imageProvenance).toBe('local');
        expect(img.dataset.chooseImageFolder).toBe('true');
        const recoverBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-recover');
        expect(recoverBtn?.textContent).toBe('Choose Image Folder…');
    });

    test('W33-08: oversized >8 MiB diagram export provides executable localized recovery action in app and Quick Look', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };

        // App context -> Export HTML… button triggers errorFeedback recover with reason='exportLimit'.
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'app',
            documentId: 'doc-w33-08-app',
            documentGeneration: 'gen-w33-08-app',
            progressive: false,
        });
        const hostApp = preview.querySelector<HTMLElement>('.mermaid')!;
        const huge = document.createElementNS('http://www.w3.org/2000/svg', 'desc');
        huge.textContent = 'X'.repeat(8 * 1024 * 1024 + 64);
        hostApp.querySelector('svg')!.appendChild(huge);

        requestDiagramAction(hostApp, 'svg');
        const recoverAppBtn = hostApp.querySelector<HTMLButtonElement>('.diagram-action-error-recover');
        expect(recoverAppBtn).not.toBeNull();
        expect(recoverAppBtn!.textContent).toBe('Export HTML…');
        recoverAppBtn!.click();

        const recoverCalls = feedbackPost.mock.calls
            .map(c => c[0] as { action?: string; reason?: string })
            .filter(p => p.action === 'recover');
        expect(recoverCalls).toHaveLength(1);
        expect(recoverCalls[0].reason).toBe('exportLimit');

        // Quick Look context -> Open in FluxMarkdown button.
        feedbackPost.mockClear();
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```\n', {
            context: 'quicklook',
            documentId: 'doc-w33-08-ql',
            documentGeneration: 'gen-w33-08-ql',
            progressive: false,
        });
        const hostQL = preview.querySelector<HTMLElement>('.mermaid')!;
        const hugeQL = document.createElementNS('http://www.w3.org/2000/svg', 'desc');
        hugeQL.textContent = 'Y'.repeat(8 * 1024 * 1024 + 64);
        hostQL.querySelector('svg')!.appendChild(hugeQL);

        requestDiagramAction(hostQL, 'svg');
        const recoverQLBtn = hostQL.querySelector<HTMLButtonElement>('.diagram-action-error-recover');
        expect(recoverQLBtn).not.toBeNull();
        expect(recoverQLBtn!.textContent).toBe('Open in FluxMarkdown');
    });

    test('W33-09: Option+C does not steal focus behind open Help dialog and works again after Help closes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origRects = Object.getOwnPropertyDescriptor(Range.prototype, 'getClientRects');
        Object.defineProperty(Range.prototype, 'getClientRects', {
            configurable: true,
            value: () => [{ left: 0, right: 100, top: 0, bottom: 20 }],
        });
        try {
            await window.renderMarkdown('Selectable prose line for Quick Look.\n', {
                context: 'quicklook',
                selectionCopy: true,
                documentId: 'doc-w33-09',
                documentGeneration: 'gen-w33-09',
                progressive: false,
            });
            const p = preview.querySelector('p')!;
            const selectProse = (): void => {
                const range = document.createRange();
                range.selectNodeContents(p);
                const sel = window.getSelection()!;
                sel.removeAllRanges();
                sel.addRange(range);
                document.dispatchEvent(new Event('selectionchange'));
            };
            selectProse();
            await new Promise(resolve => setTimeout(resolve, 20));

            expect(window.showHelp()).toBe(true);
            const starLink = document.querySelector<HTMLAnchorElement>('#help-overlay .help-github-star')!;
            expect(starLink).not.toBeNull();
            starLink.focus();
            expect(document.activeElement).toBe(starLink);
            // Keep the background prose selection intact (jsdom clears selection on focus changes)
            // so this verifies Option+C is blocked specifically by the open Help modal.
            if (window.getSelection()?.isCollapsed) {
                const range = document.createRange();
                range.selectNodeContents(p);
                window.getSelection()!.removeAllRanges();
                window.getSelection()!.addRange(range);
            }
            expect(window.getSelection()?.isCollapsed).toBe(false);

            const optC = new KeyboardEvent('keydown', { key: 'ç', code: 'KeyC', altKey: true, bubbles: true, cancelable: true });
            starLink.dispatchEvent(optC);
            expect(optC.defaultPrevented).toBe(false);
            expect(document.activeElement).toBe(starLink);
            const selTools = preview.querySelector<HTMLElement>('.selection-copy-tools')!;
            expect(selTools.hidden).toBe(true);

            // After closing Help, focus leaves the hidden overlay and Option+C activates the toolbar again.
            window.hideHelp();
            await new Promise(resolve => setTimeout(resolve, 20));
            expect(window.isSearchBlockedByOverlay?.()).toBe(false);
            expect(document.querySelector('#help-overlay')?.contains(document.activeElement)).toBeFalsy();
            if (window.getSelection()?.isCollapsed) {
                selectProse();
                await new Promise(resolve => setTimeout(resolve, 20));
            }
            const optC2 = new KeyboardEvent('keydown', { key: 'ç', code: 'KeyC', altKey: true, bubbles: true, cancelable: true });
            document.dispatchEvent(optC2);
            expect(optC2.defaultPrevented).toBe(true);
            expect(selTools.hidden).toBe(false);
            expect(selTools.contains(document.activeElement)).toBe(true);
        } finally {
            if (origRects) Object.defineProperty(Range.prototype, 'getClientRects', origRects);
            else Reflect.deleteProperty(Range.prototype, 'getClientRects');
        }
    });

    test('W33-10: Vega and Graphviz parse diagnostic notices are excluded from Find and plain-text copy while preserving original source', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Before\n\n```vega\n{\n```\n\n```dot\nbad\n```\n\nAfter\n', {
            context: 'app',
            enableMermaid: true,
            documentId: 'doc-w33-10',
            documentGeneration: 'gen-w33-10',
            progressive: false,
        });
        expect(preview.querySelector('.vega-error')).not.toBeNull();
        expect(preview.querySelector('.graphviz-error')).not.toBeNull();

        const engine = new SearchEngine();
        expect(engine.search('Vega error', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(0);
        expect(engine.search('GraphViz error', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(0);
        expect(engine.search('Technical Details', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(0);
        expect(engine.search('Before', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(1);
        expect(engine.search('bad', { caseSensitive: false, useRegex: false, wholeWord: false })).toBe(1);
        engine.clear();

        const fullRange = document.createRange();
        fullRange.selectNodeContents(preview);
        const plain = selectedContent(preview, fullRange, 'plain') ?? '';
        expect(plain).toContain('Before');
        expect(plain).toContain('{');
        expect(plain).toContain('bad');
        expect(plain).toContain('After');
        expect(plain).not.toContain('Vega error');
        expect(plain).not.toContain('GraphViz error');
        expect(plain).not.toContain('Technical Details');
    });

    test('W33-11: reading breadcrumb preserves author-written spans sharing toolbar class names while skipping renderer-owned tools', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Q4 <span class="mermaid-tools">Revenue</span>\n', {
            context: 'app',
            documentId: 'doc-w33-11',
            documentGeneration: 'gen-w33-11',
            progressive: false,
        });
        const h1 = preview.querySelector<HTMLElement>('h1')!;
        expect(h1).not.toBeNull();
        expect(headingPath([h1], h1)).toEqual(['Q4 Revenue']);
    });
});
