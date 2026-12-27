/**
 * Comprehensive regression tests for Codex Astra Max 6.3 Round 2 Web Renderer Audit (W01–W38, S2-13, S2-33).
 */

import { TextEncoder, TextDecoder } from 'util';
import { installMathSyntax } from '../src/math-syntax';
import MarkdownIt from 'markdown-it';
import { sanitizeDocumentFragment, sanitizeDocumentHTML } from '../src/safe-html';
import { extractFrontMatter, renderFrontMatterHtml } from '../src/frontmatter';
import { addLineNumbersToCodeBlocks } from '../src/code-highlight';
import { buildCleanStaticSourceHTML } from '../src/diff-animator';
import { findElementByAnchor } from '../src/anchor-navigation';
import { SearchEngine } from '../src/search';
import { BlockquoteCollapse } from '../src/blockquote-collapse';
import { canExportDiagramHost, diagramSVG } from '../src/diagram-actions';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { HelpOverlay } from '../src/help-overlay';
import { ensureMathCompatibility } from '../src/math-compat';
import { installMermaidLayout, rebindMermaidSVG } from '../src/mermaid-layout';
import { installErrorFeedback, setFeedbackGeneration } from '../src/error-feedback';
import { markRendererOwned } from '../src/renderer-owned';
import { collectStylesheetRules } from '../src/html-export';
import { showZoomFeedback } from '../src/reading-workflow-ui';
import { updateNavigation } from '../src/reading-state';
import { FollowFile } from '../src/follow-file';

function setupFullShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar"></div>
            <div id="collapse-btn-container"></div>
        </div>
        <div id="reading-status"></div>
        <div id="toc-container"></div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <div id="markdown-preview" class="markdown-body"></div>
        </div>
        <div id="loading-status"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-line-numbers');
    document.documentElement.removeAttribute('data-context');
}

