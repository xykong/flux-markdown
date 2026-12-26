jest.mock('mermaid', () => ({
    __esModule: true,
    default: { initialize: jest.fn(), render: jest.fn() },
    initialize: jest.fn(),
    render: jest.fn(),
}));
import fs from 'fs';
import path from 'path';
import { TextEncoder } from 'util';
if (typeof (globalThis as Record<string, unknown>).TextEncoder === 'undefined') {
    (globalThis as Record<string, unknown>).TextEncoder = TextEncoder;
}
if (typeof Range !== 'undefined' && typeof Range.prototype.getClientRects !== 'function') {
    Range.prototype.getClientRects = (() => [{ top: 10, bottom: 26, left: 10, right: 120, width: 110, height: 16 }]) as unknown as typeof Range.prototype.getClientRects;
}
import '../src/index';
import { uniqueHeadingSlug } from '../src/follow-file';
import { selectedContent } from '../src/selection-content';
import { getDiffStyledElementCountForTesting } from '../src/diff-animator';
import { trackSVGImageLoad, waitForExportReady } from '../src/export-readiness';
import { requestDiagramAction } from '../src/diagram-actions';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';

const mermaidMock = jest.requireMock('mermaid') as {
    default: { initialize: jest.Mock; render: jest.Mock };
    initialize?: jest.Mock;
    render?: jest.Mock;
};

function mountShell(): HTMLElement {
    document.body.innerHTML = [
        '<div id="reading-controls"><div id="reading-toolbar">',
        '<div id="reading-status"></div>',
        '<div id="toc-button-container" hidden></div>',
        '<div id="collapse-btn-container" hidden></div>',
        '</div></div>',
        '<div id="search-container"></div>',
        '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>',
        '<div id="link-status-bar"></div>',
    ].join('');
    return document.getElementById('markdown-preview')!;
}

