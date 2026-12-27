/**
 * Comprehensive regression tests for Codex Astra Max 6.3 Round 4 Web Renderer Audit (W01-W30).
 */

import fs from 'fs';
import path from 'path';
import { TextEncoder, TextDecoder } from 'util';

const mockMermaidInit = jest.fn();
const mockMermaidRender = jest.fn(async (id: string) => ({
    svg: `<svg data-id="${id}" viewBox="0 0 120 60"><rect width="120" height="60"/></svg>`,
}));
jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mockMermaidInit(...args),
        render: (id: string) => mockMermaidRender(id),
    },
}));

import { closeDiagramFocus } from '../src/diagram-focus';
import { selectedContent } from '../src/selection-content';
import { preprocessMermaidNewlines } from '../src/mermaid-preprocess';
import { installMermaidLayout } from '../src/mermaid-layout';
import { renderVegaDiagrams, refreshThemeDependentDiagrams } from '../src/diagram-engines';
import { prepareExport, waitForExportReady } from '../src/export-readiness';
import { captureReadingState, restoreReadingState, saveReadingState } from '../src/reading-state';
import { HelpOverlay } from '../src/help-overlay';
import { SearchEngine } from '../src/search';
import { fallbackStructuredClone } from '../src/math-compat';
import { requestDiagramAction, diagramActionResult } from '../src/diagram-actions';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { setFeedbackGeneration } from '../src/error-feedback';

function setupShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status">Loading...</div>
        <div id="reading-controls">
            <div id="reading-toolbar">
                <div id="reading-status"></div>
                <div id="collapse-btn-container"></div>
                <div id="toc-button-container"></div>
            </div>
        </div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="toc-container"></div>
        </div>
        <div id="link-status-bar"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-line-numbers');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('dir');
    document.documentElement.removeAttribute('lang');
}

