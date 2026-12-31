/**
 * Isolated regression tests for Round 32 Codex Astra Max 6.3 blind audit (Web Renderer W32-01..W32-16).
 */
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { TextDecoder, TextEncoder } from 'util';
import MarkdownIt from 'markdown-it';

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
const renderMathSourcesMock = jest.fn((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
    actualMathEngine.renderMathSources(...args)
);
jest.mock('../src/math-engine', () => ({
    ...jest.requireActual('../src/math-engine'),
    renderMathSources: (...args: Parameters<typeof actualMathEngine.renderMathSources>) => renderMathSourcesMock(...args),
}));

import '../src/index';
import { detectUnresolvedPrefixContext, documentSelection, waitForSafeCommit } from '../src/follow-file';
import { installMathSyntax } from '../src/math-syntax';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { setReadingZoom } from '../src/reading-zoom';
import { createLinkFailureFeedbackControls } from '../src/error-feedback';
import { isRendererOwned } from '../src/renderer-owned';

function selectNodeText(node: Text, start = 0, end = node.data.length): void {
    const range = document.createRange();
    range.setStart(node, start);
    range.setEnd(node, end);
    const sel = window.getSelection();
    sel?.removeAllRanges();
    sel?.addRange(range);
}

describe('Round 32 Codex audit regressions (W32-01..W32-16)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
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
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
            actualMathEngine.renderMathSources(...args)
        );
        document.body.innerHTML = `
            <div id="loading-status">Loading...</div>
            <div id="reading-controls" hidden>
                <div id="reading-toolbar">
                    <div id="reading-status" hidden></div>
                    <div id="collapse-btn-container" hidden></div>
                    <div id="toc-button-container" hidden></div>
                </div>
            </div>
            <div id="search-container"></div>
            <div id="reading-layout">
                <div id="markdown-preview" class="markdown-body"></div>
                <div id="toc-container"></div>
            </div>
            <div id="link-status-bar"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-view-mode');
        document.documentElement.removeAttribute('data-document-format');
        document.documentElement.removeAttribute('data-file-backed');
        document.body.classList.remove('source-mode-active');
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
                readingToolsLayout: { postMessage: jest.fn() },
                domCommitted: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
            },
        };
        window.resetDocumentSurface();
    });

    test('W32-01: updateTheme before cancelling unpromoted Quick Look replacement B reconnects export readiness to surviving render A', async () => {
        const heldTasks: Array<() => void> = [];
        const origSetTimeout = window.setTimeout.bind(window);
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (delay === 0 && typeof fn === 'function') {
                heldTasks.push(() => (fn as (...a: unknown[]) => void)(...args));
                return heldTasks.length as unknown as ReturnType<typeof setTimeout>;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const longPara = 'B'.repeat(25_000);
        const renderA = window.renderMarkdown(`${longPara}\n\nEND_A_W32_01`, {
            context: 'quicklook',
            documentId: 'doc-w32-01',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        for (let i = 0; i < 6 && heldTasks.length === 0; i++) {
            await Promise.resolve();
        }
        expect(window.lastRenderStatus().status).toBe('pending');

        // Start same-document replacement B that holds indefinitely inside renderMathSources.
        let releaseB!: () => void;
        renderMathSourcesMock.mockImplementationOnce(
            () => new Promise(resolve => { releaseB = () => resolve({ items: [], css: '', errors: [] }); })
        );
        const renderB = window.renderMarkdown('$$HOLD_B_W32_01$$\n\nReplacement B', {
            context: 'quicklook',
            documentId: 'doc-w32-01',
            documentGeneration: 'gen-B',
        });
        for (let i = 0; i < 6 && !releaseB; i++) {
            await Promise.resolve();
        }
        expect(typeof releaseB).toBe('function');

        // Trigger theme change while B temporarily owns currentRender under A's generation, then cancel B!
        window.updateTheme('dark');
        const cancelled = window.cancelPendingRender('gen-B');
        expect(cancelled).toEqual({ cancelled: true, committed: false });

        // Let surviving render A finish cleanly -> fresh waitForExportReady & prepareExport MUST succeed BEFORE B is released!
        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            heldTasks.shift()?.();
        }
        await renderA;
        expect(window.lastRenderStatus().status).toBe('completed');
        await expect(window.waitForExportReady(200)).resolves.toBeUndefined();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');

        // Clean up held B promise.
        releaseB();
        await renderB;
    });

    test('W32-02: programmatic jump to progressive quoted heading consumes its own scroll event so initial collapse keeps target revealed', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const paragraphs = Array.from({ length: 120 }, (_, i) => `Intro paragraph ${i}`).join('\n\n');
        const doc = `${paragraphs.slice(0, 600)}\n\n> # Quoted Target\n\n${paragraphs}`;

        let currentScrollY = 0;
        Object.defineProperty(window, 'scrollY', {
            configurable: true,
            get: () => currentScrollY,
        });

        const renderPromise = window.renderMarkdown(doc, {
            context: 'app',
            documentId: 'doc-w32-02',
            progressive: true,
            collapseBlockquotes: true,
        });

        // Wait for first progressive batch containing the quoted heading to mount.
        await new Promise(resolve => setTimeout(resolve, 0));
        const heading = preview.querySelector<HTMLElement>('#quoted-target');
        expect(heading).not.toBeNull();
        heading!.getBoundingClientRect = () => ({ top: 430, bottom: 460, left: 0, right: 300, width: 300, height: 30, x: 0, y: 430, toJSON: () => ({}) } as DOMRect);
        heading!.scrollIntoView = jest.fn(() => {
            currentScrollY = 430;
        });

        expect(window.navigateDocumentPosition({ anchor: 'quoted-target' })).toBe(true);
        // Deliver the asynchronous window scroll event corresponding to the jump before final batch finishes.
        window.dispatchEvent(new Event('scroll'));

        await renderPromise;
        const quote = heading!.closest('blockquote');
        expect(quote).not.toBeNull();
        expect(quote?.getAttribute('data-flux-collapsed')).not.toBe('true');
        expect(getComputedStyle(heading!).display).not.toBe('none');
    });

    test('W32-03: repeated beforeprint followed by afterprint restores code copy toolbar and collapsed blockquote placeholder intact', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```js\nconst a = 1;\n```\n\n> Quoted line 1\n> Quoted line 2\n', {
            context: 'app',
            documentId: 'doc-w32-03',
            showCopyButtons: true,
            collapseBlockquotes: true,
        });

        const copyTools = preview.querySelector('.block-copy-tools');
        const placeholder = preview.querySelector('.blockquote-placeholder');
        expect(copyTools).not.toBeNull();
        expect(placeholder).not.toBeNull();
        expect(isRendererOwned(copyTools!, 'ui-control')).toBe(true);
        expect(isRendererOwned(placeholder!, 'blockquote-placeholder')).toBe(true);

        // Dispatch beforeprint TWICE before afterprint.
        window.dispatchEvent(new Event('beforeprint'));
        expect(copyTools!.isConnected).toBe(false);
        expect(placeholder!.isConnected).toBe(false);

        window.dispatchEvent(new Event('beforeprint'));
        expect(copyTools!.isConnected).toBe(false);
        expect(placeholder!.isConnected).toBe(false);

        window.dispatchEvent(new Event('afterprint'));
        expect(copyTools!.isConnected).toBe(true);
        expect(placeholder!.isConnected).toBe(true);
        expect(preview.querySelector('.block-copy-tools')).toBe(copyTools);
        expect(preview.querySelector('.blockquote-placeholder')).toBe(placeholder);
    });

    test('W32-04: documentSelection protects authored text matching renderer toolbar class names while excluding genuine owned toolbars', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<p class="mermaid-tools">UniqueMermaidSetup</p>\n\n```js\nconst x = 1;\n```\n', {
            context: 'quicklook',
            documentId: 'doc-w32-04',
            showCopyButtons: true,
        });

        const authoredP = preview.querySelector<HTMLElement>('p.mermaid-tools')!;
        expect(authoredP).not.toBeNull();
        const textNode = authoredP.firstChild as Text;
        selectNodeText(textNode, 0, textNode.data.length);
        expect(documentSelection(preview)).toBe(true);

        // waitForSafeCommit must stay blocked until selection is cleared (cancel via signal to verify).
        const abort = new AbortController();
        const waitPromise = waitForSafeCommit(preview, () => true, abort.signal);
        abort.abort();
        await expect(waitPromise).resolves.toBe(false);

        // Control: selecting inside a genuine renderer-owned toolbar is NOT treated as document selection.
        const ownedTools = preview.querySelector<HTMLElement>('.block-copy-tools')!;
        expect(ownedTools).not.toBeNull();
        const btnText = ownedTools.querySelector('button')!.firstChild as Text;
        selectNodeText(btnText, 0, btnText.data.length);
        expect(documentSelection(preview)).toBe(false);
    });

    test('W32-05: emphasis or code span between currency amount and link preserves clickable link destination', () => {
        const md = new MarkdownIt();
        const sources = installMathSyntax(md, 'w32-05');
        const html = md.render('Cost $5; see **updated** [docs](rates/$USD.md) and _alt_ `a+b` ![img](rates/$EUR.png).');
        expect(sources).toHaveLength(0);
        expect(html).toContain('href="rates/$USD.md"');
        expect(html).toContain('src="rates/$EUR.png"');

        // Control: genuine math `$5 + x$` and `$5 * x$` still parse as math!
        const md2 = new MarkdownIt();
        const sources2 = installMathSyntax(md2, 'w32-05-ctrl');
        md2.render('Math $5 + x$ and $5 * x$ end.');
        expect(sources2.map(s => s.payload)).toEqual(['5 + x', '5 * x']);
    });

    test('W32-06: unmatched $$ before blockquote stops before a later multiline $$ equation containing a blank line', () => {
        const md = new MarkdownIt();
        const sources = installMathSyntax(md, 'w32-06');
        const html = md.render('$$open\n\n>Quote\n\n$$\na + b\n\nc + d\n$$\n');
        expect(html).toContain('<blockquote>');
        expect(sources).toHaveLength(1);
        expect(sources[0].payload.trim()).toBe('a + b\n\nc + d');

        // Control: genuine multiline TeX inequality containing a blank line + later equation stays split into 2 equations.
        const md2 = new MarkdownIt();
        const sources2 = installMathSyntax(md2, 'w32-06-ctrl');
        md2.render('$$\na\n\n> 0\n$$\n\nLater prose\n\n$$\nb\n$$\n');
        expect(sources2).toHaveLength(2);
        expect(sources2[0].payload.trim()).toContain('> 0');
        expect(sources2[1].payload.trim()).toBe('b');
    });

    test('W32-07: large (>40 block) preview diffs suspend inline static green tint during print and restore authored backgrounds', async () => {
        const preview = document.getElementById('markdown-preview')!;
        document.documentElement.style.setProperty('--diff-add-bg', 'rgba(46, 160, 67, 0.12)');
        try {
            const added = Array.from({ length: 42 }, (_, i) =>
                i === 0 ? '<p style="background-color: yellow">Authored yellow 0</p>' : `Added paragraph ${i}`
            ).join('\n\n');
            await window.renderMarkdown(`head\n\n${added}`, {
                context: 'app',
                documentId: 'doc-w32-07',
                prevContent: 'head',
            });

            const tinted = Array.from(preview.querySelectorAll<HTMLElement>('.diff-static-tint'));
            expect(tinted.length).toBeGreaterThan(40);
            const authoredYellow = tinted[0];
            const plainAdded = tinted[1];
            expect(plainAdded.style.backgroundColor).toContain('46, 160, 67');

            // During print, inline green diff tint is stripped while authored background is restored!
            window.dispatchEvent(new Event('beforeprint'));
            expect(plainAdded.style.backgroundColor).toBe('');
            expect(authoredYellow.style.backgroundColor).toBe('yellow');

            // After print, live diff tint returns cleanly.
            window.dispatchEvent(new Event('afterprint'));
            expect(plainAdded.style.backgroundColor).toContain('46, 160, 67');
            expect(authoredYellow.style.backgroundColor).toContain('46, 160, 67');

            // If clearDiffMarks() runs during print, afterprint does NOT re-apply diff tint!
            window.dispatchEvent(new Event('beforeprint'));
            window.clearDiffMarks();
            window.dispatchEvent(new Event('afterprint'));
            expect(plainAdded.style.backgroundColor).toBe('');
            expect(authoredYellow.style.backgroundColor).toBe('yellow');
        } finally {
            document.documentElement.style.removeProperty('--diff-add-bg');
        }
    });

    test('W32-08: Finder CSS hides only shell overlay controls and never authored sections reusing shell IDs', () => {
        const css = readFileSync(resolve(__dirname, '../src/styles/finder-pane.css'), 'utf8');
        expect(css).toContain('html[data-context="finder"] > body > #reading-layout > #toc-container');
        expect(css).toContain('html[data-context="finder"] > body > #reading-controls');
        expect(css).toContain('html[data-context="finder"] > body > #search-container');
        expect(css).not.toMatch(/\[data-context="finder"\]\s+#toc-container/);
        expect(css).not.toMatch(/\[data-context="finder"\]\s+#reading-controls\b/);
    });

    test('W32-09: Follow incremental append preserves RTL direction for authored prose whose class matches a renderer toolbar', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const initial = '<p class="mermaid-tools">هذا نص عربي طويل يشرح التعليمات بالتفصيل</p>\n\no';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w32-09',
            documentGeneration: 'gen-w32-09-1',
        };
        await window.renderMarkdown(initial, baseOpts);
        expect(preview.getAttribute('dir')).toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, baseOpts);
        const originalParagraph = preview.querySelector('p.mermaid-tools');
        expect(originalParagraph).not.toBeNull();
        expect(preview.getAttribute('dir')).toBe('rtl');

        const appendResult = await window.renderMarkdown('k', {
            ...baseOpts,
            followAppendBase: initial.length,
        });
        expect(appendResult).toBeUndefined();
        expect(preview.querySelector('p.mermaid-tools')).toBe(originalParagraph);
        expect(preview.textContent).toContain('ok');
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W32-10 & WR-16: synchronous exportHTML retains CSP-allowed remote srcset candidates without leaking machine paths and rejects sole local/relative srcset', async () => {
        await window.renderMarkdown('<img alt="Cover" srcset="cover.png 1x, https://example.com/hi.png 2x">', {
            context: 'app',
            baseUrl: '/Users/secret/docs',
            documentId: 'doc-w32-10-mixed',
        });
        const mixedHtml = window.exportHTML();
        expect(mixedHtml).not.toContain('local-md://');
        expect(mixedHtml).not.toContain('/Users/secret/docs');
        expect(mixedHtml).not.toContain('cover.png');
        expect(mixedHtml).toContain('srcset="https://example.com/hi.png 2x"');

        // WR-16: Sole relative local srcset would resolve to `file:` under standalone CSP;
        // sync exportHTML rejects it and exportHTMLPackage tokenizes it for embedding.
        await window.renderMarkdown('<img alt="Cover" srcset="cover.png 1x">', {
            context: 'app',
            baseUrl: '/Users/secret/docs',
            documentId: 'doc-w32-10-sole-rel',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
        const relPkg = await window.exportHTMLPackage();
        expect(relPkg.status).toBe('ok');
        expect(relPkg.slots).toHaveLength(1);

        // Sole absolute local machine path cannot be exported safely via sync exportHTML(): reject with guidance!
        await window.renderMarkdown('<img alt="Secret" srcset="/Users/secret/docs/cover.png 1x">', {
            context: 'app',
            baseUrl: '/Users/secret/docs',
            documentId: 'doc-w32-10-abs',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
    });

    test('W32-11: failed <picture> with empty currentSrc offers Choose Image Folder for unconditional local source and document recovery for ambiguous sources', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // Case 1: Single unconditional local <source> with empty currentSrc -> Choose Image Folder…
        await window.renderMarkdown('<picture><source srcset="cover.png 1x"><img alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w32-11-local',
            documentGeneration: 'gen-w32-11-local',
        });
        const imgLocal = preview.querySelector<HTMLImageElement>('picture img')!;
        Object.defineProperty(imgLocal, 'currentSrc', { configurable: true, get: () => '' });
        imgLocal.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(imgLocal.dataset.imageProvenance).toBe('local');
        expect(imgLocal.dataset.chooseImageFolder).toBe('true');
        const localRecoverBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-recover');
        expect(localRecoverBtn?.textContent).toBe('Choose Image Folder…');

        // Case 2: Mixed media-conditional local + remote sources with empty currentSrc -> document recovery, NO folder access!
        await window.renderMarkdown('<picture><source media="(min-width: 800px)" srcset="cover.png 1x"><source srcset="https://example.com/cover.png 1x"><img alt="Mixed"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w32-11-mixed',
            documentGeneration: 'gen-w32-11-mixed',
        });
        const imgMixed = preview.querySelector<HTMLImageElement>('picture img')!;
        Object.defineProperty(imgMixed, 'currentSrc', { configurable: true, get: () => '' });
        imgMixed.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(imgMixed.dataset.chooseImageFolder).toBeUndefined();
        const mixedRecoverBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-recover');
        expect(mixedRecoverBtn?.textContent).toBe('Open in Editor');
    });

    test('W32-12: detectUnresolvedPrefixContext scans 4,000 fenced blocks in linear time', () => {
        const n = 4000;
        const blocks = Array.from({ length: n }, () => '~~~\nx\n~~~\n').join('\n');
        const text = `${blocks}\nTail`;
        const tokens = Array.from({ length: n }, (_, i) => ({
            type: 'fence',
            content: 'x\n',
            map: [i * 4, i * 4 + 3] as [number, number],
        }));
        const t0 = Date.now();
        const unresolved = detectUnresolvedPrefixContext(text, n * 4, tokens, 0);
        const elapsedMs = Date.now() - t0;
        expect(unresolved).toBe(false);
        expect(elapsedMs).toBeLessThan(150);
    });

    test('W32-13: manual feedback summary textarea defines high-contrast dark mode foreground and background', () => {
        const css = readFileSync(resolve(__dirname, '../src/styles/error-feedback.css'), 'utf8');
        expect(css).toContain('[data-theme="dark"] .error-feedback-fallback-summary');
        expect(css).toContain(':root:not([data-theme="default"]):not([data-theme="light"]) .error-feedback-fallback-summary');
        expect(css).toContain('background: #161b22;');
        expect(css).toContain('color: #f0f6fc;');
        expect(css).toContain('.error-feedback-fallback-summary:focus');
    });

    test('W32-14: mixed <pre> containing sibling text and <code class="language-dot"> keeps Copy button and copies full text', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<pre class="hljs">Before <code class="language-dot">digraph { a -> b }</code> After</pre>', {
            context: 'app',
            documentId: 'doc-w32-14',
            showCopyButtons: true,
        });
        const copyTools = preview.querySelector('.block-copy-tools');
        expect(copyTools).not.toBeNull();
        expect(preview.querySelector('pre')?.textContent).toBe('Before digraph { a -> b } After');
    });

    test('W32-15: resetDocumentSurface clears TSV status flags, view mode, format attribute, and source-mode-active class', async () => {
        const rows = Array.from({ length: 1005 }, (_, i) => `c1_${i}\tc2_${i}`).join('\n');
        // Preview TSV sets both tsvLimited (>1000 rows) and tsvTruncated (isTruncated=true); resetDocumentSurface clears both.
        await window.renderMarkdown(rows, {
            context: 'app',
            format: 'tsv',
            isTruncated: true,
            documentId: 'doc-w32-15-preview',
        });
        expect(window.lastRenderStatus().mode).toBe('preview');
        expect(window.lastRenderStatus().tsvLimited).toBe(true);
        expect(window.lastRenderStatus().tsvTruncated).toBe(true);
        window.resetDocumentSurface();
        expect(window.lastRenderStatus().tsvLimited).toBe(false);
        expect(window.lastRenderStatus().tsvTruncated).toBe(false);

        // Source TSV renders full text in <pre> (H35-08: tsvLimited=false, tsvTruncated=true) with source-mode-active.
        window.renderSource(rows, 'default', undefined, {
            context: 'app',
            format: 'tsv',
            isTruncated: true,
            documentId: 'doc-w32-15',
        });
        expect(window.lastRenderStatus().mode).toBe('source');
        expect(window.lastRenderStatus().tsvLimited).toBe(false);
        expect(window.lastRenderStatus().tsvTruncated).toBe(true);
        expect(document.body.classList.contains('source-mode-active')).toBe(true);

        window.resetDocumentSurface();
        const status = window.lastRenderStatus();
        expect(status.status).toBe('invalidated');
        expect(status.mode).toBe('preview');
        expect(status.tsvLimited).toBe(false);
        expect(status.tsvTruncated).toBe(false);
        expect(document.body.classList.contains('source-mode-active')).toBe(false);
        expect(document.documentElement.getAttribute('data-view-mode')).toBe('preview');
        expect(document.documentElement.dataset.documentFormat).toBeUndefined();
    });

    test('W32-16: partial window.webkit = {} bridge opens manual feedback fallback instead of throwing TypeError', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<img alt="Broken" src="missing.png">', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w32-16',
            documentGeneration: 'gen-w32-16',
        });

        // Partial bridge shape: webkit exists, messageHandlers is undefined!
        window.webkit = {};
        const img = preview.querySelector<HTMLImageElement>('img')!;
        expect(() => img.dispatchEvent(new Event('error'))).not.toThrow();
        await new Promise(resolve => setTimeout(resolve, 0));

        const reportBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-trigger');
        expect(reportBtn).not.toBeNull();
        expect(() => reportBtn!.click()).not.toThrow();
        expect(preview.querySelector('.error-feedback-fallback')).not.toBeNull();

        // Standalone link-failure feedback controls must also handle partial window.webkit = {},
        // absent window.webkit, and empty messageHandlers cleanly!
        for (const bridgeShape of [undefined, {}, { messageHandlers: {} }] as Array<Window['webkit']>) {
            window.webkit = bridgeShape;
            const host = document.createElement('div');
            document.body.appendChild(host);
            const standalone = createLinkFailureFeedbackControls();
            host.appendChild(standalone.controls);
            expect(() => standalone.reportButton.click()).not.toThrow();
            expect(standalone.controls.querySelector('.error-feedback-fallback')).not.toBeNull();
            standalone.dispose();
            host.remove();
        }
    });
});
