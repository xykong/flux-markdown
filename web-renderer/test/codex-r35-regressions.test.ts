/**
 * Round 35 Web Renderer regression tests (W-01..W-15).
 */
import fs from 'fs';
import path from 'path';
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

let lastInstalledCopyController: import('../src/block-copy').CopyController | null = null;
jest.mock('../src/block-copy', () => {
    const actual = jest.requireActual<typeof import('../src/block-copy')>('../src/block-copy');
    return {
        ...actual,
        installBlockCopy: (...args: Parameters<typeof actual.installBlockCopy>) => {
            const ctrl = actual.installBlockCopy(...args);
            lastInstalledCopyController = ctrl;
            return ctrl;
        },
    };
});

import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { SearchEngine } from '../src/search';
import { CopyRequest, installBlockCopy } from '../src/block-copy';
import { jumpToReadingTarget } from '../src/reading-state';
import { separateMathLinks } from '../src/math-reference-links';
import { parseSrcsetDensityDescriptor, isValidSrcsetDescriptor } from '../src/image-source';
import { rendererLabelsForLanguage, SupportedLanguage } from '../src/renderer-strings';

function setupDom(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>
        <div id="markdown-preview"></div>
        <div id="search-container"></div>
        <div id="toc-sidebar"><div id="toc-content"></div></div>
        <div id="link-status-bar"></div>
    `;
    Element.prototype.scrollIntoView = jest.fn();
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

describe('Round 35 Web Renderer regressions (W-01..W-15)', () => {
    beforeAll(async () => {
        setupDom();
        await import('../src/index');
    });

    beforeEach(() => {
        jest.clearAllMocks();
        window.__fluxLang = 'en';
        window.__fluxContext = 'app';
        document.documentElement.setAttribute('lang', 'en');
        document.documentElement.removeAttribute('dir');
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-can-open-in-host-app');
        document.documentElement.removeAttribute('data-file-backed');
        Object.defineProperty(window, 'scrollY', { configurable: true, writable: true, value: 0 });
        Object.defineProperty(window, 'scrollX', { configurable: true, writable: true, value: 0 });
        window.hideHelp?.();
        window.closeDiagramFocus?.();
        window.hideSearch?.();
        window.resetDocumentSurface?.();
    });

    test('W35-01: currency amount does not consume following HTML img with $ or <br>$x$ while preserving math comparisons', () => {
        const md1 = new MarkdownIt({ html: true, linkify: false });
        const sources1 = installMathSyntax(md1, 'w35-01-img');
        const html1 = md1.render('Cost $5. See <img src="price$old.png" alt="Photo">.');
        expect(sources1).toHaveLength(0);
        expect(html1).toContain('<img src="price$old.png" alt="Photo">');

        const md2 = new MarkdownIt({ html: true, linkify: false });
        const sources2 = installMathSyntax(md2, 'w35-01-br');
        const html2 = md2.render('Cost $5<br>$x$');
        expect(sources2.map(s => s.payload)).toEqual(['x']);
        expect(html2).toContain('Cost $5<br>');

        // Positive math comparisons and angle-bracket controls remain valid inline math.
        const md3 = new MarkdownIt({ html: true, linkify: false });
        const sources3 = installMathSyntax(md3, 'w35-01-ctrl');
        md3.render('Compare $x<y$, $a < b > c$, and $<x>$.');
        expect(sources3.map(s => s.payload)).toEqual(['x<y', 'a < b > c', '<x>']);
    });

    test('W35-02: stray display opener stops before extensionless standalone Markdown links while keeping multiline TeX intact', () => {
        for (const middle of ['[Manual](README)', '[Manual](README "Manual")', '[License](LICENSE)']) {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'w35-02');
            const html = md.render(`$$open\n\n${middle}\n\n$$\nx+1\n$$\n`);
            expect(sources).toHaveLength(1);
            expect(sources[0].payload.trim()).toBe('x+1');
            expect(html).toContain('$$open');
            expect(html).toContain('<a href=');
        }

        // Multiline TeX controls remain paired equations.
        const ctrlMd = new MarkdownIt({ html: true });
        const ctrlSources = installMathSyntax(ctrlMd, 'w35-02-ctrl');
        ctrlMd.render('$$\na + b\n\n[f](x)\n$$\n');
        expect(ctrlSources).toHaveLength(1);
        expect(ctrlSources[0].payload).toContain('[f](x)');
    });

    test('W35-03: synchronous exportHTML rejects SVG image whose sole local href or xlink:href lacks a relative original', async () => {
        await window.renderMarkdown('<svg width="80" height="60"><image href="/docs/plot.png" width="80" height="60"/></svg>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-03-href',
            documentGeneration: 'gen-w35-03-href',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        await window.renderMarkdown('<svg width="80" height="60" xmlns:xlink="http://www.w3.org/1999/xlink"><image xlink:href="/docs/plot.png" width="80" height="60"/></svg>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-03-xlink',
            documentGeneration: 'gen-w35-03-xlink',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        // Relative original SVG image is also rejected by sync exportHTML (standalone CSP blocks
        // file:// relative URLs — WR-16), while exportHTMLPackage captures its slot and data:/https:
        // SVG images succeed directly.
        await window.renderMarkdown('<svg width="80" height="60"><image href="plot.png" width="80" height="60"/></svg>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-03-rel',
            documentGeneration: 'gen-w35-03-rel',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
        const svgPkg = await window.exportHTMLPackage();
        expect(svgPkg.status).toBe('ok');
        expect(svgPkg.slots).toHaveLength(1);

        await window.renderMarkdown('<svg width="80" height="60"><image href="data:image/png;base64,iVBORw0KGgo=" width="80" height="60"/></svg>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-03-data',
            documentGeneration: 'gen-w35-03-data',
        });
        const exported = window.exportHTML();
        expect(exported).not.toContain('local-md://');
        expect(exported).toContain('href="data:image/png;base64,iVBORw0KGgo="');
    });

    test('W35-04: synchronous exportHTML rejects picture when only an inactive media or unsupported type source remains', async () => {
        await window.renderMarkdown('<picture><source media="not all" srcset="small.png 1x"><img src="/docs/base.png" alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-04-media',
            documentGeneration: 'gen-w35-04-media',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        await window.renderMarkdown('<picture><source type="image/jxl" srcset="small.jxl 1x"><img src="/docs/base.png" alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-04-type',
            documentGeneration: 'gen-w35-04-type',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        // Unconditional surviving relative source requires exportHTMLPackage under standalone CSP (WR-16);
        // unconditional CSP-allowed remote source succeeds in sync exportHTML.
        await window.renderMarkdown('<picture><source srcset="small.png 1x"><img src="/docs/base.png" alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-04-rel',
            documentGeneration: 'gen-w35-04-rel',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
        const picPkg = await window.exportHTMLPackage();
        expect(picPkg.status).toBe('ok');
        expect(picPkg.slots.length).toBeGreaterThanOrEqual(1);

        await window.renderMarkdown('<picture><source srcset="https://example.com/small.png 1x"><img src="/docs/base.png" alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w35-04-ok',
            documentGeneration: 'gen-w35-04-ok',
        });
        const exported = window.exportHTML();
        expect(exported).not.toContain('local-md://');
        expect(exported).toContain('srcset="https://example.com/small.png 1x"');
    });

    test('W35-05: oversized ordinary code fence copy skips native bridge, shows explicit limit message, sets data-copy-oversized, and keeps Select Text', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const oversizedBody = 'a'.repeat(4 * 1024 * 1024 + 1);
        await window.renderMarkdown(`\`\`\`text\n${oversizedBody}\n\`\`\``, {
            context: 'app',
            showCopyButtons: true,
            documentId: 'doc-w35-05',
            documentGeneration: 'gen-w35-05',
        });
        const blockCopyMock = window.webkit!.messageHandlers!.blockCopy!.postMessage as jest.Mock;
        blockCopyMock.mockClear();

        const pre = preview.querySelector<HTMLElement>('pre')!;
        expect(pre).not.toBeNull();
        expect(lastInstalledCopyController).not.toBeNull();
        await lastInstalledCopyController!.copy(pre);
        await new Promise(resolve => setTimeout(resolve, 10));

        expect(blockCopyMock).not.toHaveBeenCalled();
        const status = preview.querySelector<HTMLElement>('.block-copy-tools [role="status"]')!;
        expect(status.textContent).toBe(rendererLabelsForLanguage('en').copyExceedsLimit);
        const failure = preview.querySelector<HTMLElement>('.block-copy-error')!;
        expect(failure).not.toBeNull();
        expect(failure.getAttribute('data-copy-oversized')).toBe('true');
        expect(failure.querySelector('button')?.textContent).toBe('Select Text');
        const recoverBtn = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn?.textContent).toBe('Open in Editor');
    });

    test('W35-06: bindReadingDocumentIdentity migrates local reading and search identities so Find result and local Back history survive reload and mode switch', async () => {
        const readingJourneyMock = window.webkit!.messageHandlers!.readingJourney!.postMessage as jest.Mock;
        const text = '# Top\n\nalpha alpha\n\n## Second\n\nDetails';

        window.setFeedbackGeneration('G', { sameDocument: false });
        await window.renderSource(text, 'default', undefined, {
            context: 'app',
            documentGeneration: 'G',
        });

        // 1. Open Find and advance to 2/2 before binding canonical documentId.
        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = 'alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/2');
        document.querySelector<HTMLButtonElement>('.search-button-next')!.click();
        expect(document.getElementById('search-match-counter')?.textContent).toBe('2/2');

        // 2. Make a local heading jump while documentId is still unbound (goes to local Back history).
        const secondRow = document.getElementById('second')!;
        expect(secondRow).not.toBeNull();
        secondRow.getBoundingClientRect = () => ({ top: 420, bottom: 440, left: 0, right: 200, width: 200, height: 20, x: 0, y: 420, toJSON: () => ({}) });
        const topRow = document.getElementById('top')!;
        topRow.getBoundingClientRect = () => ({ top: 0, bottom: 20, left: 0, right: 200, width: 200, height: 20, x: 0, y: 0, toJSON: () => ({}) });
        expect(jumpToReadingTarget(secondRow)).toBe(true);
        const backBtnBefore = document.querySelector<HTMLButtonElement>('#reading-navigation button');
        expect(backBtnBefore?.disabled).toBe(false);

        // Stale bind must fail and leave identities untouched.
        expect(window.bindReadingDocumentIdentity('D-stale', 'WRONG-GEN')).toBe(false);

        // Valid bind migrates reading + search identities from 'G' to 'D'.
        expect(window.bindReadingDocumentIdentity('D', 'G')).toBe(true);

        // Reload in Source with canonical documentId: 'D' -> preserves 2/2 and local Back entry.
        await window.renderSource(text, 'default', undefined, {
            context: 'app',
            documentId: 'D',
            documentGeneration: 'G-reload',
        });
        expect(document.getElementById('search-match-counter')?.textContent).toBe('2/2');
        expect(document.querySelector<HTMLButtonElement>('#reading-navigation button')?.disabled).toBe(false);

        // Switch to Preview with canonical documentId: 'D' -> preserves 2/2 and local Back entry.
        readingJourneyMock.mockClear();
        await window.renderMarkdown(text, {
            context: 'app',
            documentId: 'D',
            documentGeneration: 'G-preview',
        });
        expect(document.getElementById('search-match-counter')?.textContent).toBe('2/2');
        expect(document.querySelector<HTMLButtonElement>('#reading-navigation button')?.disabled).toBe(false);
    });

    test('W35-07: Find budgets materialized window by actual rendered DOM spans <= 400 across multi-node and ultra-fragmented matches', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `<p>${'a<strong>b</strong>c '.repeat(400)}</p>`;
        const engine = new SearchEngine();
        const count = engine.search('abc', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false });
        expect(count).toBe(400);

        const initialSpans = preview.querySelectorAll('.search-highlight').length;
        const initialStats = engine.getIndexStatsForTesting();
        expect(initialSpans).toBeLessThanOrEqual(400);
        expect(initialSpans).toBe(399);
        expect(initialStats.totalMappedSpansInLastWindow).toBe(initialSpans);
        expect(initialStats.fullScanCount).toBe(1);

        // Crossing into the next window stays <= 400 actual highlight spans with zero rescans.
        for (let i = 0; i < 150; i++) engine.next();
        expect(engine.getCurrentIndex()).toBe(151);
        const nextSpans = preview.querySelectorAll('.search-highlight').length;
        const nextStats = engine.getIndexStatsForTesting();
        expect(nextSpans).toBeLessThanOrEqual(400);
        expect(nextStats.totalMappedSpansInLastWindow).toBe(nextSpans);
        expect(nextStats.fullScanCount).toBe(1);
        engine.clear();

        // Single ultra-fragmented match (>450 text nodes) uses range fallback and caps DOM spans to <= 400.
        preview.innerHTML = `<p>${'<span>x</span>'.repeat(450)}</p>`;
        const fragCount = engine.search('x{450}', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false });
        expect(fragCount).toBe(1);
        const fragSpans = preview.querySelectorAll('.search-highlight').length;
        expect(fragSpans).toBe(1);
        expect(engine.getIndexStatsForTesting().totalMappedSpansInLastWindow).toBe(1);
        engine.clear();
    });

    test('W35-08: diagram theme refresh does not reopen manually collapsed blockquotes while Find is open on a hidden match', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = 'Alpha outside\n\n> Alpha inside\n\n```mermaid\ngraph TD\n  A-->B\n```';
        await window.renderMarkdown(md, {
            context: 'app',
            theme: 'default',
            documentId: 'doc-w35-08',
            documentGeneration: 'gen-w35-08',
        });

        expect(window.showSearch()).toBe(true);
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = 'Alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        document.querySelector<HTMLButtonElement>('.search-button-next')!.click();
        expect(document.getElementById('search-match-counter')?.textContent).toBe('2/2');

        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        const collapseBtn = document.querySelector<HTMLButtonElement>('#collapse-btn-container button')!;
        collapseBtn.click();
        expect(quote.style.display).toBe('none');
        expect(quote.previousElementSibling?.classList.contains('blockquote-placeholder')).toBe(true);

        window.updateTheme('dark');
        await new Promise(resolve => setTimeout(resolve, 20));
        expect(quote.style.display).toBe('none');
        expect(quote.previousElementSibling?.classList.contains('blockquote-placeholder')).toBe(true);
        expect(document.getElementById('search-match-counter')?.textContent).toBe('2/2');
    });

    test('W35-09: block copy separates definition list terms and definitions while skipping hidden children', async () => {
        const root = document.createElement('div');
        root.innerHTML = '<blockquote><dl><dt>Red</dt><dd>Stop</dd><dd>Danger</dd><dt hidden>HiddenTerm</dt><dd style="display:none">HiddenDef</dd><dt>Green</dt><dd>Go</dd></dl></blockquote>';
        document.body.appendChild(root);
        const requests: CopyRequest[] = [];
        const controller = installBlockCopy(root, 'gen-w35-09', async req => {
            requests.push(req);
            return true;
        });
        try {
            const quote = root.querySelector<HTMLElement>('blockquote')!;
            await controller.copy(quote);
            expect(requests).toHaveLength(1);
            expect(requests[0].text).toBe('Red\nStop\nDanger\nGreen\nGo');
        } finally {
            controller.dispose();
            root.remove();
        }
    });

    test('W35-10: separateMathLinks preserves structural breaks and empty anchor spans before and after a reference without creating empty links', () => {
        // Build nested <a href="#eq-x"> via DOM API (matching MathJax runtime insertion inside
        // an outer HTML <a>, which HTML5 innerHTML parsing cannot represent directly).
        const container = document.createElement('p');
        container.append('Read ');

        const outer1 = document.createElement('a');
        outer1.setAttribute('href', 'guide.md');
        const startAnchor = document.createElement('span');
        startAnchor.id = 'guide-start';
        const math1 = document.createElement('span');
        math1.className = 'flux-math';
        const innerLink1 = document.createElement('a');
        innerLink1.setAttribute('href', '#eq-x');
        innerLink1.textContent = '(A)';
        math1.appendChild(innerLink1);
        const endAnchor = document.createElement('span');
        endAnchor.id = 'guide-end';
        outer1.append(startAnchor, document.createElement('br'), math1, document.createElement('br'), endAnchor);
        container.appendChild(outer1);

        container.append(' and ');

        const outer2 = document.createElement('a');
        outer2.setAttribute('href', 'other.md');
        const em = document.createElement('em');
        em.id = 'em-split';
        const innerAnchor = document.createElement('span');
        innerAnchor.id = 'inner-anchor';
        const math2 = document.createElement('span');
        math2.className = 'flux-math';
        const innerLink2 = document.createElement('a');
        innerLink2.setAttribute('href', '#eq-x');
        innerLink2.textContent = '(A)';
        math2.appendChild(innerLink2);
        em.append(innerAnchor, document.createElement('br'), math2, ' manual');
        outer2.appendChild(em);
        container.appendChild(outer2);

        [math1, math2].forEach(f => separateMathLinks(f));

        expect(container.querySelector('#guide-start')).not.toBeNull();
        expect(container.querySelector('#guide-end')).not.toBeNull();
        expect(container.querySelector('#inner-anchor')).not.toBeNull();
        expect(container.querySelectorAll('#em-split')).toHaveLength(1);
        expect(container.querySelectorAll('br')).toHaveLength(3);
        const outerLinks = Array.from(container.querySelectorAll('a[href="guide.md"], a[href="other.md"]'));
        for (const a of outerLinks) {
            expect((a.textContent || '').trim().length).toBeGreaterThan(0);
        }
    });

    test.each<[SupportedLanguage, string]>([
        ['en', 'Find as literal text'],
        ['zh', '按纯文本查找'],
        ['de', 'Als normalen Text suchen'],
        ['fr', 'Rechercher comme texte brut'],
        ['es', 'Buscar como texto literal'],
        ['ar', 'البحث كنص حرفي'],
    ])('W35-11: invalid regex in Find sets aria-invalid/describedby and offers localized Find as literal text recovery (%s)', async (lang, expectedAction) => {
        window.__fluxLang = lang;
        document.documentElement.setAttribute('lang', lang);
        await window.renderMarkdown('Array [item] value', {
            context: 'app',
            uiLanguage: lang,
            documentId: `doc-w35-11-${lang}`,
            documentGeneration: `gen-w35-11-${lang}`,
        });

        expect(window.showSearch()).toBe(true);
        const regexBox = document.getElementById('search-regex') as HTMLInputElement;
        regexBox.checked = true;
        regexBox.dispatchEvent(new Event('change', { bubbles: true }));
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = '[';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await new Promise(resolve => setTimeout(resolve, 10));

        expect(input.getAttribute('aria-invalid')).toBe('true');
        expect(input.getAttribute('aria-describedby')).toBe('search-error-message');

        const searchContainer = document.getElementById('search-container')!;
        const recoverBtn = searchContainer.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        const reportBtn = searchContainer.querySelector<HTMLButtonElement>('[data-feedback-action="report"]')!;
        expect(recoverBtn).not.toBeNull();
        expect(reportBtn).not.toBeNull();
        expect(recoverBtn.textContent).toBe(expectedAction);

        // Activate recovery button (focus + click, matching keyboard Enter/Space activation on <button>).
        recoverBtn.focus();
        recoverBtn.click();
        await new Promise(resolve => setTimeout(resolve, 10));

        expect(regexBox.checked).toBe(false);
        expect(input.value).toBe('[');
        expect(input.hasAttribute('aria-invalid')).toBe(false);
        expect(input.getAttribute('aria-describedby')).toBe('search-match-counter');
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');
        expect(document.activeElement).toBe(input);
    });

    test('W35-12: scientific-notation 1x density (1e0x) preserves local provenance, Choose Image Folder, and local export category', async () => {
        expect(parseSrcsetDensityDescriptor('1e0x')).toBe(1);
        expect(parseSrcsetDensityDescriptor('10e-1x')).toBe(1);
        expect(parseSrcsetDensityDescriptor('0x')).toBeNull();
        expect(isValidSrcsetDescriptor('1e0x')).toBe(true);
        expect(isValidSrcsetDescriptor('0x')).toBe(false);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<img src="https://example.org/fallback.png" srcset="local.png 1e0x, local2.png 2x">', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w35-12',
            documentGeneration: 'gen-w35-12',
        });
        const img = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img, 'currentSrc', { configurable: true, get: () => '' });
        img.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 10));

        expect(img.dataset.imageProvenance).toBe('local');
        expect(img.dataset.chooseImageFolder).toBe('true');
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Choose Image Folder…');
        expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: true });
    });

    test('W35-13: Follow incremental append on BOM-prefixed math keeps copied source free of U+FEFF while preserving tail-window byte>0 control', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const initial = '\uFEFF$$x$$';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            showCopyButtons: true,
            documentId: 'doc-w35-13',
            documentGeneration: 'gen-w35-13',
        };
        await window.renderMarkdown(initial, baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, baseOpts);

        const blockCopyMock = window.webkit!.messageHandlers!.blockCopy!.postMessage as jest.Mock;
        blockCopyMock.mockClear();

        const res = await window.renderMarkdown('\n\nTail', { ...baseOpts, followAppendBase: initial.length });
        expect(res).toBeUndefined();

        const mathBlock = preview.querySelector<HTMLElement>('.math-copy-host .flux-math-source')!;
        expect(mathBlock).not.toBeNull();
        expect(lastInstalledCopyController).not.toBeNull();
        const copyPromise = lastInstalledCopyController!.copy(mathBlock);
        await new Promise(resolve => setTimeout(resolve, 10));
        expect(blockCopyMock).toHaveBeenCalledTimes(1);
        const copyReq = blockCopyMock.mock.calls[0][0];
        window.blockCopyResult(copyReq.id, copyReq.generation, true);
        await copyPromise;
        const copiedText: string = copyReq.text;
        expect(copiedText.charCodeAt(0)).toBe(36); // '$'
        expect(copiedText).toBe('$$x$$');

        // Control: tail window starting after byte zero does NOT strip U+FEFF.
        const ctrlOpts = {
            context: 'quicklook' as const,
            followFile: true,
            windowStartsAfterByteZero: true,
            documentId: 'doc-w35-13-ctrl',
            documentGeneration: 'gen-w35-13-ctrl',
        };
        await window.renderMarkdown(initial, ctrlOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, ctrlOpts);
        const ctrlRes = await window.renderMarkdown('\n\nTail', { ...ctrlOpts, followAppendBase: initial.length });
        expect(ctrlRes).toBeUndefined();
        expect(preview.textContent).toContain('Tail');
    });

    test('W35-14: Finder compact stylesheet preserves 3.8em left padding for numbered code blocks so line numbers stay inside the block across font sizes', async () => {
        const finderCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/finder-pane.css'), 'utf8');
        const hljsCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/highlight-adaptive.css'), 'utf8');

        const finderRuleMatch = /\[data-context="finder"\]\s+\.markdown-body\s+pre\.hljs\.line-numbers\s*\{[^}]*padding-left:\s*([\d.]+)em/m.exec(finderCss);
        expect(finderRuleMatch).not.toBeNull();
        const padLeftEm = Number(finderRuleMatch![1]);

        const gutterLeftMatch = /pre\.hljs\.line-numbers\s+\.code-line::before\s*\{[^}]*left:\s*(-?[\d.]+)em;\s*width:\s*([\d.]+)em/m.exec(hljsCss);
        expect(gutterLeftMatch).not.toBeNull();
        const gutterLeftEm = Number(gutterLeftMatch![1]);
        const gutterWidthEm = Number(gutterLeftMatch![2]);

        for (const fontSize of [12, 16, 24, 32]) {
            const effectivePx = fontSize * 0.9 * 0.9;
            const labelLeftInsidePre = (padLeftEm + gutterLeftEm) * effectivePx;
            const labelRightInsidePre = (padLeftEm + gutterLeftEm + gutterWidthEm) * effectivePx;
            expect(labelLeftInsidePre).toBeGreaterThan(0);
            expect(labelRightInsidePre).toBeLessThan(padLeftEm * effectivePx);
        }

        await window.renderMarkdown('```js\nconst a = 1;\nconst b = 2;\n```', {
            context: 'finder',
            fontSize: 24,
            showLineNumbers: true,
            documentId: 'doc-w35-14',
            documentGeneration: 'gen-w35-14',
        });
        const pre = document.querySelector('#markdown-preview pre.hljs.line-numbers');
        expect(pre).not.toBeNull();
        expect(document.documentElement.getAttribute('data-context')).toBe('finder');
        expect(pre!.querySelectorAll('.code-line')).toHaveLength(2);
    });

    test('W35-15: Follow incremental RTL detection preserves Arabic dir=rtl for authored .flux-math/.flux-math-source while excluding genuine rendered formulas', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const cls of ['flux-math', 'flux-math-source']) {
            const initial = `<p class="${cls}">هذا نص عربي طويل يشرح التعليمات بالتفصيل</p>\n\no`;
            const opts = {
                context: 'quicklook' as const,
                followFile: true,
                documentId: `doc-w35-15-${cls}`,
                documentGeneration: `gen-w35-15-${cls}`,
            };
            await window.renderMarkdown(initial, opts);
            expect(preview.getAttribute('dir')).toBe('rtl');
            window.setQuickLookFollow(true);
            await window.renderMarkdown(initial, opts);
            const origP = preview.querySelector(`p.${cls}`);
            expect(origP).not.toBeNull();

            const res = await window.renderMarkdown('k', { ...opts, followAppendBase: initial.length });
            expect(res).toBeUndefined();
            expect(preview.querySelector(`p.${cls}`)).toBe(origP);
            expect(preview.getAttribute('dir')).toBe('rtl');
        }

        // Control: genuine formula containing Arabic text does NOT trigger RTL on full render or Follow append.
        const mathInitial = '$$\\text{هذا نص عربي طويل يشرح التعليمات بالتفصيل}$$\n\nEnglish paragraph text';
        const mathOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w35-15-ctrl',
            documentGeneration: 'gen-w35-15-ctrl',
        };
        await window.renderMarkdown(mathInitial, mathOpts);
        expect(preview.getAttribute('dir')).not.toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(mathInitial, mathOpts);
        await window.renderMarkdown(' more English', { ...mathOpts, followAppendBase: mathInitial.length });
        expect(preview.getAttribute('dir')).not.toBe('rtl');
    });

    test('H35-08: TSV Source view >1,000 rows (<500 KiB) reports complete with no limited-preview notice in DOM or HTML export, while Preview mode and byte-truncated Source remain limited', async () => {
        const lines: string[] = [];
        for (let i = 1; i <= 1001; i++) {
            lines.push(`r${i}\tval${i}`);
        }
        lines[1000] = 'r1001\tEND_SENTINEL_1001';
        const fullTsv = lines.join('\n') + '\n';
        expect(Buffer.byteLength(fullTsv, 'utf8')).toBeLessThan(500 * 1024);

        // 1. Source view with complete (<500 KiB) 1,001-row TSV: NOT limited, NO .tsv-truncated notice.
        window.renderSource(fullTsv, 'light', undefined, { format: 'tsv', isTruncated: false });
        const sourceStatus = window.lastRenderStatus();
        expect(sourceStatus.status).toBe('completed');
        expect(sourceStatus.tsvLimited).toBe(false);
        expect(sourceStatus.tsvTruncated).toBe(false);
        expect(document.querySelector('#markdown-preview .tsv-truncated')).toBeNull();
        expect(document.querySelector('#markdown-preview pre')?.textContent).toContain('END_SENTINEL_1001');

        const { exportDocumentHTML } = await import('../src/html-export');
        const exportedComplete = exportDocumentHTML();
        expect(exportedComplete).toContain('END_SENTINEL_1001');
        expect(exportedComplete).not.toContain('tsv-truncated');

        // 2. Source view with byte-truncated (>500 KiB) TSV: truncated notice MUST appear in DOM and HTML export.
        window.renderSource(fullTsv, 'light', undefined, { format: 'tsv', isTruncated: true });
        const truncSourceStatus = window.lastRenderStatus();
        expect(truncSourceStatus.tsvLimited).toBe(false);
        expect(truncSourceStatus.tsvTruncated).toBe(true);
        expect(document.querySelector('#markdown-preview .tsv-truncated')).not.toBeNull();
        const exportedTruncated = exportDocumentHTML();
        expect(exportedTruncated).toContain('tsv-truncated');

        // 3. Preview mode with 1,001-row TSV: table limit STILL applies (tsvLimited === true).
        await window.renderMarkdown(fullTsv, { format: 'tsv', isTruncated: false });
        const previewStatus = window.lastRenderStatus();
        expect(previewStatus.status).toBe('completed');
        expect(previewStatus.tsvLimited).toBe(true);
        expect(previewStatus.tsvTruncated).toBe(false);
        expect(document.querySelector('#markdown-preview .tsv-truncated')).not.toBeNull();
    });
});
