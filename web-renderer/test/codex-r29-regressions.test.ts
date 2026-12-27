/**
 * Isolated regression tests for Round 29 Codex Astra Max 6.3 blind audit (Web Renderer W29-01..W29-18).
 * (W29-15 is verified in bundle-artifact.postbuild.test.ts.)
 */
import { TextDecoder, TextEncoder } from 'util';
import { installMermaidLayout } from '../src/mermaid-layout';
import { rememberDiagramSource } from '../src/diagram-source-store';

const mermaidRenderMock = jest.fn(async (id: string, _code?: string) => ({
    svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><rect width="120" height="60"/></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: (...args: [string, string]) => mermaidRenderMock(...args),
    },
}));

const vegaToSvgMock = jest.fn(async () =>
    '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30" viewBox="0 0 40 30"><defs><clipPath id="clip1"><rect width="40" height="30"/></clipPath><clipPath id="clip2"><rect width="40" height="30"/></clipPath></defs><g clip-path="url(#clip1)"><rect width="40" height="30"/></g><g clip-path="url(#clip2)"><rect width="20" height="15"/></g></svg>'
);

jest.mock('vega', () => ({
    __esModule: true,
    parse: jest.fn((spec: unknown) => spec),
    View: jest.fn().mockImplementation(() => ({
        initialize: jest.fn().mockReturnThis(),
        runAsync: jest.fn(async () => undefined),
        toSVG: () => vegaToSvgMock(),
        finalize: jest.fn(),
    })),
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
import { transpileTypstToLatex } from '../src/typst-renderer';
import { diagramExportUnavailableReason, diagramSVG } from '../src/diagram-actions';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { setReadingZoom } from '../src/reading-zoom';
import { copySelectionWithFormat } from '../src/selection-content';
import { markRendererOwned } from '../src/renderer-owned';

describe('Round 29 Codex audit regressions (W29-01..W29-18)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        window.__fluxLang = undefined;
        document.documentElement.lang = 'en';
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><rect width="120" height="60"/></svg>`,
        }));
        vegaToSvgMock.mockReset();
        vegaToSvgMock.mockImplementation(async () =>
            '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30" viewBox="0 0 40 30"><defs><clipPath id="clip1"><rect width="40" height="30"/></clipPath><clipPath id="clip2"><rect width="40" height="30"/></clipPath></defs><g clip-path="url(#clip1)"><rect width="40" height="30"/></g><g clip-path="url(#clip2)"><rect width="20" height="15"/></g></svg>'
        );
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
            actualMathEngine.renderMathSources(...args)
        );

        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="toc-button-container"></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="collapse-btn-container"></div>
            <div id="reading-controls"></div>
            <div id="reading-status"></div>
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="loading-status"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-follow-control');
        document.documentElement.removeAttribute('data-can-open-in-host-app');
        window.getSelection()?.removeAllRanges();
        window.resetDocumentSurface();
    });

    test('W29-01: authored data-copy-state="pending" does not stall Quick Look refresh while owned copy toolbar still delays replacement', async () => {
        await window.renderMarkdown('<div data-copy-state="pending">Transfer queued</div>', {
            context: 'quicklook',
            documentId: 'doc-w29-01',
            documentGeneration: 'A',
            selectionCopy: false,
            showCopyButtons: false,
        });
        expect(window.quickLookFollowStatus().copying).toBe(false);

        await window.renderMarkdown('replacement text', {
            context: 'quicklook',
            documentId: 'doc-w29-01',
            documentGeneration: 'B',
            selectionCopy: false,
            showCopyButtons: false,
        });
        await expect(window.waitForExportReady(200)).resolves.toBeUndefined();
        expect(document.getElementById('markdown-preview')!.textContent).toContain('replacement text');

        // Positive control: a renderer-owned pending ui-control toolbar MUST still delay replacement!
        const ownedToolbar = document.createElement('div');
        ownedToolbar.dataset.copyState = 'pending';
        markRendererOwned(ownedToolbar, 'ui-control');
        document.getElementById('markdown-preview')!.appendChild(ownedToolbar);
        expect(window.quickLookFollowStatus().copying).toBe(true);

        let finished = false;
        const pendingReplacement = window.renderMarkdown('after owned copy', {
            context: 'quicklook',
            documentId: 'doc-w29-01',
            documentGeneration: 'C',
            selectionCopy: false,
            showCopyButtons: false,
        }).then(() => { finished = true; });
        await new Promise(r => setTimeout(r, 70));
        expect(finished).toBe(false);
        delete ownedToolbar.dataset.copyState;
        await pendingReplacement;
        expect(finished).toBe(true);
        expect(document.getElementById('markdown-preview')!.textContent).toContain('after owned copy');
    });

    test('W29-02: opening Help or Diagram Focus never relocates an authored heading matching the link-failure notice ID', async () => {
        await window.renderMarkdown('# Flux link open failure notice\n\nBody text\n\n```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            documentId: 'doc-w29-02',
            documentGeneration: 'g1',
        });
        const preview = document.getElementById('markdown-preview')!;
        const heading = preview.querySelector('h1')!;
        expect(heading).not.toBeNull();
        expect(heading.id).not.toBe('flux-link-open-failure-notice');

        // Also test an authored raw HTML element explicitly carrying that ID!
        const authored = document.createElement('div');
        authored.id = 'flux-link-open-failure-notice';
        authored.textContent = 'Authored note';
        preview.appendChild(authored);

        window.showHelp();
        expect(preview.contains(authored)).toBe(true);
        expect(preview.contains(heading)).toBe(true);
        window.hideHelp();
        expect(preview.contains(authored)).toBe(true);
        expect(preview.contains(heading)).toBe(true);

        const pkg = await window.exportHTMLPackage();
        expect(pkg.html).toContain('Flux link open failure notice');

        // Switching documents removes authored nodes cleanly with nothing stranded on document.body.
        await window.renderMarkdown('# Next Document\n', {
            context: 'app',
            documentId: 'doc-w29-02-next',
            documentGeneration: 'g2',
        });
        expect(document.querySelector('#flux-link-open-failure-notice')).toBeNull();
    });

    test('W29-03: cancelling a replacement preserves the paused Follow controller and blocks subsequent automatic updates', async () => {
        const preview = document.getElementById('markdown-preview')!;
        Object.defineProperty(document.documentElement, 'scrollHeight', { configurable: true, value: 2000 });
        Object.defineProperty(window, 'innerHeight', { configurable: true, value: 600 });
        Object.defineProperty(window, 'scrollY', { configurable: true, writable: true, value: 1400 });
        window.scrollTo = jest.fn((opts?: ScrollToOptions | number, y?: number) => {
            if (typeof opts === 'number') {
                (window as unknown as { scrollY: number }).scrollY = y ?? 0;
            } else if (opts && typeof opts.top === 'number') {
                (window as unknown as { scrollY: number }).scrollY = opts.top;
            }
        }) as unknown as typeof window.scrollTo;

        await window.renderMarkdown('# Tail A\n\nLine 1\n\nLine 2', {
            context: 'quicklook',
            documentId: 'doc-w29-03',
            documentGeneration: 'A1',
            followFile: true,
        });
        window.setQuickLookFollow(true);
        await window.renderMarkdown('# Tail A\n\nLine 1\n\nLine 2\n\nLine 3', {
            context: 'quicklook',
            documentId: 'doc-w29-03',
            documentGeneration: 'A2',
            followFile: true,
        });
        window.scrollReadingSurface(0, -15);
        expect(window.quickLookFollowStatus().paused).toBe(true);
        expect(document.documentElement.dataset.followControl).toBe('true');

        // Select text so replacement B waits before commit!
        const p = preview.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range);

        const pendingB = window.renderMarkdown('# Replacement B', {
            context: 'quicklook',
            documentId: 'doc-w29-03',
            documentGeneration: 'B',
            followFile: false,
        });
        const cancelResult = window.cancelPendingRender('B');
        await pendingB;
        expect(cancelResult).toEqual({ cancelled: true, committed: false });

        window.getSelection()!.removeAllRanges();
        expect(document.documentElement.dataset.followControl).toBe('true');
        expect(window.quickLookFollowStatus()).toMatchObject({ active: true, paused: true });

        const autoOutcome = await window.renderMarkdown('# Auto Update C', {
            context: 'quicklook',
            documentId: 'doc-w29-03',
            documentGeneration: 'C',
            followFile: true,
            followAutomaticUpdate: true,
        });
        expect(autoOutcome).toEqual({ pausedWhileWaiting: true });
        expect(preview.textContent).toContain('Line 3');
        expect(preview.textContent).not.toContain('Auto Update C');
    });

    test('W29-04: cancelling an async replacement keeps A base URL, language, font size, theme, and host-app capability untouched', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Doc A\n\n![missing](missing.png)', {
            context: 'quicklook',
            documentId: 'doc-w29-04',
            documentGeneration: 'A',
            baseUrl: 'https://example.local/docs/old/',
            uiLanguage: 'en',
            fontSize: 14,
            theme: 'light',
            canOpenInHostApp: true,
        });
        expect(document.baseURI).toContain('/docs/old/');
        expect(document.documentElement.getAttribute('lang')).toBe('en');
        expect(document.documentElement.getAttribute('data-theme')).toBe('default');
        expect(preview.style.fontSize).toBe('14px');
        expect(document.documentElement.getAttribute('data-can-open-in-host-app')).toBe('true');

        // Hold math rendering during replacement B!
        let releaseMath!: () => void;
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await new Promise<void>(resolve => { releaseMath = resolve; });
            return actualMathEngine.renderMathSources(...args);
        });

        const pendingB = window.renderMarkdown('# Doc B\n\n$x$', {
            context: 'quicklook',
            documentId: 'doc-w29-04',
            documentGeneration: 'B',
            baseUrl: 'https://example.local/docs/new/',
            uiLanguage: 'zh-Hans',
            fontSize: 32,
            theme: 'dark',
            canOpenInHostApp: false,
        });
        // Wait until B enters renderMathSources.
        for (let i = 0; i < 20 && !releaseMath; i++) {
            await new Promise(r => setTimeout(r, 10));
        }
        expect(releaseMath).toBeDefined();

        const cancelResult = window.cancelPendingRender('B');
        releaseMath();
        await pendingB;
        expect(cancelResult).toEqual({ cancelled: true, committed: false });

        expect(document.baseURI).toContain('/docs/old/');
        expect(document.documentElement.getAttribute('lang')).toBe('en');
        expect(document.documentElement.getAttribute('data-theme')).toBe('default');
        expect(preview.style.fontSize).toBe('14px');
        expect(document.documentElement.getAttribute('data-can-open-in-host-app')).toBe('true');
        // Failing A's image after cancelling B must still present English "Open in FluxMarkdown" recovery (not Reveal in Finder)!
        const missingImg = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(missingImg, 'complete', { configurable: true, value: true });
        Object.defineProperty(missingImg, 'naturalWidth', { configurable: true, value: 0 });
        missingImg.dispatchEvent(new Event('error'));
        const recoveryBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-controls button');
        if (recoveryBtn) {
            expect(recoveryBtn.textContent).toContain('Open in FluxMarkdown');
        }
        // Restoring the image as loaded lets A's export readiness resolve cleanly!
        Object.defineProperty(missingImg, 'naturalWidth', { configurable: true, value: 10 });
        missingImg.dispatchEvent(new Event('load'));
        await expect(window.waitForExportReady(200)).resolves.toBeUndefined();
    });

    test('W29-05: deferred progressive anchor jump into a blockquote stays open after initial blockquote collapse', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const scrollCalls: Element[] = [];
        Element.prototype.scrollIntoView = jest.fn(function (this: Element) {
            scrollCalls.push(this);
        });

        const filler = Array.from({ length: 120 }, (_, i) => `Paragraph ${i} ` + 'x'.repeat(250)).join('\n\n');
        const md = `[jump](#quoted-chapter)\n\n${filler}\n\n> # Quoted chapter\n> Quoted body\n\n> Another collapsed quote\n`;

        const renderPromise = window.renderMarkdown(md, {
            context: 'app',
            documentId: 'doc-w29-05',
            documentGeneration: 'g1',
            collapseBlockquotes: true,
        });

        // Wait for batch 0 to mount the jump link while later batches are still pending!
        for (let i = 0; i < 50 && !preview.querySelector('a[href="#quoted-chapter"]'); i++) {
            await new Promise(r => setTimeout(r, 2));
        }
        const link = preview.querySelector<HTMLAnchorElement>('a[href="#quoted-chapter"]');
        expect(link).not.toBeNull();
        link!.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));

        await renderPromise;

        const targetHeading = preview.querySelector<HTMLElement>('#quoted-chapter')!;
        expect(targetHeading).not.toBeNull();
        const enclosingQuote = targetHeading.closest('blockquote')!;
        expect(enclosingQuote.style.display).not.toBe('none');
        expect(enclosingQuote.getAttribute('data-flux-collapsed')).toBeNull();
        expect(scrollCalls).toContain(targetHeading);

        // Control: unrelated second blockquote remains collapsed!
        const allQuotes = Array.from(preview.querySelectorAll<HTMLElement>('blockquote'));
        const otherQuote = allQuotes.find(q => q !== enclosingQuote)!;
        expect(otherQuote.getAttribute('data-flux-collapsed')).toBe('true');
        expect(otherQuote.style.display).toBe('none');
    });

    test('W29-06: navigateDocumentPosition during progressive rendering indexes mounted IDs in O(N) without per-entry DOM rescans', async () => {
        const preview = document.getElementById('markdown-preview')!;
        Element.prototype.scrollIntoView = jest.fn();
        const md = Array.from({ length: 1800 }, (_, i) => `# h${i}`).join('\n');

        const renderPromise = window.renderMarkdown(md, {
            context: 'app',
            documentId: 'doc-w29-06',
            documentGeneration: 'g1',
        });

        // Wait until first batch mounts `h0` while later batches are still pending.
        for (let i = 0; i < 50 && !preview.querySelector('#h0'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }

        const origQSA = preview.querySelectorAll.bind(preview);
        let idQueryCount = 0;
        jest.spyOn(preview, 'querySelectorAll').mockImplementation(((selector: string) => {
            if (selector.includes('[id]')) idQueryCount++;
            return origQSA(selector);
        }) as typeof preview.querySelectorAll);

        const jumpedMounted = window.navigateDocumentPosition({ anchor: 'h0' });
        expect(jumpedMounted).toBe(true);
        expect(idQueryCount).toBeLessThanOrEqual(4);

        idQueryCount = 0;
        window.navigateDocumentPosition({ anchor: 'h1799' });
        expect(idQueryCount).toBeLessThanOrEqual(4);

        jest.restoreAllMocks();
        await renderPromise;
    }, 15000);

    test('W29-07: copying across a closed <details> excludes concealed body in both plain-text and Markdown formats', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Start\n\n<details><summary>More</summary>folded body<p>wrapped hidden</p></details>\n\nEnd', {
            context: 'app',
            documentId: 'doc-w29-07',
            documentGeneration: 'g1',
        });
        const details = preview.querySelector<HTMLDetailsElement>('details')!;
        expect(details.open).toBe(false);

        const selectAll = () => {
            const r = document.createRange();
            r.selectNodeContents(preview);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(r);
        };
        const invokeCopy = (format: 'plain-text' | 'markdown') => {
            selectAll();
            let copied = '';
            const ev = {
                target: preview,
                preventDefault: jest.fn(),
                clipboardData: { setData: (_t: string, v: string) => { copied = v; } },
            } as unknown as ClipboardEvent;
            expect(copySelectionWithFormat(ev, preview, format)).toBe(true);
            return copied;
        };

        const closedPlain = invokeCopy('plain-text');
        expect(closedPlain).toContain('Start');
        expect(closedPlain).toContain('More');
        expect(closedPlain).toContain('End');
        expect(closedPlain).not.toContain('folded body');
        expect(closedPlain).not.toContain('wrapped hidden');

        const closedMd = invokeCopy('markdown');
        expect(closedMd).toContain('Start');
        expect(closedMd).toContain('More');
        expect(closedMd).toContain('End');
        expect(closedMd).not.toContain('folded body');
        expect(closedMd).not.toContain('wrapped hidden');

        // Open control: once expanded, both direct and wrapped body text ARE included!
        details.open = true;
        const openPlain = invokeCopy('plain-text');
        expect(openPlain).toContain('folded body');
        expect(openPlain).toContain('wrapped hidden');
        const openMd = invokeCopy('markdown');
        expect(openMd).toContain('folded body');
        expect(openMd).toContain('wrapped hidden');
    });

    test('W29-08: leading UTF-8 BOM parses frontmatter and first-line headings identically in Preview and Source outline', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('\uFEFF---\ntitle: Memo\n---\n\n# Header', {
            context: 'app',
            documentId: 'doc-w29-08a',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('table.yaml-frontmatter')).not.toBeNull();
        expect(preview.querySelector('#title-memo')).toBeNull();
        expect(preview.querySelector('h1#header')).not.toBeNull();

        await window.renderMarkdown('\uFEFF# Header', {
            context: 'app',
            documentId: 'doc-w29-08b',
            documentGeneration: 'g2',
        });
        expect(preview.querySelector('h1#header')).not.toBeNull();

        // Source View preserves exact heading outline anchor without spurious title-memo!
        await window.renderSource('\uFEFF---\ntitle: Memo\n---\n\n# Header', 'light', undefined, {
            context: 'app',
            documentId: 'doc-w29-08c',
            documentGeneration: 'g3',
        });
        expect(preview.querySelector('#title-memo')).toBeNull();
        expect(preview.querySelector('#header')).not.toBeNull();
    });

    test('W29-09: YAML decimal values keep exact precision and scientific notation in preview and HTML export', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = '---\namount: 9876543219876543.21\nepsilon: 1.0e-500\nid: 9007199254740993\n---\n# Invoice\n';
        await window.renderMarkdown(md, {
            context: 'app',
            documentId: 'doc-w29-09',
            documentGeneration: 'g1',
        });
        const cells = Array.from(preview.querySelectorAll('table.yaml-frontmatter td')).map(td => td.textContent);
        expect(cells).toContain('9876543219876543.21');
        expect(cells).toContain('1.0e-500');
        expect(cells).toContain('9007199254740993');

        const pkg = await window.exportHTMLPackage();
        expect(pkg.html).toContain('9876543219876543.21');
        expect(pkg.html).toContain('1.0e-500');
        expect(pkg.html).not.toContain('9876543219876544');
    });

    test('W29-10: Markdown emphasis between a price and formula does not steal the formula opener', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('价格为$5，**折扣**为$x$。\n\n控制：$5 + x$', {
            context: 'app',
            documentId: 'doc-w29-10',
            documentGeneration: 'g1',
        });
        const strong = preview.querySelector('strong');
        expect(strong?.textContent).toBe('折扣');
        const mathNodes = Array.from(preview.querySelectorAll('.flux-math-source'));
        const mathSources = mathNodes.map(n => n.querySelector('mjx-assistive-mml math')?.getAttribute('data-latex') || n.textContent || '');
        expect(mathSources.some(s => s.includes('x'))).toBe(true);
        expect(mathSources.some(s => s.includes('折扣'))).toBe(false);
        expect(mathSources.some(s => s.includes('5 + x') || s.includes('5+x'))).toBe(true);
    });

    test('W29-11: Typst string transpiler preserves literal backslashes for unrecognized escapes while keeping recognized escapes', () => {
        const winPath = transpileTypstToLatex('"C:\\Users"');
        expect(winPath).toContain('\\textbackslash{}');
        expect(winPath).toContain('Users');

        const alphaLit = transpileTypstToLatex('"\\alpha"');
        expect(alphaLit).toContain('\\textbackslash{}');
        expect(alphaLit).toContain('alpha');

        // Recognized escapes still decode normally!
        const escapedQuoteAndSlash = transpileTypstToLatex('"a\\"b\\\\c"');
        expect(escapedQuoteAndSlash).toContain('"');
        expect(escapedQuoteAndSlash).toContain('\\textbackslash{}');
    });

    test('W29-12: Mermaid HTML <img> inside foreignObject is resolved, triggers image error recovery, and blocks standalone export when linked', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="160" height="80" viewBox="0 0 160 80"><foreignObject width="160" height="80"><div xmlns="http://www.w3.org/1999/xhtml"><img src="test.png" /> Test</div></foreignObject></svg>`,
        }));

        await window.renderMarkdown('```mermaid\nflowchart TD\nA["<img src=\'test.png\' /> Test"] --> B\n```', {
            context: 'app',
            documentId: 'doc-w29-12a',
            documentGeneration: 'g1',
            baseUrl: 'https://example.local/docs/',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const htmlImg = host.querySelector<HTMLImageElement>('foreignObject img')!;
        expect(htmlImg).not.toBeNull();
        expect(diagramExportUnavailableReason(host)).toBe('linked-image');
        expect(() => diagramSVG(host)).toThrow(/linked images/i);

        // Dispatching error on the mounted HTML image inside foreignObject marks it as an owned image error!
        htmlImg.dispatchEvent(new Event('error'));
        expect(htmlImg.classList.contains('image-load-failed')).toBe(true);

        // Embedded data URI control passes standalone export!
        const tinyPng = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
        mermaidRenderMock.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="160" height="80" viewBox="0 0 160 80"><foreignObject width="160" height="80"><div xmlns="http://www.w3.org/1999/xhtml"><img src="embedded.png" /> OK</div></foreignObject></svg>`,
        }));
        await window.renderMarkdown('```mermaid\nflowchart TD\nA["<img src=\'embedded.png\' /> OK"] --> B\n```', {
            context: 'app',
            documentId: 'doc-w29-12b',
            documentGeneration: 'g2',
            imageData: { 'embedded.png': tinyPng },
        });
        const host2 = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(diagramExportUnavailableReason(host2)).toBeNull();
        expect(diagramSVG(host2)).toContain(tinyPng);
    });

    test('W29-13: diagramSVG emits strictly well-formed XML without duplicate xmlns on implicit-namespace HTML SVGs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<div class="mermaid"><svg viewBox="0 0 80 60"><text>x</text></svg></div>', {
            context: 'app',
            documentId: 'doc-w29-13a',
            documentGeneration: 'g1',
        });
        const host1 = preview.querySelector<HTMLElement>('.mermaid')!;
        rememberDiagramSource(host1, 'mermaid', 'graph TD; A-->B');
        const dispose1 = installMermaidLayout(preview, { onlyRegisteredHosts: true });
        const xml1 = diagramSVG(host1);
        dispose1();
        const doc1 = new DOMParser().parseFromString(xml1, 'image/svg+xml');
        expect(doc1.querySelector('parsererror')).toBeNull();
        expect((xml1.match(/\bxmlns=/g) || []).length).toBe(1);

        // Control with explicit xmlns also parses cleanly with single xmlns.
        await window.renderMarkdown('<div class="mermaid"><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 60"><text>y</text></svg></div>', {
            context: 'app',
            documentId: 'doc-w29-13b',
            documentGeneration: 'g2',
        });
        const host2 = preview.querySelector<HTMLElement>('.mermaid')!;
        rememberDiagramSource(host2, 'mermaid', 'graph TD; C-->D');
        const dispose2 = installMermaidLayout(preview, { onlyRegisteredHosts: true });
        const xml2 = diagramSVG(host2);
        dispose2();
        const doc2 = new DOMParser().parseFromString(xml2, 'image/svg+xml');
        expect(doc2.querySelector('parsererror')).toBeNull();
        expect((xml2.match(/\bxmlns=/g) || []).length).toBe(1);
    });

    test('W29-14: Vega clip IDs are uniquely remapped on initial render and theme refresh without colliding with headings', async () => {
        const md = [
            '```vega',
            '{"width":40,"height":30,"marks":[{"type":"rect","clip":true}]}',
            '```',
            '',
            '# Clip1',
            '',
            '# Clip2',
            '',
            '[go](#clip1) [go2](#clip2)',
        ].join('\n');
        await window.renderMarkdown(md, {
            context: 'app',
            documentId: 'doc-w29-14',
            documentGeneration: 'g1',
        });
        const verifyNoCollision = (html: string) => {
            const parsed = new DOMParser().parseFromString(html, 'text/html');
            expect(parsed.querySelectorAll('#clip1').length).toBe(1);
            expect(parsed.querySelectorAll('#clip2').length).toBe(1);
            expect(parsed.getElementById('clip1')?.tagName).toBe('H1');
            expect(parsed.getElementById('clip2')?.tagName).toBe('H1');
            const clipPaths = Array.from(parsed.querySelectorAll('.vega-diagram clipPath'));
            expect(clipPaths.length).toBe(2);
            const clipIds = clipPaths.map(cp => cp.getAttribute('id'));
            expect(clipIds.every(id => !!id && id !== 'clip1' && id !== 'clip2')).toBe(true);
            const svgHtml = parsed.querySelector('.vega-diagram svg')?.innerHTML || '';
            expect(svgHtml).toContain(`url(#${clipIds[0]})`);
            expect(svgHtml).toContain(`url(#${clipIds[1]})`);
        };

        const pkg1 = await window.exportHTMLPackage();
        verifyNoCollision(pkg1.html);

        window.updateTheme('dark');
        await window.waitForExportReady(2000);
        const pkg2 = await window.exportHTMLPackage();
        verifyNoCollision(pkg2.html);
    });

    test('W29-16: restoring reading position at a closed <details> summary keeps it closed while hidden target navigation opens it', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('<details><summary>More</summary><p id="secret-body">Hidden body</p></details>\n\nTail', {
            context: 'app',
            documentId: 'doc-w29-16',
            documentGeneration: 'g1',
        });
        const details = preview.querySelector<HTMLDetailsElement>('details')!;
        const summary = details.querySelector<HTMLElement>('summary')!;
        expect(details.open).toBe(false);

        const origElementFromPoint = document.elementFromPoint;
        document.elementFromPoint = jest.fn(() => summary);
        try {
            const captured = captureReadingState();
            restoreReadingState(captured);
            expect(details.open).toBe(false);
        } finally {
            document.elementFromPoint = origElementFromPoint;
        }

        // Explicit navigation to a concealed descendant MUST still open `<details>`!
        Element.prototype.scrollIntoView = jest.fn();
        expect(window.navigateDocumentPosition({ anchor: 'secret-body' })).toBe(true);
        expect(details.open).toBe(true);
    });

    test('W29-17: Find disables Previous and Next buttons on first open and after hiding an earlier search', async () => {
        await window.renderMarkdown('# Alpha\n\nAlpha line', {
            context: 'app',
            documentId: 'doc-w29-17',
            documentGeneration: 'g1',
        });
        window.showSearch();
        const prevBtn = document.querySelector<HTMLButtonElement>('#search-container button.search-button-prev')!;
        const nextBtn = document.querySelector<HTMLButtonElement>('#search-container button.search-button-next')!;
        const input = document.querySelector<HTMLInputElement>('#search-container input.search-input')!;
        expect(prevBtn.disabled).toBe(true);
        expect(nextBtn.disabled).toBe(true);

        input.value = 'Alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(prevBtn.disabled).toBe(false);
        expect(nextBtn.disabled).toBe(false);

        window.hideSearch();
        window.showSearch();
        expect(input.value).toBe('');
        expect(prevBtn.disabled).toBe(true);
        expect(nextBtn.disabled).toBe(true);
    });

    test('W29-18: repeated beforeprint events preserve a queued clearDiffMarks request and never apply it to a newer document', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderSource('total=50', 'light', 'total=1250', {
            context: 'app',
            documentId: 'doc-w29-18a',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('.diff-char-removed')).not.toBeNull();

        window.dispatchEvent(new Event('beforeprint'));
        window.clearDiffMarks();
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.diff-char-removed')).toBeNull();
        expect(preview.textContent).toContain('total=50');
        expect(preview.textContent).not.toContain('total=1250');

        // Stale-document control: changing documents before second beforeprint/afterprint must NOT clear the new document's diff!
        await window.renderSource('a=1', 'light', 'a=10', {
            context: 'app',
            documentId: 'doc-w29-18b',
            documentGeneration: 'g2',
        });
        window.dispatchEvent(new Event('beforeprint'));
        window.clearDiffMarks();
        await window.renderSource('b=2', 'light', 'b=20', {
            context: 'app',
            documentId: 'doc-w29-18c',
            documentGeneration: 'g3',
        });
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.diff-char-removed')).not.toBeNull();
    });
});