describe('Round 10 web-renderer regressions (W10-01..W10-32)', () => {
    beforeEach(() => {
        window.setQuickLookFollow(false);
        window.resetDocumentSurface();
        mountShell();
        window.scrollTo = jest.fn();
        window.__fluxLang = 'en';
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
                readingToolsLayout: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
            },
        };
        const m = mermaidMock.default ?? mermaidMock;
        m.render.mockReset();
        m.render.mockImplementation(async () => ({ svg: '<svg viewBox="0 0 20 20"><text>GraphWord</text></svg>' }));
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.getSelection()?.removeAllRanges();
        jest.restoreAllMocks();
    });

    test('W10-01: progressive render preserves batch-0 selection-copy receipt across later batches', async () => {
        const copyPosts: Array<{ id: string; generation: string; text: string }> = [];
        const selectionCopyPost = jest.fn((msg: { id: string; generation: string; text: string }) => {
            copyPosts.push(msg);
        });
        window.webkit!.messageHandlers!.selectionCopy = { postMessage: selectionCopyPost };

        const longDoc = 'FirstBatchToken\n\n' + Array.from({ length: 120 }, (_, i) => `Paragraph ${i} ${'x'.repeat(500)}`).join('\n\n');
        const renderPromise = window.renderMarkdown(longDoc, {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
            progressive: true,
            documentGeneration: 'gen-w10-01',
        });

        // Wait for batch 0 to mount before the remaining slices finish.
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.textContent).toContain('FirstBatchToken');

        const firstP = preview.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(firstP);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        window.copyQuickLookSelection?.('plain');
        expect(copyPosts).toHaveLength(1);

        // Let the remaining progressive slices complete BEFORE native confirms the copy!
        await renderPromise;
        window.blockCopyResult(copyPosts[0].id, copyPosts[0].generation, true);
        await Promise.resolve();
        await Promise.resolve();

        const tools = preview.querySelector<HTMLElement>('.selection-copy-tools');
        expect(tools?.dataset.copyState).toBe('success');
        expect(tools?.textContent).toContain('Copied 1 line as plain text');
    });

    test('W10-02: switching Quick Look from source to preview protects selection during async diagram mount', async () => {
        const vegaMod = await import('vega');
        const viewMock = vegaMod.View as unknown as jest.Mock;
        const origView = viewMock.getMockImplementation();
        let resolveSvg!: (svg: string) => void;
        let svgStarted!: () => void;
        const svgStartedPromise = new Promise<void>(r => { svgStarted = r; });
        viewMock.mockImplementation(() => ({
            toSVG: () => {
                svgStarted();
                return new Promise<string>(r => { resolveSvg = r; });
            },
            finalize: () => {},
        }));

        try {
            const md = '# Title\n\n```vega\n{"width":20,"height":20,"marks":[]}\n```';
            window.renderSource(md, 'light', undefined, { context: 'quicklook', documentId: 'doc-w10-02' });
            const previewPromise = window.renderMarkdown(md, { context: 'quicklook', documentId: 'doc-w10-02' });
            await svgStartedPromise;

            // User selects text in the newly published preview before Vega completes.
            const preview = document.getElementById('markdown-preview')!;
            const code = preview.querySelector('pre code')!;
            const range = document.createRange();
            range.selectNodeContents(code);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(range);

            resolveSvg('<svg viewBox="0 0 20 20"><rect width="20" height="20"/></svg>');
            await new Promise(r => setTimeout(r, 80));
            // Pre node must still be intact while selection is active!
            expect(preview.querySelector('pre code')).toBe(code);

            sel.removeAllRanges();
            await previewPromise;
            expect(preview.querySelector('.vega-diagram svg')).not.toBeNull();
        } finally {
            if (origView) viewMock.mockImplementation(origView);
            else viewMock.mockReset();
        }
    });

    test('W10-03 & W10-05: modified Graphviz/Vega diagrams retain diff highlight without stale pre entries, and reduced motion CSS preserves static bg', async () => {
        const prev = '```vega\n{"width":10,"height":10,"marks":[]}\n```';
        const next = '```vega\n{"width":20,"height":20,"marks":[]}\n```';
        await window.renderMarkdown(next, { context: 'app', theme: 'light', prevContent: prev });
        const preview = document.getElementById('markdown-preview')!;
        const vega = preview.querySelector<HTMLElement>('.vega-diagram')!;
        expect(vega).not.toBeNull();
        expect(vega.classList.contains('render-diff-block-modified')).toBe(true);
        expect(getDiffStyledElementCountForTesting()).toBe(1);

        window.clearDiffMarks();
        expect(vega.classList.contains('render-diff-block-modified')).toBe(false);
        expect(getDiffStyledElementCountForTesting()).toBe(0);

        const diffCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/diff-animations.css'), 'utf8');
        const reducedBlock = diffCss.slice(diffCss.indexOf('@media (prefers-reduced-motion: reduce)'));
        expect(reducedBlock).toContain('.render-diff-block-enter');
        expect(reducedBlock).toContain('var(--diff-add-bg)');
        expect(reducedBlock).toContain('.render-diff-block-modified');
        expect(reducedBlock).toContain('var(--diff-mod-bg)');
    });

    test('W10-04 & W11-18: Mermaid module load failure on real Follow append keeps original host/SVG intact and marks only appended block', async () => {
        const m = mermaidMock.default ?? mermaidMock;
        const firstMd = '# Doc\n\n```mermaid\ngraph TD\nA-->B\n```\n\nTail\n';
        const followOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w10-04-follow',
            documentGeneration: 'gen-w10-04',
            theme: 'light',
        };
        // Establish stable Follow baseline with stable documentId.
        await window.renderMarkdown(firstMd, followOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(firstMd, followOpts);
        const preview = document.getElementById('markdown-preview')!;
        const firstDiagram = preview.querySelector('.mermaid')!;
        const firstSvg = firstDiagram.querySelector('svg')!;
        expect(firstSvg).not.toBeNull();

        // Real Follow append via `followAppendBase` with a Mermaid failure in the appended batch!
        const suffix = '\n```mermaid\ngraph TD\nC-->D\n```\n';
        m.initialize.mockReset();
        m.render.mockReset();
        const renderCalls: string[] = [];
        m.render.mockImplementation(async (_id: string, code: string) => {
            renderCalls.push(code);
            throw new Error('append diagram error');
        });
        const appendResult = await window.renderMarkdown(suffix, {
            ...followOpts,
            followAppendBase: firstMd.length,
        });
        expect(appendResult).toBeUndefined();
        const diagrams = preview.querySelectorAll('.mermaid');
        expect(diagrams).toHaveLength(2);
        // Original host and SVG keep exact identity and have zero error markers!
        expect(diagrams[0]).toBe(firstDiagram);
        expect(diagrams[0].querySelector('svg')).toBe(firstSvg);
        expect(diagrams[0].classList.contains('mermaid-error')).toBe(false);
        expect(diagrams[0].querySelector('.mermaid-error')).toBeNull();
        // Only the newly appended block received an error and was sent to Mermaid!
        expect(renderCalls).toHaveLength(1);
        expect(renderCalls[0]).toContain('C-->D');
        expect(diagrams[1].querySelector('.mermaid-error')).not.toBeNull();

        // Direct unit test for outer module-load catch scope (`mermaid.initialize` throwing on a pending root).
        const { renderMermaidDiagrams } = await import('../src/diagram-engines');
        const pendingDiv = document.createElement('div');
        pendingDiv.className = 'mermaid';
        pendingDiv.textContent = 'graph TD\nX-->Y';
        preview.appendChild(pendingDiv);
        m.initialize.mockImplementation(() => { throw new Error('init failed'); });
        try {
            await renderMermaidDiagrams([pendingDiv], preview, 'dark', false, () => true, () => {});
            expect(pendingDiv.classList.contains('mermaid-error')).toBe(true);
            expect(pendingDiv.classList.contains('module-load-error')).toBe(true);
            expect(firstDiagram.classList.contains('mermaid-error')).toBe(false);
            expect(firstDiagram.classList.contains('module-load-error')).toBe(false);
        } finally {
            m.initialize.mockReset();
        }
    });

    test('W10-07: uniqueHeadingSlug deduplicates 10,000 repeated headings in O(N) lookups', () => {
        let hasCalls = 0;
        const backing = new Set<string>();
        const trackedSet = {
            has(v: string) { hasCalls++; return backing.has(v); },
            add(v: string) { backing.add(v); return this; },
        } as unknown as Set<string>;
        const env: { headingSlugs: Set<string>; headingSlugCounters?: Map<string, number> } = { headingSlugs: trackedSet };
        const out: string[] = [];
        for (let i = 0; i < 2000; i++) {
            out.push(uniqueHeadingSlug('log', env));
        }
        expect(out[0]).toBe('log');
        expect(out[1]).toBe('log-1');
        expect(out[1999]).toBe('log-1999');
        // Linear bound (~4000 checks) instead of quadratic (~2,000,000 checks)!
        expect(hasCalls).toBeLessThan(10000);
    });

    test('W10-08: selecting a single non-whitespace character in an indented numbered code block copies only that character', async () => {
        await window.renderMarkdown('```text\n    x\n```', { context: 'app', showLineNumbers: true });
        const preview = document.getElementById('markdown-preview')!;
        const lineSpan = preview.querySelector('.code-line')!;
        const textNode = lineSpan.firstChild as Text;
        expect(textNode.data).toBe('    x');

        // Select ONLY 'x' (offset 4..5) -> must NOT snap to full pre snapshot `    x\n`!
        const partial = document.createRange();
        partial.setStart(textNode, 4);
        partial.setEnd(textNode, 5);
        expect(selectedContent(preview, partial, 'plain')).toBe('x');

        // Select full visible code (`    x`, offset 0..5) -> restores pre snapshot including trailing newline!
        const full = document.createRange();
        full.setStart(textNode, 0);
        full.setEnd(textNode, 5);
        expect(selectedContent(preview, full, 'plain')).toBe('    x\n');
    });

    test('W10-09 & W10-10: author diff-char-removed stays searchable/copyable while visibility:hidden text is excluded (keeping visibility:visible children)', async () => {
        const md = 'A<span class="diff-char-removed">Meaning</span>B\n\nP<strong style="visibility:hidden">Ghost <span style="visibility:visible">VisibleChild</span></strong>Q';
        await window.renderMarkdown(md, { context: 'app', theme: 'light' });
        const preview = document.getElementById('markdown-preview')!;

        // Search must find authored `Meaning` inside `.diff-char-removed`!
        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = 'Meaning';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');
        window.hideSearch();

        // Plain-text copy of first paragraph includes `Meaning` (`AMeaningB`).
        const p1 = preview.querySelectorAll('p')[0];
        const r1 = document.createRange();
        r1.selectNodeContents(p1);
        expect(selectedContent(preview, r1, 'plain')).toBe('AMeaningB');

        // Plain-text copy of second paragraph skips `Ghost ` but preserves `VisibleChild` (`PVisibleChildQ`).
        const p2 = preview.querySelectorAll('p')[1];
        const r2 = document.createRange();
        r2.selectNodeContents(p2);
        expect(selectedContent(preview, r2, 'plain')).toBe('PVisibleChildQ');
    });

    test('W10-11 & W11-19: controlled theme switch during Diagram Focus replaces SVG while focused and highlights connected replacement on close', async () => {
        const m = mermaidMock.default ?? mermaidMock;
        let resolveDark!: (v: { svg: string }) => void;
        let darkStarted!: () => void;
        const darkStartedPromise = new Promise<void>(r => { darkStarted = r; });
        m.render
            .mockResolvedValueOnce({ svg: '<svg id="light-svg" viewBox="0 0 20 20"><text>GraphWord</text></svg>' })
            .mockImplementationOnce(() => {
                darkStarted();
                return new Promise<{ svg: string }>(r => { resolveDark = r; });
            });

        await window.renderMarkdown('# Intro\n\n```mermaid\ngraph TD\nA[GraphWord]\n```', { context: 'app', theme: 'light' });
        const preview = document.getElementById('markdown-preview')!;
        const initialSvg = preview.querySelector<SVGSVGElement>('#light-svg')!;
        expect(initialSvg).not.toBeNull();

        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = 'GraphWord';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');

        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        window.updateTheme('dark');
        await darkStartedPromise;

        // Resolve the controlled dark Mermaid render while Diagram Focus is STILL open!
        resolveDark({ svg: '<svg id="dark-svg" viewBox="0 0 20 20"><text>GraphWord</text><text>GraphWord</text></svg>' });
        await new Promise(r => setTimeout(r, 20));
        const darkSvgWhileFocused = host.querySelector<SVGSVGElement>('#dark-svg');
        expect(darkSvgWhileFocused).not.toBeNull();
        expect(darkSvgWhileFocused).not.toBe(initialSvg);

        // Close diagram focus -> search MUST rebuild against the connected replacement SVG and show 1/2!
        closeDiagramFocus();
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/2');
        const activeHighlight = preview.querySelector('#dark-svg .svg-search-highlight.search-highlight-active');
        expect(activeHighlight).not.toBeNull();
        expect(activeHighlight?.isConnected).toBe(true);
        expect(preview.contains(activeHighlight)).toBe(true);
    });

    test('W10-12: reloading at Section 2 keeps ReadingStatus synchronized with TOC active heading', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.getBoundingClientRect = () => ({ top: 0, bottom: 2000, left: 0, right: 800, width: 800, height: 2000, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        const origRect = HTMLElement.prototype.getBoundingClientRect;
        const origClientRects = HTMLElement.prototype.getClientRects;
        HTMLElement.prototype.getBoundingClientRect = function () {
            if (this.id === 'markdown-preview') {
                return { top: 0, bottom: 2000, left: 0, right: 800, width: 800, height: 2000, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
            }
            if (this.tagName === 'H1') {
                return { top: -500, bottom: -460, left: 0, right: 800, width: 800, height: 40, x: 0, y: -500, toJSON: () => ({}) } as DOMRect;
            }
            if (this.tagName === 'H2') {
                return { top: 20, bottom: 60, left: 0, right: 800, width: 800, height: 40, x: 0, y: 20, toJSON: () => ({}) } as DOMRect;
            }
            return origRect.call(this);
        };
        HTMLElement.prototype.getClientRects = function () {
            return [this.getBoundingClientRect()] as unknown as DOMRectList;
        };
        try {
            await window.renderMarkdown('# Section One\n\n> Quoted\n\n## Section Two\n\nBody A', { context: 'app', collapseBlockquotes: true });
            expect(document.querySelector('#reading-status .reading-current')?.textContent).toBe('Section Two');

            // Reload at the exact same scroll position changing only trailing body!
            await window.renderMarkdown('# Section One\n\n> Quoted\n\n## Section Two\n\nBody B', { context: 'app', collapseBlockquotes: true });
            expect(document.querySelector('#reading-status .reading-current')?.textContent).toBe('Section Two');
            expect(document.querySelector('.toc-link[aria-current="location"]')?.textContent).toBe('Section Two');
        } finally {
            HTMLElement.prototype.getBoundingClientRect = origRect;
            HTMLElement.prototype.getClientRects = origClientRects;
        }
    });

    test('W10-13: Enter on invalid regex does not overwrite status with No matches', async () => {
        await window.renderMarkdown('# Hello', { context: 'app' });
        expect(window.showSearch()).toBe(true);
        const regexBox = document.getElementById('search-regex') as HTMLInputElement;
        regexBox.checked = true;
        regexBox.dispatchEvent(new Event('change', { bubbles: true }));
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = '[';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(document.querySelector<HTMLElement>('.search-error')?.style.display).toBe('block');
        expect(document.getElementById('search-match-counter')?.textContent).toBe('');

        input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
        input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', shiftKey: true, bubbles: true, cancelable: true }));
        expect(document.getElementById('search-match-counter')?.textContent).toBe('');
    });

    test('W10-14: authored div.diff-char-added keeps its anchor and id across exportHTML and clearDiffMarks', async () => {
        const prev = '<div class="diff-char-added" id="note"><a href="#end">Old</a></div>\n\n## End';
        const next = '<div class="diff-char-added" id="note"><a href="#end">New</a></div>\n\n## End';
        await window.renderMarkdown(next, { context: 'app', prevContent: prev });
        const exported = window.exportHTML();
        const doc = new DOMParser().parseFromString(exported, 'text/html');
        const note = doc.getElementById('note');
        expect(note).not.toBeNull();
        expect(note?.querySelector('a[href="#end"]')?.textContent).toBe('New');

        window.clearDiffMarks();
        const liveNote = document.querySelector('#markdown-preview #note');
        expect(liveNote).not.toBeNull();
        expect(liveNote?.querySelector('a[href="#end"]')?.textContent).toBe('New');
    });

    test('W10-15 & W10-17: late fallback Image.decode error never poisons loaded SVG image, and uppercase Local-MD: is accepted', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<svg><image href="data:image/png;base64,iVBORw0KGgo="></image><image href="Local-MD:///docs/icon.png"></image></svg>';
        const [dataImg, localImg] = Array.from(preview.querySelectorAll('svg image'));
        const dataTracker = trackSVGImageLoad(dataImg);
        const localTracker = trackSVGImageLoad(localImg);
        localTracker.markLoaded();

        let rejectDecode!: (err: Error) => void;
        const origImage = globalThis.Image;
        class FakeImage {
            src = '';
            decode() { return new Promise<void>((_, reject) => { rejectDecode = reject; }); }
        }
        (globalThis as unknown as { Image: unknown }).Image = FakeImage;
        try {
            const waitPromise = waitForExportReady(2000);
            dataTracker.markLoaded();
            await waitPromise;

            // Late decode failure arrives AFTER the live SVG image already loaded!
            rejectDecode(new Error('late decode fail'));
            await Promise.resolve();
            await Promise.resolve();
            expect(dataImg.classList.contains('image-load-failed')).toBe(false);
            // Subsequent export readiness MUST still succeed!
            await expect(waitForExportReady(2000)).resolves.toBeUndefined();
        } finally {
            (globalThis as unknown as { Image: unknown }).Image = origImage;
        }
    });

    test('W10-16: static source HTML export uses row-paired line numbers for wrapping print alignment', () => {
        window.renderSource('long line '.repeat(40) + '\nshort line', 'light', undefined, {
            context: 'app',
            showLineNumbers: true,
        });
        const exported = window.exportHTML();
        const doc = new DOMParser().parseFromString(exported, 'text/html');
        const rows = doc.querySelectorAll('.source-static-row');
        expect(rows).toHaveLength(2);
        expect(rows[0].querySelector('.source-diff-line-num')?.textContent).toBe('1');
        expect(rows[1].querySelector('.source-diff-line-num')?.textContent).toBe('2');
        expect(rows[1].querySelector('.source-diff-line')?.textContent).toBe('short line');
    });

    test('W10-18: Vega treats zero-alpha lab() and lch() backgrounds as transparent in dark mode', async () => {
        const vegaLiteMod = (await import('vega-lite')) as unknown as { compile: jest.Mock };
        for (const bg of ['lab(50% 0 0 / 0%)', 'lch(50% 0 0 / 0)', 'oklab(0.5 0 0 / 0)', 'oklch(0.5 0 0 / 0%)']) {
            vegaLiteMod.compile.mockClear();
            const spec = JSON.stringify({ background: bg, data: { values: [] }, mark: 'text' });
            await window.renderMarkdown('```vega-lite\n' + spec + '\n```', { context: 'app', theme: 'dark' });
            expect(vegaLiteMod.compile).toHaveBeenCalledTimes(1);
            expect(vegaLiteMod.compile.mock.calls[0][0].config?.text?.color).toBe('#e6edf3');
        }
        vegaLiteMod.compile.mockClear();
        const opaque = JSON.stringify({ background: 'lab(50% 0 0 / 100%)', data: { values: [] }, mark: 'text' });
        await window.renderMarkdown('```vega-lite\n' + opaque + '\n```', { context: 'app', theme: 'dark' });
        expect(vegaLiteMod.compile.mock.calls[0][0].config?.text?.color).toBeUndefined();
    });

    test('W10-19 & W10-20: throwing readingJourney and readingToolsLayout bridges do not fail rendering or link clicks', async () => {
        const linkClicked = jest.fn();
        window.webkit!.messageHandlers!.readingJourney = { postMessage: () => { throw new Error('journey boom'); } };
        window.webkit!.messageHandlers!.readingToolsLayout = { postMessage: () => { throw new Error('layout boom'); } };
        window.webkit!.messageHandlers!.linkClicked = { postMessage: linkClicked };

        await window.renderMarkdown('# Stable Heading\n\n[Visit](https://example.com)', {
            context: 'app',
            documentId: 'doc-w10-19',
        });
        expect(window.lastRenderStatus().status).toBe('completed');
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('h1')?.textContent).toBe('Stable Heading');

        preview.querySelector<HTMLAnchorElement>('a')!.click();
        expect(linkClicked).toHaveBeenCalledWith('https://example.com');
    });

    test('W10-22: throwing diagramAction bridge cleans up pending state and never re-posts empty SVG to the same failing bridge', async () => {
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', { context: 'app' });
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        const failingBridge = jest.fn(() => { throw new Error('bridge dead'); });
        window.webkit!.messageHandlers!.diagramAction = { postMessage: failingBridge };

        expect(() => requestDiagramAction(host, 'copy')).not.toThrow();
        expect(failingBridge).toHaveBeenCalledTimes(1);
        expect(document.getElementById('zoom-feedback')?.textContent).toContain('unavailable');
    });

    test('W10-23: throwing logger bridge does not abort Typst MathJax fallback', async () => {
        window.webkit!.messageHandlers!.logger = { postMessage: () => { throw new Error('logger dead'); } };
        jest.doMock('../src/typst-native', () => ({
            renderTypstViaNative: jest.fn().mockRejectedValue(new Error('wasm unavailable')),
        }));
        const { renderTypstBlock } = await import('../src/typst-renderer');
        const html = await renderTypstBlock('x + y', 'app');
        expect(html).toContain('typst-transpiled');
        expect(html).not.toContain('typst-error');
    });

    test('W10-24 & W11-02: missing or throwing linkClicked bridge captures numeric link incident at failure time with disclosure and Review', async () => {
        await window.renderMarkdown('[External](https://example.com/docs)', {
            context: 'app',
            documentGeneration: 'gen-w10-24',
        });
        const preview = document.getElementById('markdown-preview')!;
        const feedbackPost = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedbackPost };
        delete window.webkit!.messageHandlers!.linkClicked;

        preview.querySelector<HTMLAnchorElement>('a')!.click();
        const notice = document.getElementById('flux-link-open-failure-notice');
        expect(notice).not.toBeNull();
        expect(notice?.querySelector('.link-open-failure-copy')).not.toBeNull();
        // Incident MUST be recorded immediately at failure time with numeric ID and registry-supported kind `link`!
        expect(feedbackPost).toHaveBeenCalledTimes(1);
        const recordPayload = feedbackPost.mock.calls[0][0];
        expect(recordPayload).toMatchObject({ action: 'record', kind: 'link', generation: 'gen-w10-24', reason: 'operationFailed' });
        expect(/^\d+$/.test(recordPayload.id)).toBe(true);

        const reportBtn = notice?.querySelector<HTMLButtonElement>('.link-open-failure-report');
        expect(reportBtn?.getAttribute('aria-description')).toContain('GitHub Issues');
        expect(notice?.querySelector('.link-open-failure-inspect')).not.toBeNull();
        reportBtn?.click();
        expect(feedbackPost.mock.calls.map(c => c[0].action)).toEqual(['record', 'report']);
        expect(feedbackPost.mock.calls[1][0]).toMatchObject({ action: 'report', kind: 'link', generation: 'gen-w10-24', id: recordPayload.id });

        notice?.querySelector<HTMLButtonElement>('.link-open-failure-dismiss')?.click();
        expect(document.getElementById('flux-link-open-failure-notice')).toBeNull();
    });

    test('W10-32: Mermaid-rendered .katex-error is marked renderer-owned and blocks export, while author .katex-error is ignored', async () => {
        const m = mermaidMock.default ?? mermaidMock;
        m.render.mockResolvedValueOnce({
            svg: '<svg viewBox="0 0 20 20"><foreignObject><span class="katex-error">ParseError</span></foreignObject></svg>',
        });
        await window.renderMarkdown('```mermaid\ngraph TD\nA["$$\\\\bad$$"]\n```', {
            context: 'app',
            documentGeneration: 'gen-w10-32a',
        });
        expect(await window.prepareExport()).toEqual({ status: 'mathematics' });

        // Author-written `.katex-error` in plain Markdown MUST NOT trigger mathematics export blocker!
        await window.renderMarkdown('<span class="katex-error">Author badge</span>', {
            context: 'app',
            documentGeneration: 'gen-w10-32b',
        });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });
});