describe('Codex Round 2 Web Renderer Regressions (W01-W38)', () => {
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
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setupFullShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
            },
        };
        await import('../src/index');
    });

    beforeEach(() => {
        closeDiagramFocus();
        window.hideHelp?.();
        window.hideSearch?.();
        setupFullShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
            },
        };
    });

    test('W01, W02, W05, W07: async exportHTMLPackage produces nonce-scoped unique slots and sync exportHTML never leaks local-md:// paths', async () => {
        await window.renderMarkdown(
            '![pic](pic.png)\n\nLiteral token `__FLUX_EXPORT_IMG_SLOT_0__` in code.\n\n<img srcset="a.png 1x, https://example.com/b.png 2x" src="a.png">',
            { baseUrl: '/Users/alice/secret-docs', renderVersion: 4 }
        );
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots.length).toBeGreaterThanOrEqual(2);
        for (const slot of pkg.slots) {
            expect(['src', 'srcset', 'href', 'xlink:href']).toContain(slot.attribute);
            expect(slot.candidates.length).toBeGreaterThan(0);
            // Each nonce token occurs strictly once in the entire HTML output.
            expect(pkg.html.split(slot.token).length - 1).toBe(1);
        }
        // Literal code text stays intact.
        expect(pkg.html).toContain('__FLUX_EXPORT_IMG_SLOT_0__');

        // W07 & WR-16: synchronous exportHTML refuses unembedded local images (which its CSP blocks
        // when opened from disk), while preserving CSP-allowed remote candidates when no essential
        // local image remains.
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        await window.renderMarkdown(
            '<img srcset="a.png 1x, https://example.com/b.png 2x" src="a.png">',
            { baseUrl: '/Users/alice/secret-docs', renderVersion: 5 }
        );
        const syncHtml = window.exportHTML();
        expect(syncHtml).not.toContain('local-md:///Users/alice/secret-docs');
        expect(syncHtml).not.toContain('a.png');
        expect(syncHtml).toContain('https://example.com/b.png 2x');
    });

    test('W03 & W11: Source View print swaps to clean snapshot without removed chars and preserves CRLF/CR row boundaries and data-line-numbers', () => {
        window.renderSource('total=50\r\nline2\rline3', 'light', 'total=1250\r\nline2\rline3', {
            context: 'app',
            showLineNumbers: false,
        });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.diff-char-removed')).not.toBeNull();

        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelector('.diff-char-removed')).toBeNull();
        expect(preview.textContent).not.toContain('1250');
        expect(preview.textContent).toContain('total=50');
        const rows = Array.from(preview.querySelectorAll('.source-print-row'));
        expect(rows).toHaveLength(3);

        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.diff-char-removed')).not.toBeNull();

        // W11: exported HTML preserves data-line-numbers="false" and 3 normalized rows.
        const exported = window.exportHTML();
        expect(exported).toContain('data-line-numbers="false"');
        const parsed = new DOMParser().parseFromString(exported, 'text/html');
        expect(parsed.querySelectorAll('.source-diff-line')).toHaveLength(3);

        // Direct buildCleanStaticSourceHTML check.
        const cleanHtml = buildCleanStaticSourceHTML('a\r\nb\rc', 'light');
        const cleanDoc = new DOMParser().parseFromString(cleanHtml, 'text/html');
        expect(Array.from(cleanDoc.querySelectorAll('.source-diff-line')).map(el => el.textContent)).toEqual(['a', 'b', 'c']);
    });

    test('W06 & W28: exportHTMLPackage captures immutable snapshot before font await and resolves relative CSSOM font URLs against sheet.href', async () => {
        // Test relative URL resolution in collectStylesheetRules with a fake stylesheet object.
        const styleEl = document.createElement('style');
        styleEl.textContent = '@font-face { font-family: "TestKaTeX"; src: url("./KaTeX_Test.woff2") format("woff2"); }';
        document.head.appendChild(styleEl);
        const sheet = styleEl.sheet!;
        Object.defineProperty(sheet, 'href', { value: 'flux-renderer://app/assets/body.css', configurable: true });
        const css = collectStylesheetRules(true);
        expect(css).toContain('flux-renderer://app/assets/KaTeX_Test.woff2');

        await window.renderMarkdown('# Doc A\n\n<span class="katex">x</span>', { context: 'app', theme: 'light' });
        let resolveFetch!: (val: unknown) => void;
        const origFetch = globalThis.fetch;
        globalThis.fetch = jest.fn(() => new Promise(resolve => { resolveFetch = resolve; })) as unknown as typeof fetch;
        try {
            const pkgPromise = window.exportHTMLPackage();
            // Render Doc B while font fetch for Doc A is still pending!
            await window.renderMarkdown('# Doc B', { context: 'app', theme: 'dark' });
            resolveFetch({
                ok: true,
                arrayBuffer: async () => new Uint8Array([1, 2, 3, 4]).buffer,
            });
            const pkg = await pkgPromise;
            expect(pkg.status).toBe('failed');
            expect(pkg.error).toBe('render-changed');
        } finally {
            globalThis.fetch = origFetch;
        }
    });

    test('W08: mixed srcset strips rejected candidates in both sanitizeDocumentFragment and sanitizeDocumentHTML', () => {
        const html = '<picture><source srcset="a.png 1x, b.png 2q, javascript:alert(1) 2x"><img srcset="ok.png 1x, bad.png 3z" src="ok.png"></picture>';
        const frag = sanitizeDocumentFragment(html);
        expect(frag.querySelector('source')!.getAttribute('srcset')).toBe('a.png 1x');
        expect(frag.querySelector('img')!.getAttribute('srcset')).toBe('ok.png 1x');

        const str = sanitizeDocumentHTML(html);
        expect(str).toContain('a.png 1x');
        expect(str).not.toContain('2q');
        expect(str).not.toContain('3z');
        expect(str).not.toContain('javascript:');
    });

    test('W09: inline SVG <image href> is rewritten, checked for readiness, and tokenized in exportHTMLPackage', async () => {
        await window.renderMarkdown('<svg width="40" height="40"><image href="icon.png" width="40" height="40"/></svg>', {
            baseUrl: '/docs/site',
            renderVersion: 7,
        });
        const svgImg = document.querySelector('#markdown-preview svg image')!;
        expect(svgImg.getAttribute('href')).toBe('local-md:///docs/site/icon.png?v=7');

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots).toHaveLength(1);
        expect(pkg.slots[0].attribute).toBe('href');
        expect(pkg.slots[0].candidates[0].url).toBe('local-md:///docs/site/icon.png?v=7');
    });

    test('W10: preview export preserves author .diff-char-removed text and strips renderer-owned diff classes and styles', async () => {
        await window.renderMarkdown('Original paragraph\n\n<span class="diff-char-removed" style="background-color: yellow;">Meaning</span>', {
            context: 'app',
        });
        await window.renderMarkdown('Modified paragraph\n\n<span class="diff-char-removed" style="background-color: yellow;">Meaning</span>', {
            context: 'app',
            prevContent: 'Original paragraph\n\n<span class="diff-char-removed" style="background-color: yellow;">Meaning</span>',
        });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.render-diff-block-modified')).not.toBeNull();

        const pkg = await window.exportHTMLPackage();
        expect(pkg.html).toContain('Meaning');
        expect(pkg.html).not.toContain('render-diff-block-modified');

        window.clearDiffMarks();
        expect(preview.querySelector('.render-diff-block-modified')).toBeNull();
        const authorSpan = preview.querySelector<HTMLElement>('.diff-char-removed')!;
        expect(authorSpan).not.toBeNull();
        expect(authorSpan.style.backgroundColor).toBe('yellow');
    });

    test('W12 & R20: Follow detects middle-byte image changes on a proven mounted incremental baseline', async () => {
        const pad = 'A'.repeat(64);
        const imgA = `data:image/svg+xml;utf8,<svg>${pad}RED${pad}</svg>`;
        const imgB = `data:image/svg+xml;utf8,<svg>${pad}BLU${pad}</svg>`;
        expect(imgA.length).toBe(imgB.length);
        expect(imgA.slice(0, 32)).toBe(imgB.slice(0, 32));
        expect(imgA.slice(-16)).toBe(imgB.slice(-16));

        // Mount FollowFile, enable Follow, then render active baseline snapshot (matching real Quick Look lifecycle).
        const initialText = '![s](s.svg)\n\nLine 1';
        await window.renderMarkdown(initialText, {
            context: 'quicklook',
            followFile: true,
            imageAssets: { a1: imgA },
            imageAliases: { 's.svg': 'a1' },
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initialText, {
            context: 'quicklook',
            followFile: true,
            imageAssets: { a1: imgA },
            imageAliases: { 's.svg': 'a1' },
        });
        const firstImg = document.querySelector('#markdown-preview img')!;
        expect(firstImg.getAttribute('src')).toBe(imgA);

        // Control: unchanged image assets must accept incremental followAppendBase without requesting full render.
        const unchangedResult = await window.renderMarkdown('\n\nLine 2', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: initialText.length,
            imageAssets: { a1: imgA },
            imageAliases: { 's.svg': 'a1' },
        });
        expect(unchangedResult && 'needsFullRender' in unchangedResult && unchangedResult.needsFullRender).toBeFalsy();
        expect(document.querySelector('#markdown-preview img')).toBe(firstImg);

        // Changing middle bytes of imgA -> imgB MUST invalidate incremental reuse and request full render.
        const changedResult = await window.renderMarkdown('\n\nLine 3', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: (initialText + '\n\nLine 2').length,
            imageAssets: { a1: imgB },
            imageAliases: { 's.svg': 'a1' },
        });
        expect(changedResult).toEqual({ needsFullRender: true });

        await window.renderMarkdown(initialText + '\n\nLine 2\n\nLine 3', {
            context: 'quicklook',
            followFile: true,
            imageAssets: { a1: imgB },
            imageAliases: { 's.svg': 'a1' },
        });
        expect(document.querySelector('#markdown-preview img')!.getAttribute('src')).toBe(imgB);
        window.setQuickLookFollow(false);
    });

    test('W14: paused Follow does not double-multiply zoom in modern visual-rect browsers', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.style.setProperty('zoom', '2');
        preview.innerHTML = '<p data-source-line="1">Anchor</p>';
        const p = preview.querySelector('p')!;
        let rectTop = 10;
        p.getBoundingClientRect = () => new DOMRect(0, rectTop, 100, 20);
        let scrollY = 100;
        Object.defineProperty(window, 'scrollY', { get: () => scrollY, configurable: true });
        window.scrollTo = ((_x: unknown, y?: unknown) => {
            scrollY = typeof y === 'number' ? y : scrollY;
        }) as unknown as typeof window.scrollTo;

        const ff = new FollowFile(preview);
        ff.set(true);
        scrollY = 100;
        window.dispatchEvent(new Event('wheel'));
        // Content shifts down by 30 visual px.
        rectTop = 40;
        ff.restoreAnchor();
        expect(scrollY).toBe(130);
        ff.dispose();
    });

    test('W16: rebindMermaidSVG reconnects zoom layout and disposal to the replacement SVG', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<div class="mermaid"><svg viewBox="0 0 200 100"><text>Old</text></svg></div>';
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const dispose = installMermaidLayout(preview);
        const viewport = host.querySelector<HTMLElement>('.mermaid-viewport')!;
        viewport.innerHTML = '<svg viewBox="0 0 400 100"><text>New</text></svg>';
        const newSvg = viewport.querySelector('svg')!;
        rebindMermaidSVG(host, newSvg);

        const zoomIn = host.querySelector<HTMLButtonElement>('[data-diagram-zoom="in"]')!;
        zoomIn.click();
        expect(newSvg.style.width).not.toBe('');

        dispose();
        expect(host.querySelector('svg')).toBe(newSvg);
    });

    test('W17 & W33: SVG #view fragment applies to diagramSVG, unsupported fragments disable export, and focus toolbar mirrors disabled state', () => {
        const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 40"><view id="detail" viewBox="50 0 50 40"/><rect width="100" height="40"/></svg>';
        const baseURI = `data:image/svg+xml;utf8,${encodeURIComponent(svgMarkup)}`;

        const host = document.createElement('span');
        host.className = 'svg-image-diagram';
        const vp = document.createElement('span');
        vp.className = 'svg-image-viewport';
        const img = document.createElement('img');
        img.src = `${baseURI}#detail`;
        vp.append(img);
        const controls = createDiagramZoomControls('svg-image-tools', () => {});
        registerDiagramZoom(host, controls);
        host.append(controls.element, vp);
        document.getElementById('markdown-preview')!.append(host);

        expect(canExportDiagramHost(host)).toBe(true);
        const exported = diagramSVG(host);
        expect(exported).toContain('viewBox="50 0 50 40"');
        expect(exported).toContain('width="50"');

        // Unsupported fragment disables export.
        img.src = `${baseURI}#missingView`;
        expect(canExportDiagramHost(host)).toBe(false);

        // W33: External SVG disables export buttons in BOTH inline menu and focus modal toolbar.
        img.src = 'https://example.com/chart.svg';
        controls.setExportAvailable(false);
        expect(openDiagramFocus(host)).toBe(true);
        const focusButtons = Array.from(document.querySelectorAll<HTMLButtonElement>('#diagram-focus .focus-toolbar button[data-diagram-action]'));
        expect(focusButtons).toHaveLength(3);
        expect(focusButtons.every(b => b.disabled)).toBe(true);
        closeDiagramFocus();
    });

    test('W18: document headings colliding with #reading-navigation, #zoom-feedback, and #markdown-preview do not break navigation or overwrite text', async () => {
        await window.renderMarkdown('# Reading Navigation\n\n# Zoom Feedback\n\n# Markdown Preview', { context: 'app' });
        expect(window.lastRenderStatus().status).toBe('completed');
        updateNavigation(true, false);
        showZoomFeedback(2.0, 'document');
        const zoomHeading = findElementByAnchor('zoom-feedback')!;
        expect(zoomHeading.textContent).toBe('Zoom Feedback');
        expect(zoomHeading.id).toBe('heading-zoom-feedback');
        const previewHeading = findElementByAnchor('markdown-preview');
        expect(previewHeading).not.toBe(document.getElementById('markdown-preview'));
        expect(previewHeading?.tagName).toBe('H1');
    });

    test('W19 & W38: overlapping Help and Diagram Focus restore aria-hidden cleanly, Help refresh keeps focus, and Ctrl+Shift+Tab passes through', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<div class="mermaid"><svg viewBox="0 0 100 50"><text>Hi</text></svg></div>';
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const dispose = installMermaidLayout(preview);

        expect(openDiagramFocus(host)).toBe(true);
        window.showHelp();
        expect(document.getElementById('diagram-focus')).toBeNull();
        window.hideHelp();
        expect(document.getElementById('reading-layout')!.getAttribute('aria-hidden')).toBeNull();

        // W38 & R20: Help refresh with same language preserves focus; Ctrl+Shift+Tab is not prevented.
        window.showHelp();
        const closeBtn = document.querySelector<HTMLElement>('#help-overlay-close')!;
        closeBtn.focus();
        expect(document.activeElement).toBe(closeBtn);
        await window.renderMarkdown('# Refresh same lang', { context: 'app', uiLanguage: 'en' });
        expect(document.activeElement).toBe(document.querySelector('#help-overlay-close'));
        const tabEvt = new KeyboardEvent('keydown', { key: 'Tab', shiftKey: true, ctrlKey: true, cancelable: true, bubbles: true });
        document.dispatchEvent(tabEvt);
        expect(tabEvt.defaultPrevented).toBe(false);
        window.hideHelp();
        dispose();
    });

    test('W20, W21, W29, W30, W31: Search keeps focus on input when revealing quotes/details, segments CJK once, strips SVG highlight on export, and respects inline-markup word boundaries', async () => {
        // Establish a completed render state so synchronous window.exportHTML() does not depend on
        // prior test execution order (e.g., S2-13 invoking window.resetDocumentSurface()).
        await window.renderMarkdown('Setup', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `
            <blockquote data-source-line="1"><p>zebra inside quote</p></blockquote>
            <details><summary>Toggle</summary><p>hidden-secret</p></details>
            <p><strong>test</strong>ing and exact <strong>test</strong></p>
            <svg><text>Sales</text></svg>
            <p>${'中文 '.repeat(40)}</p>
        `;
        const bc = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        bc.setInitialState(true);

        const input = document.createElement('input');
        document.body.appendChild(input);
        input.focus();

        const engine = new SearchEngine();
        // W20: searching inside collapsed quote expands it without moving focus off input.
        expect(engine.search('zebra', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(document.activeElement).toBe(input);

        // W30: searching inside closed <details> opens it without moving focus off input.
        expect(engine.search('hidden-secret', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(preview.querySelector('details')!.open).toBe(true);
        expect(document.activeElement).toBe(input);

        // W31: whole-word "test" matches ONLY standalone `<strong>test</strong>`, NOT `<strong>test</strong>ing`;
        // whole-word "testing" DOES match across `<strong>test</strong>ing`!
        expect(engine.search('test', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);
        expect(engine.search('testing', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);

        // W29: SVG search highlight is stripped from static HTML export.
        expect(engine.search('Sales', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(preview.querySelector('svg text')!.classList.contains('svg-search-highlight')).toBe(true);
        const exported = window.exportHTML();
        expect(exported).not.toContain('svg-search-highlight');

        // W21: CJK whole-word search segments linearly (not once per hit).
        const intlObj = Intl as unknown as {
            Segmenter?: new (locale?: string, options?: { granularity: 'word' }) => { segment(input: string): Iterable<unknown> };
        };
        const origSegmenter = intlObj.Segmenter;
        let segmentCalls = 0;
        if (typeof origSegmenter === 'function') {
            intlObj.Segmenter = function (this: unknown, locale?: string, options?: { granularity: 'word' }) {
                const real = new origSegmenter(locale, options);
                return {
                    segment(input: string) {
                        segmentCalls++;
                        return real.segment(input);
                    },
                };
            } as unknown as typeof origSegmenter;
        }
        try {
            expect(engine.search('中文', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(40);
            expect(segmentCalls).toBeLessThanOrEqual(2);
        } finally {
            if (origSegmenter) intlObj.Segmenter = origSegmenter;
        }
        engine.clear();
    });

    test('W22: dense inline math scans newlines linearly instead of quadratically', () => {
        const md = new MarkdownIt();
        installMathSyntax(md, 'perf');
        const doc = Array.from({ length: 200 }, (_, i) => `$x_${i}$`).join(' ');
        const spy = jest.spyOn(String.prototype, 'charCodeAt');
        try {
            md.parse(doc, {});
            // O(N) over ~1400 chars is ~1400 calls; O(N^2) was >80,000 calls.
            expect(spy.mock.calls.length).toBeLessThan(15_000);
        } finally {
            spy.mockRestore();
        }
    });

    test('W23 & W36: YAML null array entries honor node budget and uniform indentation is preserved', () => {
        const nullListYaml = 'items:\n' + '  -\n'.repeat(2005);
        const rendered = renderFrontMatterHtml(nullListYaml);
        expect(rendered).toContain('<pre class="hljs"><code class="language-yaml">');

        const indented = '---\n  title: Ada\n  author: Lovelace\n---\nBody';
        const extracted = extractFrontMatter(indented);
        expect(extracted.yaml).toBe('  title: Ada\n  author: Lovelace');
        const tableHtml = renderFrontMatterHtml(extracted.yaml!);
        expect(tableHtml).toContain('<table class="yaml-frontmatter">');
        expect(tableHtml).toContain('Ada');
        expect(tableHtml).toContain('Lovelace');
    });

    test('W24: Array.prototype.at polyfill works when native at is absent', () => {
        const origAt = Object.getOwnPropertyDescriptor(Array.prototype, 'at');
        delete (Array.prototype as unknown as Record<string, unknown>).at;
        try {
            ensureMathCompatibility();
            const arr = [10, 20, 30] as number[] & { at(n: number): number | undefined };
            expect(arr.at(-1)).toBe(30);
            expect(arr.at(0)).toBe(10);
            expect(arr.at(5)).toBeUndefined();
        } finally {
            if (origAt) Object.defineProperty(Array.prototype, 'at', origAt);
        }
    });

    test('W25 & R20: clicking a math copy button inside a link does not trigger linkClicked navigation', async () => {
        const linkClicked = jest.fn();
        window.webkit!.messageHandlers!.linkClicked = { postMessage: linkClicked };
        await window.renderMarkdown('[Cost $x$](https://example.invalid)', {
            context: 'app',
            showCopyButtons: true,
        });
        const link = document.querySelector<HTMLAnchorElement>('#markdown-preview a')!;
        expect(link).not.toBeNull();
        const copyBtn = link.querySelector<HTMLButtonElement>('.block-copy-tools button');
        expect(copyBtn).not.toBeNull();
        copyBtn!.click();
        expect(linkClicked).not.toHaveBeenCalled();
    });

    test('W26: default BlockquoteCollapse preserves authored .blockquote-placeholder and hidden quotes', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<div class="blockquote-placeholder">Author</div><blockquote style="display: none;">Hidden</blockquote>';
        const bc = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        bc.setInitialState(false);
        expect(preview.querySelector('div.blockquote-placeholder')).not.toBeNull();
        expect(preview.querySelector<HTMLElement>('blockquote')!.style.display).toBe('none');
    });

    test('W27: code line numbering keeps adjacent links with distinct hrefs separate and does not nest empty elements', () => {
        const pre = document.createElement('pre');
        pre.className = 'hljs';
        pre.innerHTML = '<code><a href="one">First</a><a href="two">Second</a><br>Line2</code>';
        addLineNumbersToCodeBlocks([pre]);
        const links = Array.from(pre.querySelectorAll('a'));
        expect(links).toHaveLength(2);
        expect(links[0].getAttribute('href')).toBe('one');
        expect(links[0].textContent).toBe('First');
        expect(links[1].getAttribute('href')).toBe('two');
        expect(links[1].textContent).toBe('Second');
        expect(pre.querySelectorAll('br br')).toHaveLength(0);
    });

    test('W32: failing remote fallback in <picture> does not offer Choose Image Folder for an unused print-only local candidate', async () => {
        await window.renderMarkdown(
            '<picture><source media="print" srcset="/private/print-only.png"><img src="https://example.invalid/screen.png"></picture>',
            { context: 'app', canChooseImageFolder: true }
        );
        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        Object.defineProperty(img, 'currentSrc', { value: 'https://example.invalid/screen.png', configurable: true });
        img.dispatchEvent(new Event('error'));
        expect(img.dataset.chooseImageFolder).toBeUndefined();
    });

    test('W35 & S2-33: authored .math-error does not emit feedback incident, while owned errors accept Follow lines > 1,000,000', async () => {
        const errorFeedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: errorFeedback };
        await window.renderMarkdown('<div class="math-error">Authored doc example</div>', {
            context: 'app',
            documentGeneration: 'gen-w35',
        });
        await new Promise(r => setTimeout(r, 0));
        expect(errorFeedback).not.toHaveBeenCalled();

        // S2-33: lineStart > 1,000,000 passes through error-feedback wire validation.
        const stop = installErrorFeedback(document.body, { requireOwned: true });
        setFeedbackGeneration('gen-follow-big');
        const err = document.createElement('span');
        err.className = 'math-error';
        err.dataset.mathFailure = 'syntax';
        err.dataset.mathFirst = '1000502';
        err.dataset.mathLast = '1000504';
        markRendererOwned(err, 'error-node');
        document.getElementById('markdown-preview')!.append(err);
        await new Promise(r => setTimeout(r, 0));
        expect(errorFeedback).toHaveBeenCalledWith(expect.objectContaining({
            action: 'record',
            kind: 'math',
            lineStart: 1000502,
            lineEnd: 1000504,
        }));
        stop();
    });

    test('S2-13 & R20: resetDocumentSurface closes active Diagram Focus, restores aria-hidden, and clears reading status and preview', async () => {
        await window.renderMarkdown('# Heading A\n\n```mermaid\ngraph TD; A-->B\n```', {
            context: 'quicklook',
            filename: 'secret-a.md',
        });
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(host).not.toBeNull();
        if (!host.querySelector('svg')) {
            host.innerHTML = '<svg viewBox="0 0 100 50"><text>A</text></svg>';
        }
        const disposeMermaid = installMermaidLayout(document.getElementById('markdown-preview')!);
        expect(openDiagramFocus(host)).toBe(true);
        expect(document.getElementById('diagram-focus')).not.toBeNull();
        expect(document.getElementById('reading-layout')!.getAttribute('aria-hidden')).toBe('true');

        const status = document.getElementById('reading-status')!;
        expect(status.textContent).toContain('secret-a.md');
        window.resetDocumentSurface();
        expect(document.getElementById('diagram-focus')).toBeNull();
        expect(document.getElementById('reading-layout')!.getAttribute('aria-hidden')).toBeNull();
        expect(document.getElementById('markdown-preview')!.innerHTML).toBe('');
        expect(status.textContent).toBe('');
        expect(status.hidden).toBe(true);
        disposeMermaid();
    });
});