describe('Codex Round 4 Web Renderer Regressions (W01-W30)', () => {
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
        setupShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
            },
        };
        await import('../src/index');
    });

    beforeEach(() => {
        closeDiagramFocus();
        window.hideHelp?.();
        window.hideSearch?.();
        setupShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
            },
        };
    });

    test('W01: headings matching shell IDs get prefixed safe IDs, shell CSS is scoped, and reading-state saves keep working', async () => {
        const journey = jest.fn();
        window.webkit!.messageHandlers!.readingJourney = { postMessage: journey };

        for (const showLineNumbers of [false, true]) {
            journey.mockClear();
            await window.renderMarkdown(
                '# Diagram Focus\n\n# Search Container\n\n# Toc Container\n\n# Help Overlay\n\nHello world',
                { context: 'app', documentId: 'doc-w01', showLineNumbers }
            );
            const preview = document.getElementById('markdown-preview')!;
            const headings = Array.from(preview.querySelectorAll('h1'));
            expect(headings.map(h => h.id)).toEqual([
                'heading-diagram-focus',
                'heading-search-container',
                'heading-toc-container',
                'heading-help-overlay',
            ]);
            expect(headings[0].getAttribute('data-heading-slug')).toBe('diagram-focus');
            // Even with raw author HTML `<div id="diagram-focus">`, saveReadingState still posts.
            const rawColliding = document.createElement('div');
            rawColliding.id = 'diagram-focus';
            preview.appendChild(rawColliding);
            journey.mockClear();
            saveReadingState();
            expect(journey).toHaveBeenCalledWith(expect.objectContaining({ action: 'save' }));
            expect(window.navigateDocumentPosition({ anchor: 'diagram-focus' })).toBe(true);
        }

        // Verify production CSS scopes shell selectors so raw author IDs inside preview cannot match modal rules.
        const rwCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/reading-workflow.css'), 'utf8');
        const searchCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/search.css'), 'utf8');
        const helpCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/help-overlay.css'), 'utf8');
        const tocCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/table-of-contents.css'), 'utf8');
        expect(rwCss).toContain('body > section#diagram-focus[role="dialog"]');
        expect(rwCss).not.toMatch(/(^|\n)#diagram-focus\s*\{/);
        expect(searchCss).toContain('body > #search-container');
        expect(searchCss).not.toMatch(/(^|\n)#search-container\s*\{/);
        expect(helpCss).toContain('body > div#help-overlay[role="dialog"]');
        expect(helpCss).not.toMatch(/(^|\n)#help-overlay\s*\{/);
        expect(tocCss).toContain('#reading-layout > #toc-container');
    });

    test('W02: hovering a link never overwrites a heading titled Link Status Bar or raw #link-status-bar inside preview', async () => {
        await window.renderMarkdown(
            '# Link Status Bar\n\n<h2 id="link-status-bar">Raw Heading</h2>\n\n[Docs](https://example.invalid/docs)',
            { context: 'app' }
        );
        const preview = document.getElementById('markdown-preview')!;
        const h1 = preview.querySelector('h1')!;
        const rawH2 = preview.querySelector('h2')!;
        const link = preview.querySelector('a')!;
        const realBar = document.querySelector<HTMLElement>('body > #link-status-bar')!;

        link.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        expect(h1.textContent).toBe('Link Status Bar');
        expect(rawH2.textContent).toBe('Raw Heading');
        expect(realBar.textContent).toContain('https://example.invalid/docs');

        link.dispatchEvent(new MouseEvent('mouseout', { bubbles: true }));
        expect(h1.textContent).toBe('Link Status Bar');
        expect(rawH2.textContent).toBe('Raw Heading');

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        const parsed = new DOMParser().parseFromString(pkg.html, 'text/html');
        expect(parsed.querySelector('h1')?.textContent).toBe('Link Status Bar');
        expect(parsed.querySelector('h2')?.textContent).toBe('Raw Heading');
    });

    test('W03: DOMPurify-clobbering heading slugs (# Title, # Body, # Name) survive sanitization, navigation, Source view, and HTML export', async () => {
        const md = '# Title\n\n# Body\n\n# Name\n\n# Heading Title\n\n## Hello\n\n[Go Title](#title) [Go HT](#heading-title)';
        await window.renderMarkdown(md, { context: 'app' });

        const preview = document.getElementById('markdown-preview')!;
        const headings = Array.from(preview.querySelectorAll('h1, h2'));
        expect(headings.map(h => h.id)).toEqual([
            'heading-title',
            'heading-body',
            'heading-name',
            'heading-title-2',
            'hello',
        ]);

        // Every slug navigates successfully without disabling DOMPurify.
        expect(window.navigateDocumentPosition({ anchor: 'title' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'body' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'name' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'heading-title' })).toBe(true);
        expect(window.navigateDocumentPosition({ anchor: 'hello' })).toBe(true);

        // Exported HTML rewrites internal fragment links to the safe prefixed DOM IDs.
        const exported = window.exportHTML();
        const doc = new DOMParser().parseFromString(exported, 'text/html');
        const links = Array.from(doc.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links.find(a => a.textContent === 'Go Title')?.getAttribute('href')).toBe('#heading-title');
        expect(links.find(a => a.textContent === 'Go HT')?.getAttribute('href')).toBe('#heading-title-2');
        expect(doc.getElementById('heading-title')?.textContent).toBe('Title');
        expect(doc.getElementById('heading-title-2')?.textContent).toBe('Heading Title');

        // Source View maps headings identically with safe IDs + data-heading-slug.
        window.renderSource(md, 'light', '', { context: 'app' });
        const titleRow = preview.querySelector<HTMLElement>('[data-heading-slug="title"]');
        expect(titleRow?.id).toBe('heading-title');
        expect(window.navigateDocumentPosition({ anchor: 'title' })).toBe(true);
    });

    test('W04: Copy as Markdown excludes unselected sibling HTML blocks and sibling comments', async () => {
        await window.renderMarkdown('<p>Alpha</p>\n<p>Beta</p>', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const firstP = preview.querySelectorAll('p')[0];
        const range = document.createRange();
        range.selectNodeContents(firstP);
        expect(selectedContent(preview, range, 'markdown')).toBe('Alpha');

        await window.renderMarkdown('<p>Alpha</p><!-- secret comment -->', { context: 'app' });
        const pWithComment = preview.querySelector('p')!;
        const range2 = document.createRange();
        range2.selectNodeContents(pWithComment);
        const copied = selectedContent(preview, range2, 'markdown');
        expect(copied).toBe('Alpha');
        expect(copied).not.toContain('secret comment');
    });

    test('W05: CR-only line endings map per line for partial and full Copy as Markdown selections', async () => {
        await window.renderMarkdown('Alpha\r\r**Beta**\r\rLast', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const paragraphs = Array.from(preview.querySelectorAll('p'));
        expect(paragraphs).toHaveLength(3);

        const r1 = document.createRange();
        r1.selectNodeContents(paragraphs[0]);
        expect(selectedContent(preview, r1, 'markdown')).toBe('Alpha');

        const r2 = document.createRange();
        r2.selectNodeContents(paragraphs[1]);
        expect(selectedContent(preview, r2, 'markdown')).toBe('**Beta**');

        const rAll = document.createRange();
        rAll.selectNodeContents(preview);
        expect(selectedContent(preview, rAll, 'markdown')).toBe('Alpha\n\n**Beta**\n\nLast');
    });

    test('W06: same-view refresh with inserted paragraphs above prefers matching fingerprint over shifted source line', async () => {
        const original = Array.from({ length: 30 }, (_, i) => `Unlabelled paragraph number ${i + 1}.`).join('\n\n');
        await window.renderMarkdown(original, { context: 'app', documentId: 'doc-w06' });
        const preview = document.getElementById('markdown-preview')!;
        const blocks1 = Array.from(preview.children) as HTMLElement[];
        blocks1.forEach((el, idx) => {
            el.getBoundingClientRect = () => new DOMRect(0, (idx - 14) * 40 + 90, 600, 30);
        });
        const captured = captureReadingState();
        expect(captured.id).toBe('');
        expect(captured.mode).toBe('preview');
        expect(captured.sourceLine).toBeGreaterThan(20);

        // Insert a brand-new paragraph at the top and re-render in the same preview mode.
        const updated = 'Inserted leading paragraph.\n\n' + original;
        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        await window.renderMarkdown(updated, { context: 'app', documentId: 'doc-w06' });
        const blocks2 = Array.from(preview.children) as HTMLElement[];
        blocks2.forEach((el, idx) => {
            el.getBoundingClientRect = () => new DOMRect(0, idx * 40, 600, 30);
        });
        const para15 = blocks2.find(el => el.textContent === 'Unlabelled paragraph number 15.')!;
        scrollBySpy.mockClear();
        restoreReadingState(captured);
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({
            top: para15.getBoundingClientRect().top - captured.top,
        }));
    });

    test('W07: restoring reading state reveals collapsed blockquote targets and skips author-hidden blocks', async () => {
        const md = '# Top\n\n> ## Detail\n> Quoted body\n\nTail paragraph';
        window.renderSource(md, 'light', '', { context: 'app', documentId: 'doc-w07' });
        const preview = document.getElementById('markdown-preview')!;
        const rows = Array.from(preview.querySelectorAll<HTMLElement>('.source-diff-line'));
        const detailIdx = rows.findIndex(r => r.id === 'detail');
        expect(detailIdx).toBeGreaterThan(0);
        rows.forEach((r, idx) => {
            r.getBoundingClientRect = () => new DOMRect(0, (idx - detailIdx) * 20 + 90, 600, 18);
        });
        const sourceSnap = captureReadingState();
        expect(sourceSnap.id).toBe('detail');

        // Switch to Preview with collapseBlockquotes: true -> mode-switch restoration itself
        // reveals the collapsed quote enclosing `Detail` (W07).
        await window.renderMarkdown(md, { context: 'app', documentId: 'doc-w07', collapseBlockquotes: true });
        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        expect(quote.style.display).not.toBe('none');

        // Also verify explicit restoreReadingState reveals a newly collapsed quote.
        const collapseBtn = document.querySelector<HTMLButtonElement>('#collapse-btn-container button')!;
        collapseBtn.click();
        expect(quote.style.display).toBe('none');
        restoreReadingState(sourceSnap);
        expect(quote.style.display).not.toBe('none');

        // Author-hidden target falls back to nearest visible block.
        const hiddenP = document.createElement('p');
        hiddenP.id = 'author-secret';
        hiddenP.style.display = 'none';
        hiddenP.getBoundingClientRect = () => new DOMRect(0, 0, 0, 0);
        hiddenP.getClientRects = () => [] as unknown as DOMRectList;
        preview.appendChild(hiddenP);
        preview.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
        const tailP = Array.from(preview.querySelectorAll('p')).find(p => p.textContent === 'Tail paragraph')!;
        tailP.getBoundingClientRect = () => new DOMRect(0, 420, 600, 24);
        tailP.getClientRects = () => [new DOMRect(0, 420, 600, 24)] as unknown as DOMRectList;
        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        restoreReadingState({ id: 'author-secret', hash: '', index: 10, top: 100, scrollY: 0, zoom: 1, mode: 'preview' });
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 320 }));
    });

    test('W08: superseded Quick Look render aborts synchronously after selection wait instead of overwriting renderSource', async () => {
        const opts = { context: 'quicklook' as const, documentGeneration: 'a' };
        await window.renderMarkdown('start', opts);

        // 1. One-microtask interleaving: renderMarkdown yields in waitForSafeCommit, renderSource supersedes it.
        const stalePromise = window.renderMarkdown('old stale', opts);
        await Promise.resolve();
        window.renderSource('new source', 'dark', undefined, { context: 'quicklook', documentGeneration: 'b' });
        await stalePromise;

        const preview = document.getElementById('markdown-preview')!;
        expect(preview.classList.contains('source-mode')).toBe(true);
        expect(preview.textContent).toContain('new source');
        expect(preview.textContent).not.toContain('old stale');
        expect(document.documentElement.getAttribute('data-theme')).toBe('dark');

        // 2. Zero-yield interleaving: renderSource runs immediately after starting renderMarkdown.
        await window.renderMarkdown('start2', opts);
        const stalePromise2 = window.renderMarkdown('old stale 2', opts);
        window.renderSource('new source 2', 'dark', undefined, { context: 'quicklook', documentGeneration: 'c' });
        await stalePromise2;
        expect(preview.classList.contains('source-mode')).toBe(true);
        expect(preview.textContent).toContain('new source 2');
        expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
    });

    test('W09: updateTheme during initial Quick Look selection wait is preserved when selection clears', async () => {
        const opts = { context: 'quicklook' as const, documentGeneration: 'sel-w09', theme: 'light' };
        await window.renderMarkdown('Selectable paragraph', opts);
        const preview = document.getElementById('markdown-preview')!;
        const p = preview.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const refreshPromise = window.renderMarkdown('Updated paragraph', opts);
        await new Promise(r => setTimeout(r, 20));
        window.updateTheme('dark');
        sel.removeAllRanges();
        await refreshPromise;

        expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
        expect(preview.textContent).toContain('Updated paragraph');
    });

    test('W10: returning to initial theme mid-refresh stages SVGs atomically so diagrams never end up mixed-theme', async () => {
        const vegaMod = await import('vega');
        const parseMock = vegaMod.parse as unknown as jest.Mock;
        const viewMock = vegaMod.View as unknown as jest.Mock;
        const origParseImpl = parseMock.getMockImplementation();
        const origViewImpl = viewMock.getMockImplementation();
        let darkCallIndex = 0;
        let resolveFirstDark!: () => void;
        let resolveSecondDark!: () => void;
        let secondDarkStarted!: () => void;
        const firstDarkGate = new Promise<void>(r => { resolveFirstDark = r; });
        const secondDarkGate = new Promise<void>(r => { resolveSecondDark = r; });
        const secondDarkStartedPromise = new Promise<void>(r => { secondDarkStarted = r; });
        parseMock.mockImplementation((spec: unknown) => spec);
        viewMock.mockImplementation((runtime: { config?: { background?: string } }) => {
            const bg = runtime?.config?.background || '#ffffff';
            return {
                toSVG: async () => {
                    if (bg === '#0d1117') {
                        darkCallIndex++;
                        if (darkCallIndex === 1) {
                            await firstDarkGate;
                        } else if (darkCallIndex === 2) {
                            secondDarkStarted();
                            await secondDarkGate;
                        }
                    }
                    return `<svg viewBox="0 0 20 20"><rect fill="${bg}" width="20" height="20"/></svg>`;
                },
                finalize: () => {},
            };
        });

        try {
            await window.renderMarkdown(
                '```vega\n{"width":20,"height":20,"marks":[]}\n```\n\n```vega\n{"width":20,"height":20,"marks":[]}\n```',
                { context: 'app', theme: 'light' }
            );
            window.updateTheme('dark');
            // Let dark chart #1 resolve completely while dark chart #2 is still suspended (W10-26).
            resolveFirstDark();
            await secondDarkStartedPromise;
            // Mid-refresh assertion: chart #1 has resolved dark, chart #2 is pending -> BOTH live SVGs MUST still be light!
            const midRects = Array.from(document.querySelectorAll('#markdown-preview .vega-diagram rect'));
            expect(midRects.map(r => r.getAttribute('fill'))).toEqual(['#ffffff', '#ffffff']);

            // Switch back to light before dark chart #2 resolves, then release stale dark chart #2.
            window.updateTheme('light');
            resolveSecondDark();
            await window.waitForExportReady(2000);

            const rects = Array.from(document.querySelectorAll('#markdown-preview .vega-diagram rect'));
            expect(rects).toHaveLength(2);
            expect(rects.map(r => r.getAttribute('fill'))).toEqual(['#ffffff', '#ffffff']);
        } finally {
            resolveFirstDark();
            resolveSecondDark();
            if (origParseImpl) parseMock.mockImplementation(origParseImpl);
            else parseMock.mockReturnValue({});
            if (origViewImpl) viewMock.mockImplementation(origViewImpl);
            else viewMock.mockReset();
        }
    });

    test('W11: a hung theme refresh from document A cannot time out export readiness on document B', async () => {
        const vegaMod = await import('vega');
        const viewMock = vegaMod.View as unknown as jest.Mock;
        const origViewImpl = viewMock.getMockImplementation();
        let releaseHung: (() => void) | null = null;
        let hangNext = false;
        viewMock.mockImplementation(() => ({
            toSVG: async () => {
                if (hangNext) {
                    hangNext = false;
                    await new Promise<void>(resolve => { releaseHung = resolve; });
                }
                return '<svg viewBox="0 0 20 20"><rect width="20" height="20"/></svg>';
            },
            finalize: () => {},
        }));

        try {
            await window.renderMarkdown('```vega\n{"width":20,"height":20,"marks":[]}\n```', {
                context: 'app',
                documentGeneration: 'doc-A',
            });
            hangNext = true;
            window.updateTheme('dark');
            await new Promise(r => setTimeout(r, 10));
            expect(releaseHung).not.toBeNull();

            await window.renderMarkdown('# B', { context: 'app', documentGeneration: 'doc-B' });
            await expect(window.waitForExportReady(100)).resolves.toBeUndefined();
        } finally {
            (releaseHung as (() => void) | null)?.();
            if (origViewImpl) viewMock.mockImplementation(origViewImpl);
            else viewMock.mockReset();
        }
    });

    test('W12 & W13: Vega-Lite compiler default background still receives dark mode while explicit author bg and guide styles are respected', async () => {
        const vegaMod = await import('vega');
        const vlMod = await import('vega-lite');
        const compileMock = vlMod.compile as unknown as jest.Mock;
        const parseMock = vegaMod.parse as unknown as jest.Mock;
        const origCompileImpl = compileMock.getMockImplementation();
        const origParseImpl = parseMock.getMockImplementation();
        compileMock.mockImplementation((raw: unknown) => ({
            // Mirror real Vega-Lite compiler injecting top-level background: "white" when omitted.
            spec: { background: 'white', ...(raw as Record<string, unknown>) },
        }));
        parseMock.mockClear();

        try {
            const preview = document.getElementById('markdown-preview')!;
            // 1. Omitted author background in vega-lite -> dark mode overrides compiler default "white".
            preview.innerHTML = `<pre class="hljs"><code class="language-vega-lite">{"mark":"bar","data":{"values":[{"x":"a","y":3}]}}</code></pre>`;
            await renderVegaDiagrams([preview], 'dark', () => true, () => {});
            const darkSpec = parseMock.mock.calls[0][0] as { background?: string; config?: Record<string, unknown> };
            expect(darkSpec.background).toBe('#0d1117');
            expect(darkSpec.config?.background).toBe('#0d1117');

            // 2. Explicit author background: "white" in vega-lite -> preserved intact.
            parseMock.mockClear();
            preview.innerHTML = `<pre class="hljs"><code class="language-vega-lite">{"background":"white","mark":"bar"}</code></pre>`;
            await renderVegaDiagrams([preview], 'dark', () => true, () => {});
            const explicitWhiteSpec = parseMock.mock.calls[0][0] as { background?: string; config?: { axis?: unknown } };
            expect(explicitWhiteSpec.background).toBe('white');
            expect(explicitWhiteSpec.config?.axis).toBeUndefined();

            // 3. W13: Author config.style['guide-label' | 'guide-title'] is NOT overridden by axis.labelColor/titleColor.
            parseMock.mockClear();
            preview.innerHTML = `<pre class="hljs"><code class="language-vega">{"config":{"style":{"guide-label":{"fill":"#ffc0cb"},"guide-title":{"fill":"#fbfbfb"}}},"marks":[]}</code></pre>`;
            await renderVegaDiagrams([preview], 'dark', () => true, () => {});
            const styledSpec = parseMock.mock.calls[0][0] as {
                config: {
                    axis?: Record<string, unknown>;
                    legend?: Record<string, unknown>;
                    style?: Record<string, { fill?: string }>;
                };
            };
            expect(styledSpec.config.style?.['guide-label']?.fill).toBe('#ffc0cb');
            expect(styledSpec.config.style?.['guide-title']?.fill).toBe('#fbfbfb');
            expect(styledSpec.config.axis?.labelColor).toBeUndefined();
            expect(styledSpec.config.axis?.titleColor).toBeUndefined();
            expect(styledSpec.config.legend?.labelColor).toBeUndefined();
            expect(styledSpec.config.legend?.titleColor).toBeUndefined();
        } finally {
            if (origCompileImpl) compileMock.mockImplementation(origCompileImpl);
            else compileMock.mockReturnValue({ spec: { $schema: 'https://vega.github.io/schema/vega/v5.json', marks: [] } });
            if (origParseImpl) parseMock.mockImplementation(origParseImpl);
            else parseMock.mockReturnValue({});
        }
    });

    test('W14 & W15: corrupt inline and diagram-generated SVG data: images fail prepareExport immediately and mark error classes', async () => {
        const origDecode = Image.prototype.decode;
        Image.prototype.decode = function () {
            if (this.src.includes('YnJva2Vu')) return Promise.reject(new Error('corrupt'));
            return Promise.resolve();
        };
        const vegaMod = await import('vega');
        const viewMock = vegaMod.View as unknown as jest.Mock;
        const origViewImpl = viewMock.getMockImplementation();
        viewMock.mockImplementation(() => ({
            toSVG: async () => '<svg width="30" height="20"><image href="data:image/png;base64,YnJva2Vu" width="30" height="20"/></svg>',
            finalize: () => {},
        }));

        try {
            // W14: Inline SVG with corrupt data: image fails prepareExport() immediately.
            await window.renderMarkdown(
                '<svg width="40" height="40"><image href="data:image/png;base64,YnJva2Vu" width="30" height="30"/></svg>',
                { context: 'app', documentGeneration: 'gen-w14-bad' }
            );
            expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'embedded', canChooseImageFolder: false });
            expect(document.querySelector('#markdown-preview svg')?.classList.contains('svg-image-load-failed')).toBe(true);

            // Valid data: image reports ready.
            await window.renderMarkdown(
                '<svg width="40" height="40"><image href="data:image/png;base64,iVBORw0KGgo=" width="30" height="30"/></svg>',
                { context: 'app', documentGeneration: 'gen-w14-ok' }
            );
            expect(await window.prepareExport()).toEqual({ status: 'ready' });

            // W15: Vega diagram generating an SVG <image> with corrupt data: URI fails prepareExport().
            await window.renderMarkdown('```vega\n{"width":30,"height":20,"marks":[]}\n```', {
                context: 'app',
                documentGeneration: 'gen-w15',
            });
            expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'embedded', canChooseImageFolder: false });
            expect(document.querySelector('#markdown-preview .vega-diagram svg')?.classList.contains('svg-image-load-failed')).toBe(true);
        } finally {
            if (origViewImpl) viewMock.mockImplementation(origViewImpl);
            else viewMock.mockReset();
            if (origDecode) Image.prototype.decode = origDecode;
            else Reflect.deleteProperty(Image.prototype, 'decode');
        }
    });

    test('W16: absolute local SVG <image href> and <image xlink:href> offer Choose Image Folder recovery while remote does not', async () => {
        await window.renderMarkdown(
            '<svg id="s1"><image href="/Pictures/a.png"/></svg>\n\n' +
            '<svg id="s2"><image xlink:href="/Pictures/b.png"/></svg>\n\n' +
            '<svg id="s3"><image href="https://example.invalid/c.png"/></svg>',
            { context: 'app', baseUrl: '/docs', canChooseImageFolder: true, documentGeneration: 'gen-w16' }
        );
        const s1 = document.getElementById('s1')!;
        const s2 = document.getElementById('s2')!;
        const s3 = document.getElementById('s3')!;
        s1.querySelector('image')!.dispatchEvent(new Event('error'));
        s2.querySelector('image')!.dispatchEvent(new Event('error'));
        s3.querySelector('image')!.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));

        expect(s1.getAttribute('data-choose-image-folder')).toBe('true');
        expect(s1.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.dataset.recoveryMode).toBe('native');
        expect(s2.getAttribute('data-choose-image-folder')).toBe('true');
        expect(s2.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.dataset.recoveryMode).toBe('native');
        expect(s3.getAttribute('data-choose-image-folder')).toBeNull();
        const s3Recover = s3.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(s3Recover).not.toBeNull();
        expect(s3Recover?.dataset.recoveryMode).toBe('retry-remote');
        expect(s3Recover?.textContent).toBe('Try Again');
    });

    test('W17: Mermaid diagram inside a collapsed blockquote exports with intrinsic width instead of 1px', async () => {
        await window.renderMarkdown('> ```mermaid\n> graph TD; A-->B\n> ```', {
            context: 'app',
            collapseBlockquotes: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        const dispose = installMermaidLayout(preview);
        try {
            const exported = window.exportHTML();
            const doc = new DOMParser().parseFromString(exported, 'text/html');
            const svg = doc.querySelector<SVGSVGElement>('.mermaid svg')!;
            expect(svg).not.toBeNull();
            expect(parseFloat(svg.style.width)).toBe(120);
            expect(svg.style.maxWidth).toBe('100%');
        } finally {
            dispose();
        }
    });

    test('W18: preprocessMermaidNewlines preserves TeX commands starting with \\n inside $$...$$ while converting literal \\n outside', () => {
        const nabla = 'graph TD; A["$$\\nabla x$$"]-->B';
        expect(preprocessMermaidNewlines(nabla)).toBe(nabla);
        expect(preprocessMermaidNewlines('graph TD; A["$$\\nu + x \\neq y$$"]-->B')).toBe('graph TD; A["$$\\nu + x \\neq y$$"]-->B');
        expect(preprocessMermaidNewlines('graph TD; A["first\\n$$\\nabla x$$\\nlast"]-->B')).toBe('graph TD; A["first<br/>$$\\nabla x$$<br/>last"]-->B');
    });

    test('W19 & W23: TSV Source export preserves leading newline after HTML parse and excludes live search highlights from notices', async () => {
        const rawTsv = '\na\tb\n';
        window.renderSource(rawTsv, 'light', '', {
            context: 'app',
            format: 'tsv',
            isTruncated: true,
        });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        input.value = 'Preview';
        input.dispatchEvent(new Event('input', { bubbles: true }));

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        const doc = new DOMParser().parseFromString(pkg.html, 'text/html');
        expect(doc.querySelector('pre')?.textContent).toBe(rawTsv);
        const notice = doc.querySelector('.tsv-truncated');
        expect(notice).not.toBeNull();
        expect(notice!.querySelector('.search-highlight')).toBeNull();
    });

    test('W20: print.css binds Source print layout font size to --print-font-size and scales row number gutter with em', () => {
        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        expect(printCss).toMatch(/\.source-print-wrap[\s\S]*?font-size:\s*var\(--print-font-size,\s*12px\)\s*!important/);
        expect(printCss).toMatch(/\.source-print-num[\s\S]*?width:\s*3\.5em/);
    });

    test('W21: a late afterprint callback from Source A cannot overwrite Preview B', async () => {
        window.renderSource('Source A line', 'light', '', { context: 'app', documentGeneration: 'gen-A' });
        window.dispatchEvent(new Event('beforeprint'));
        await window.renderMarkdown('# Preview B', { context: 'app', documentGeneration: 'gen-B' });
        window.dispatchEvent(new Event('afterprint'));

        const preview = document.getElementById('markdown-preview')!;
        expect(preview.classList.contains('source-mode')).toBe(false);
        expect(preview.querySelector('h1')?.textContent).toBe('Preview B');
        expect(preview.textContent).not.toContain('Source A line');
    });

    test('W22: outer SVG reconciles Choose Image Folder button dynamically across multiple nested image failures without re-recording', async () => {
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };
        await window.renderMarkdown(
            '<svg id="multi"><image id="remote" href="https://example.invalid/a.png"/><image id="local" href="pic.png"/></svg>',
            { context: 'app', baseUrl: '/docs', canChooseImageFolder: true, documentGeneration: 'gen-w22' }
        );
        const outer = document.getElementById('multi')!;
        const remote = document.getElementById('remote')!;
        const local = document.getElementById('local')!;

        // 1. Remote fails first -> Retry Image recovery (no folder choice) and single record.
        remote.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        expect(outer.getAttribute('data-choose-image-folder')).toBeNull();
        expect(outer.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.dataset.recoveryMode).toBe('retry-remote');
        const recordCountAfterFirst = feedback.mock.calls.filter(c => c[0]?.action === 'record').length;
        expect(recordCountAfterFirst).toBe(1);

        // 2. Local fails second -> switches to Choose Image Folder AND binds native recoveryAction
        // so activating the promoted button posts `recoveryAction: "chooseImageFolder"` (WR-05).
        local.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        expect(outer.getAttribute('data-choose-image-folder')).toBe('true');
        const promotedBtn = outer.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        expect(promotedBtn.dataset.recoveryMode).toBe('native');
        expect(outer.closest('.error-feedback-region')?.querySelectorAll('.error-feedback-controls')).toHaveLength(1);
        promotedBtn.click();
        const recoverCalls = feedback.mock.calls.filter(c => c[0]?.action === 'recover');
        expect(recoverCalls).toHaveLength(1);
        expect(recoverCalls[0][0]).toEqual(expect.objectContaining({
            action: 'recover',
            kind: 'images',
            recoveryAction: 'chooseImageFolder',
        }));

        // 3. Local recovers while remote still failed -> reverts to remote retry without duplicate record, Feedback stays.
        const recordsBeforeRevert = feedback.mock.calls.filter(c => c[0]?.action === 'record').length;
        local.dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 10));
        expect(outer.getAttribute('data-choose-image-folder')).toBeNull();
        expect(outer.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.dataset.recoveryMode).toBe('retry-remote');
        expect(outer.closest('.error-feedback-region')?.querySelector('[data-feedback-action="inspect"]')).not.toBeNull();
        expect(feedback.mock.calls.filter(c => c[0]?.action === 'record').length).toBe(recordsBeforeRevert);
    });

    test('W24: pressing Escape in Help closes only Help and preserves background search query and match counter', async () => {
        await window.renderMarkdown('alpha one\n\nalpha two\n\nalpha three', { context: 'app' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container button[aria-label="Next match"]')!;
        input.value = 'alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        nextBtn.click();
        expect(counter.textContent).toBe('2/3');

        window.showHelp();
        const closeBtn = document.getElementById('help-overlay-close')!;
        closeBtn.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));

        expect(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible')).toBe(false);
        expect(document.getElementById('search-container')?.style.display).toBe('flex');
        expect(input.value).toBe('alpha');
        expect(counter.textContent).toBe('2/3');
    });

    test('W25: ReadingStatus and TOC omit collapsed/hidden headings and invisible parents from breadcrumbs', async () => {
        await window.renderMarkdown('> ## Inside\n> quote\n\nBody', {
            context: 'app',
            collapseBlockquotes: true,
        });
        const status = document.getElementById('reading-status')!;
        expect(status.querySelector('.reading-current')?.textContent).toBe('');
        expect(document.querySelector('#toc-container .toc-link.active')).toBeNull();

        // Expanding the quote reveals the heading and updates breadcrumb.
        const placeholder = document.querySelector<HTMLButtonElement>('#markdown-preview .blockquote-placeholder')!;
        placeholder.click();
        expect(status.querySelector('.reading-current')?.textContent).toBe('Inside');

        // Hidden parent heading must not appear in a visible child heading's breadcrumb.
        await window.renderMarkdown('> # Secret Parent\n> hidden\n\n## Visible Child\n\nText', {
            context: 'app',
            collapseBlockquotes: true,
        });
        expect(status.querySelector('.reading-current')?.textContent).toBe('Visible Child');
        expect(status.querySelector('.reading-parent')?.textContent).toBe('');
    });

    test('W26: Help overlay preserves literal </> Source button symbol in all six locales', () => {
        const help = new HelpOverlay();
        try {
            for (const lang of ['en', 'zh', 'de', 'fr', 'es', 'ar']) {
                window.__fluxLang = lang;
                help.show();
                help.refreshLanguage();
                const labels = Array.from(document.querySelectorAll('#help-overlay .help-label')).map(el => el.textContent || '');
                expect(labels.some(text => text.includes('</>'))).toBe(true);
                help.hide();
            }
        } finally {
            help.dispose();
            window.__fluxLang = 'en';
        }
    });

    test('W27: late cancellation of an older diagram copy does not overwrite newer Copied HUD status', () => {
        const diagramBridge = jest.fn();
        window.webkit!.messageHandlers!.diagramAction = { postMessage: diagramBridge };
        setFeedbackGeneration('gen-w27');

        const makeHost = () => {
            const host = document.createElement('div');
            host.className = 'mermaid';
            const viewport = document.createElement('div');
            viewport.className = 'mermaid-viewport';
            const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
            svg.setAttribute('viewBox', '0 0 20 20');
            viewport.appendChild(svg);
            host.appendChild(viewport);
            const controls = createDiagramZoomControls('mermaid-tools', () => {});
            host.prepend(controls.element);
            registerDiagramZoom(host, controls);
            return host;
        };
        const host1 = makeHost();
        const host2 = makeHost();
        document.getElementById('markdown-preview')!.append(host1, host2);

        requestDiagramAction(host1, 'copy');
        requestDiagramAction(host2, 'copy');
        expect(diagramBridge).toHaveBeenCalledTimes(2);
        const id1 = diagramBridge.mock.calls[0][0].id as string;
        const id2 = diagramBridge.mock.calls[1][0].id as string;

        diagramActionResult(id2, 'gen-w27', 'copied');
        const hud = document.querySelector<HTMLElement>('body > #zoom-feedback')!;
        expect(hud.textContent).toBe('Copied');

        // Stale cancellation for older request 1 must NOT overwrite Copied.
        diagramActionResult(id1, 'gen-w27', 'cancelled');
        expect(hud.textContent).toBe('Copied');

        // Latest request cancellation still shows Cancelled.
        requestDiagramAction(host1, 'copy');
        const id3 = diagramBridge.mock.calls[2][0].id as string;
        diagramActionResult(id3, 'gen-w27', 'cancelled');
        expect(hud.textContent).toBe('Cancelled');
    });

    test('W28: fallbackStructuredClone matches native structuredClone for sparse arrays with extra properties and RegExp lastIndex', () => {
        const arr: Array<unknown> & { extra?: { name: string } } = new Array(3);
        arr[1] = 'mid';
        arr.extra = { name: 'sample' };
        const re = /abc/g;
        re.lastIndex = 2;

        const clonedArr = fallbackStructuredClone(arr);
        expect(clonedArr.length).toBe(3);
        expect(0 in clonedArr).toBe(false);
        expect(clonedArr[1]).toBe('mid');
        expect(2 in clonedArr).toBe(false);
        expect(clonedArr.extra).toEqual({ name: 'sample' });
        expect(clonedArr.extra).not.toBe(arr.extra);

        const clonedRe = fallbackStructuredClone(re);
        expect(clonedRe.source).toBe('abc');
        expect(clonedRe.flags).toBe('g');
        expect(clonedRe.lastIndex).toBe(0);
    });

    test('W29: enabling showCopyButtons preserves exact Markdown paragraph spacing on Select All copy', async () => {
        const doc = 'A\n\n\n\n~~~ts\nlet v=1\n~~~\n\n\n\nB';
        const preview = document.getElementById('markdown-preview')!;

        await window.renderMarkdown(doc, { context: 'app', showCopyButtons: false });
        const rOff = document.createRange();
        rOff.selectNodeContents(preview);
        const copiedOff = selectedContent(preview, rOff, 'markdown');

        await window.renderMarkdown(doc, { context: 'app', showCopyButtons: true });
        expect(preview.querySelector('.block-copy-host')).not.toBeNull();
        const rOn = document.createRange();
        rOn.selectNodeContents(preview);
        const copiedOn = selectedContent(preview, rOn, 'markdown');

        expect(copiedOff).toBe(doc);
        expect(copiedOn).toBe(copiedOff);
    });

    test('W30: SearchEngine ignores invisible SVG <defs> / <symbol> / <title> text while matching painted SVG <text>', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<svg><defs><text>DraftLabel</text></defs><symbol><text>SymbolLabel</text></symbol><text y="20">VisibleLabel</text></svg>';
        const engine = new SearchEngine();
        expect(engine.search('DraftLabel', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        expect(engine.search('SymbolLabel', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        expect(engine.search('VisibleLabel', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        engine.clear();
    });
});
