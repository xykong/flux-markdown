/**
 * Round 34 Web Renderer regression tests (W-01..W-17).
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

const renderTypstBlockMock = jest.fn(async (_src: string) => {
    throw new Error('typst syntax failure near $');
});

jest.mock('../src/typst-renderer', () => ({
    __esModule: true,
    renderTypstBlock: (...args: unknown[]) => (renderTypstBlockMock as (...a: unknown[]) => unknown)(...args),
}));

import MarkdownIt from 'markdown-it';
import footnote from 'markdown-it-footnote';
import { installMathSyntax } from '../src/math-syntax';
import { SearchEngine } from '../src/search';
import {
    canExportDiagramHost,
    diagramActionResult,
    diagramExportUnavailableReason,
    diagramSVG,
    requestDiagramAction,
    svgHasUnembeddedLinkedImages,
} from '../src/diagram-actions';
import { CopyRequest, installBlockCopy } from '../src/block-copy';
import { installLinkStatusBar } from '../src/link-status-bar';
import { HelpOverlay } from '../src/help-overlay';
import { rendererLabelsForLanguage, SupportedLanguage } from '../src/renderer-strings';

function setupDom(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="markdown-preview"></div>
        <div id="search-container"></div>
        <div id="toc-sidebar"><div id="toc-content"></div></div>
        <div id="reading-status"></div>
        <div id="link-status-bar"></div>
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

describe('Round 34 Web Renderer regressions (W-01..W-17)', () => {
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
        window.resetDocumentSurface?.();
    });

    test('W34-01: synchronous exportHTML rejects img+srcset and picture+source when local cleanup removes the last usable URL while allowing surviving relative fallback', async () => {
        await window.renderMarkdown('<img alt="Cover" src="/docs/b.png" srcset="/docs/a.png 1x">', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-01-img',
            documentGeneration: 'gen-w34-01-img',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        await window.renderMarkdown('<picture><source srcset="/docs/cover.png 1x"><img alt="Cover"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-01-pic',
            documentGeneration: 'gen-w34-01-pic',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);

        // Surviving CSP-allowed remote/data fallback succeeds without leaking machine paths,
        // while a sole unembedded relative fallback directs callers to exportHTMLPackage (WR-16).
        await window.renderMarkdown('<picture><source srcset="/docs/cover.png 1x"><img alt="Cover" src="fallback.png"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-01-rel',
            documentGeneration: 'gen-w34-01-rel',
        });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
        const relPkg = await window.exportHTMLPackage();
        expect(relPkg.status).toBe('ok');
        expect(relPkg.slots.length).toBeGreaterThanOrEqual(1);

        await window.renderMarkdown('<picture><source srcset="/docs/cover.png 1x"><img alt="Cover" src="https://example.com/fallback.png"></picture>', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-01-remote',
            documentGeneration: 'gen-w34-01-remote',
        });
        const exported = window.exportHTML();
        expect(exported).not.toContain('local-md://');
        expect(exported).toContain('src="https://example.com/fallback.png"');
    });

    test('W34-02: failed in-budget truncated YAML copy exposes complete stored YAML via Select Text with line numbers on and off', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const yamlPayload = `notes: ${'a'.repeat(270_000)}\nlast: end-marker`;
        const md = `---\n${yamlPayload}\n---\n\n# Body\n`;

        for (const showLineNumbers of [false, true]) {
            await window.renderMarkdown(md, {
                context: 'app',
                documentId: `doc-w34-02-${showLineNumbers}`,
                documentGeneration: `gen-w34-02-${showLineNumbers}`,
                showLineNumbers,
                showCopyButtons: false,
            });
            const fmPre = preview.querySelector<HTMLElement>('pre[data-frontmatter-truncated="true"]')!;
            expect(fmPre).not.toBeNull();
            expect(fmPre.textContent).not.toContain('end-marker');

            const failingSend = jest.fn(async (_req: CopyRequest) => false);
            const controller = installBlockCopy(preview, `gen-w34-02-${showLineNumbers}`, failingSend);
            try {
                await controller.copy(fmPre);
                expect(failingSend).toHaveBeenCalledTimes(1);
                expect(failingSend.mock.calls[0]?.[0]?.text).toBe(yamlPayload);

                const failure = preview.querySelector<HTMLElement>('.block-copy-error')!;
                expect(failure).not.toBeNull();
                const textarea = failure.querySelector<HTMLTextAreaElement>('.math-copy-source')!;
                expect(textarea).not.toBeNull();
                expect(textarea.readOnly).toBe(true);
                expect(textarea.value).toBe(yamlPayload);
                expect(textarea.value).toContain('last: end-marker');

                const selectSpy = jest.spyOn(textarea, 'select');
                const selectBtn = failure.querySelector<HTMLButtonElement>('button')!;
                selectBtn.click();
                expect(selectSpy).toHaveBeenCalled();
            } finally {
                controller.dispose();
            }
        }
    });

    test('W34-03: Quick Look document B does not inherit document A Follow toggle after different-document announcement or direct identity switch, while fresh toggle before mount applies', async () => {
        await window.renderMarkdown('Line A\n'.repeat(20), {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w34-03-A',
            documentGeneration: 'gen-w34-03-A',
        });
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().active).toBe(true);

        // Case 1: setFeedbackGeneration(gen-B, { sameDocument: false }) clears A's Follow state.
        window.setFeedbackGeneration('gen-w34-03-B', { sameDocument: false });
        expect(window.quickLookFollowStatus().active).toBe(false);

        (window.scrollTo as jest.Mock).mockClear();
        Object.defineProperty(document.documentElement, 'scrollHeight', { configurable: true, value: 3800 });
        Object.defineProperty(window, 'innerHeight', { configurable: true, value: 600 });
        await window.renderMarkdown('Line B\n'.repeat(80), {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w34-03-B',
            documentGeneration: 'gen-w34-03-B',
        });
        expect(window.quickLookFollowStatus().active).toBe(false);
        expect((window.scrollTo as jest.Mock).mock.calls.some(args => args[1] === 3200)).toBe(false);

        // Case 2: Direct identity switch from B (Follow on) -> C does not leak Follow into C.
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().active).toBe(true);
        await window.renderMarkdown('Line C\n'.repeat(20), {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w34-03-C',
            documentGeneration: 'gen-w34-03-C',
        });
        expect(window.quickLookFollowStatus().active).toBe(false);

        // Case 3: Fresh toggle received AFTER different-document announcement BEFORE D mounts still applies to D.
        window.setFeedbackGeneration('gen-w34-03-D', { sameDocument: false });
        window.setQuickLookFollow(true);
        expect(window.quickLookFollowStatus().active).toBe(true);
        await window.renderMarkdown('Line D\n'.repeat(20), {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-w34-03-D',
            documentGeneration: 'gen-w34-03-D',
        });
        expect(window.quickLookFollowStatus().active).toBe(true);
    });

    test('W34-04: oversized diagram recovery surfaces accessible fallback when errorFeedback bridge is missing or throws, and Retry retries recover without triggering report', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            documentId: 'doc-w34-04',
            documentGeneration: 'gen-w34-04',
        });
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const svg = host.querySelector<SVGSVGElement>('svg')!;
        const desc = document.createElementNS('http://www.w3.org/2000/svg', 'desc');
        desc.textContent = 'x'.repeat(8 * 1024 * 1024 + 512);
        svg.appendChild(desc);

        // Case 1: Missing errorFeedback bridge.
        const originalErrorFeedback = window.webkit!.messageHandlers!.errorFeedback;
        delete (window.webkit!.messageHandlers as Record<string, unknown>).errorFeedback;
        requestDiagramAction(host, 'svg');

        const recoverBtn = host.querySelector<HTMLButtonElement>('.diagram-action-error-recover')!;
        expect(recoverBtn).not.toBeNull();
        recoverBtn.click();

        const fallback = host.querySelector<HTMLElement>('.error-feedback-fallback')!;
        expect(fallback).not.toBeNull();
        expect(fallback.querySelector('.error-feedback-fallback-status')?.textContent).toMatch(/recovery/i);

        // Case 2: Bridge returns (restored) and Retry button in fallback posts action:'recover', NEVER 'report'.
        const posted: Array<Record<string, unknown>> = [];
        let shouldThrow = true;
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: (msg: Record<string, unknown>) => {
                if (shouldThrow) throw new Error('bridge unavailable');
                posted.push(msg);
            },
        };
        const retryBtn = fallback.querySelector<HTMLButtonElement>('.error-feedback-fallback-retry')!;
        retryBtn.click();
        expect(host.querySelector('.error-feedback-fallback')).not.toBeNull();

        shouldThrow = false;
        retryBtn.click();
        expect(posted.some(m => m.action === 'recover')).toBe(true);
        expect(posted.some(m => m.action === 'report')).toBe(false);
        expect(host.querySelector('.error-feedback-fallback')).toBeNull();

        window.webkit!.messageHandlers!.errorFeedback = originalErrorFeedback;
    });

    test('W34-05: inline math does not let unit prices or autolink destinations turn prose links into formulas', () => {
        const md = new MarkdownIt({ html: true, linkify: false });
        const sources = installMathSyntax(md, 'w34-05');

        const htmlUnitPrice = md.render('Price $5/month. See [docs](rates/$USD.md).');
        expect(htmlUnitPrice).toContain('<a href="rates/$USD.md">docs</a>');
        expect(sources).toHaveLength(0);

        const htmlAutolink = md.render('Cost $5, see <https://example.org/rates/$USD>.');
        expect(htmlAutolink).toContain('<a href="https://example.org/rates/$USD">https://example.org/rates/$USD</a>');
        expect(sources).toHaveLength(0);

        // Positive math controls remain valid inline math.
        const mathMd = new MarkdownIt({ html: true });
        const mathSources = installMathSyntax(mathMd, 'w34-05-pos');
        mathMd.render('Sum $5 + x$ and ratio $5/x$.');
        expect(mathSources.map(s => s.payload)).toEqual(['5 + x', '5/x']);
    });

    test('W34-06: unmatched display opener does not absorb blank-separated standalone link/image paragraphs and steal a later paired equation', () => {
        for (const middle of ['[Manual](guide.md)', '![chart](image.png)', '<https://example.org/guide>']) {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'w34-06');
            const html = md.render(`$$open\n\n${middle}\n\n$$\nx+1\n$$\n`);
            expect(sources).toHaveLength(1);
            expect(sources[0].payload.trim()).toBe('x+1');
            expect(html).toContain('$$open');
        }

        // Valid multiline display equation with internal blank line remains intact.
        const validMd = new MarkdownIt({ html: true });
        const validSources = installMathSyntax(validMd, 'w34-06-valid');
        validMd.render('$$\na + b\n\nc + d\n$$\n');
        expect(validSources).toHaveLength(1);
        expect(validSources[0].payload).toContain('c + d');
    });

    test('W34-07: pressing Control then Escape while Help is open never reopens Help after 2 seconds', () => {
        jest.useFakeTimers();
        try {
            localStorage.setItem('flux_help_seen_v1', '1');
            const trigger = document.createElement('button');
            document.body.appendChild(trigger);
            trigger.focus();

            const help = new HelpOverlay();
            try {
                expect(help.show()).toBe(true);
                expect(help.isOpen()).toBe(true);

                // Press Control while Help is visible, then Escape within 2 seconds, keeping Control held.
                document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Control', bubbles: true }));
                document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
                expect(help.isOpen()).toBe(false);
                expect(document.activeElement).toBe(trigger);

                jest.advanceTimersByTime(2500);
                expect(help.isOpen()).toBe(false);
                expect(document.activeElement).toBe(trigger);

                // Also verify dismissing Help cancels any timer armed right before Help opened.
                document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Control', bubbles: true }));
                help.show();
                help.hide();
                jest.advanceTimersByTime(2500);
                expect(help.isOpen()).toBe(false);
            } finally {
                help.dispose();
                trigger.remove();
            }
        } finally {
            jest.useRealTimers();
        }
    });

    test('W34-08: incremental Follow preserves RTL direction for authored prose with class front-matter-card while ignoring generated YAML front matter', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const initial = '<p class="front-matter-card">هذا نص عربي طويل يشرح التعليمات بالتفصيل</p>\n\no';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w34-08',
            documentGeneration: 'gen-w34-08',
        };
        await window.renderMarkdown(initial, baseOpts);
        expect(preview.getAttribute('dir')).toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(initial, baseOpts);
        const origP = preview.querySelector('p.front-matter-card');
        expect(origP).not.toBeNull();

        const res = await window.renderMarkdown('k', { ...baseOpts, followAppendBase: initial.length });
        expect(res).toBeUndefined();
        expect(preview.querySelector('p.front-matter-card')).toBe(origP);
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W34-09: failed responsive img with explicit 1x srcset excludes unused fallback src from recovery and readiness classification', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // Local 1x/2x srcset with remote fallback src -> local provenance + Choose Image Folder…
        await window.renderMarkdown('<img src="https://example.org/fallback.png" srcset="local.png 1x, local2.png 2x">', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w34-09-local',
            documentGeneration: 'gen-w34-09-local',
        });
        const imgLocal = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgLocal, 'currentSrc', { configurable: true, get: () => '' });
        imgLocal.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(imgLocal.dataset.imageProvenance).toBe('local');
        expect(imgLocal.dataset.chooseImageFolder).toBe('true');
        expect(preview.querySelector<HTMLButtonElement>('.error-feedback-recover')?.textContent).toBe('Choose Image Folder…');
        expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'local', canChooseImageFolder: true });

        // Remote 1x/2x srcset with local fallback src -> remote provenance, NO folder button!
        await window.renderMarkdown('<img src="local-fallback.png" srcset="https://example.org/a.png 1x, https://example.org/b.png 2x">', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w34-09-remote',
            documentGeneration: 'gen-w34-09-remote',
        });
        const imgRemote = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgRemote, 'currentSrc', { configurable: true, get: () => '' });
        imgRemote.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(imgRemote.dataset.imageProvenance).toBe('remote');
        expect(imgRemote.dataset.chooseImageFolder).toBeUndefined();
        expect(preview.querySelector<HTMLButtonElement>('.error-feedback-recover')?.textContent).toBe('Try Again');
        expect(await window.prepareExport()).toEqual({ status: 'image', imageCategory: 'remote', canChooseImageFolder: false });

        // Mixed effective set (src supplies 1x local + 2x remote srcset) -> ambiguous unknown -> document recovery.
        await window.renderMarkdown('<img src="local.png" srcset="https://example.org/hi.png 2x">', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentId: 'doc-w34-09-mixed',
            documentGeneration: 'gen-w34-09-mixed',
        });
        const imgMixed = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgMixed, 'currentSrc', { configurable: true, get: () => '' });
        imgMixed.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        expect(imgMixed.dataset.imageProvenance).toBe('unknown');
        expect(imgMixed.dataset.chooseImageFolder).toBeUndefined();
        expect(preview.querySelector<HTMLButtonElement>('.error-feedback-recover')?.textContent).toBe('Open in Editor');
    });

    test('W34-10: standalone SVG export rejects foreignObject XHTML picture with linked source and accepts fully embedded picture', async () => {
        const pngData = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
        const svgMarkup = (sourceSrcset: string) => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 40" width="100" height="40">
            <foreignObject x="0" y="0" width="100" height="40">
                <div xmlns="http://www.w3.org/1999/xhtml">
                    <picture>
                        <source srcset="${sourceSrcset}" />
                        <img src="${pngData}" alt="Cover" />
                    </picture>
                </div>
            </foreignObject>
        </svg>`;

        mermaidRenderMock.mockResolvedValueOnce({ svg: svgMarkup('cover.png 1x') });
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-10-linked',
            documentGeneration: 'gen-w34-10-linked',
        });
        const linkedHost = document.querySelector<HTMLElement>('.mermaid')!;
        const linkedSvg = linkedHost.querySelector('svg') as SVGSVGElement;
        expect(svgHasUnembeddedLinkedImages(linkedSvg)).toBe(true);
        expect(diagramExportUnavailableReason(linkedHost)).toBe('linked-image');
        expect(canExportDiagramHost(linkedHost)).toBe(false);
        expect(() => diagramSVG(linkedHost)).toThrow(/linked images/i);

        mermaidRenderMock.mockResolvedValueOnce({ svg: svgMarkup('embedded.png 1x') });
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            baseUrl: '/docs',
            documentId: 'doc-w34-10-embedded',
            documentGeneration: 'gen-w34-10-embedded',
            imageData: { 'embedded.png': pngData },
        });
        const embeddedHost = document.querySelector<HTMLElement>('.mermaid')!;
        const embeddedSvg = embeddedHost.querySelector('svg') as SVGSVGElement;
        expect(svgHasUnembeddedLinkedImages(embeddedSvg)).toBe(false);
        expect(diagramExportUnavailableReason(embeddedHost)).toBeNull();
        expect(canExportDiagramHost(embeddedHost)).toBe(true);
        expect(diagramSVG(embeddedHost)).toContain(pngData);
    });

    test('W34-11: oversized Quick Look selection copy reports localized limit message and offers primary document recovery for both Markdown and Plain Text', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origGetClientRects = Range.prototype.getClientRects;
        Range.prototype.getClientRects = () => [new DOMRect(10, 10, 100, 20)] as unknown as DOMRectList;
        try {
            await window.renderMarkdown(`**Bold** ${'x'.repeat(4 * 1024 * 1024 + 64)}`, {
                context: 'quicklook',
                selectionCopy: true,
                progressive: false,
                documentId: 'doc-w34-11',
                documentGeneration: 'gen-w34-11',
            });
            const p = preview.querySelector('p')!;
            const range = document.createRange();
            range.selectNodeContents(p);
            const sel = window.getSelection()!;
            sel.removeAllRanges();
            sel.addRange(range);

            const copyPost = window.webkit!.messageHandlers!.selectionCopy!.postMessage as jest.Mock;
            const feedbackPost = window.webkit!.messageHandlers!.errorFeedback!.postMessage as jest.Mock;

            for (const fmt of ['markdown', 'plain'] as const) {
                copyPost.mockClear();
                feedbackPost.mockClear();
                window.copyQuickLookSelection?.(fmt);
                await new Promise(resolve => setTimeout(resolve, 0));

                expect(copyPost).not.toHaveBeenCalled();
                const err = preview.querySelector<HTMLElement>('.selection-copy-tools .block-copy-error')!;
                expect(err).not.toBeNull();
                expect(err.getAttribute('data-copy-oversized')).toBe('true');
                expect(err.textContent).toContain('4 MB');
                expect(err.textContent).not.toMatch(/Command-C/i);
                const recoverBtn = preview.querySelector<HTMLButtonElement>('.selection-copy-tools [data-feedback-action="recover"]');
                expect(recoverBtn).not.toBeNull();
                expect(recoverBtn?.textContent).toBe('Open in FluxMarkdown');
                recoverBtn!.click();
                expect(feedbackPost).toHaveBeenCalledWith(expect.objectContaining({
                    action: 'recover',
                    kind: 'copy',
                    generation: 'gen-w34-11',
                }));
            }
        } finally {
            Range.prototype.getClientRects = origGetClientRects;
        }
    });

    test('W34-12: Find ignores generated Mermaid and Typst error chrome across locales while keeping original diagram source searchable once', async () => {
        for (const lang of ['en', 'zh'] as const) {
            window.__fluxLang = lang;
            mermaidRenderMock.mockRejectedValueOnce(new Error('Parse error on line 2: unexpected EOF'));
            renderTypstBlockMock.mockRejectedValueOnce(new Error('unclosed delimiter'));
            await window.renderMarkdown('```mermaid\ngraph TD\nA[unique_mermaid_src\n```\n\n```typst\n$unique_typst_src\n```\n', {
                context: 'app',
                documentId: `doc-w34-12-${lang}`,
                documentGeneration: `gen-w34-12-${lang}`,
                enableMermaid: true,
                enableTypst: true,
            });

            const engine = new SearchEngine();
            const lbl = rendererLabelsForLanguage(lang);
            expect(engine.search(lbl.mermaidSyntaxError.replace(/^⚠️\s*/, ''), { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
            expect(engine.search(lbl.typstRenderError.replace(/^⚠️\s*/, ''), { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
            expect(engine.search(lbl.technicalDetails, { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
            expect(engine.search('unique_mermaid_src', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
            expect(engine.search('unique_typst_src', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
            engine.clear();
        }
    });

    test('W34-13: Find indexes compact block offsets, caps materialized DOM spans to <=400, and crosses highlight windows with zero full rescans', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `<p>${'event '.repeat(5000)}</p>`;
        const engine = new SearchEngine();
        const count = engine.search('e', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false });
        expect(count).toBe(10000);

        const initialStats = engine.getIndexStatsForTesting();
        expect(initialStats.runCount).toBe(1);
        expect(initialStats.fullScanCount).toBe(1);
        expect(initialStats.materializedMatches).toBeLessThanOrEqual(400);
        expect(initialStats.totalMappedSpansInLastWindow).toBeLessThanOrEqual(400);

        // Advance past the first 400-match highlight window and assert zero full rescans.
        for (let i = 0; i < 420; i++) engine.next();
        expect(engine.getCurrentIndex()).toBe(421);
        const afterCrossStats = engine.getIndexStatsForTesting();
        expect(afterCrossStats.fullScanCount).toBe(1);
        expect(afterCrossStats.materializedMatches).toBeLessThanOrEqual(400);
        expect(afterCrossStats.totalMappedSpansInLastWindow).toBeLessThanOrEqual(400);

        // Wrap backwards past 0 to the end of the document, still with zero full rescans.
        for (let i = 0; i < 425; i++) engine.previous();
        expect(engine.getCurrentIndex()).toBe(9996);
        expect(engine.getIndexStatsForTesting().fullScanCount).toBe(1);
        engine.clear();
    });

    test('W34-14: inline footnote line tracking scales linearly with many inline notes in one paragraph', () => {
        const md = new MarkdownIt({ html: true }).use(footnote);
        installMathSyntax(md, 'w34-14');

        // Verify exact line offset preservation across multiline paragraph + inline notes.
        const multiTokens = md.parse('Line 0\nLine 1 ^[note A]\nLine 2 ^[note B]\n', {});
        const inlineTok = multiTokens.find(t => t.type === 'inline')!;
        const fnRefs = (inlineTok.children || []).filter(c => c.type === 'footnote_ref');
        expect(fnRefs).toHaveLength(2);
        expect(fnRefs[0].meta.inlineStartLine).toBe(1);
        expect(fnRefs[1].meta.inlineStartLine).toBe(2);

        // Verify linear scaling (no O(N^2) prefix rescan) on 3,000 inline footnotes in one paragraph.
        const many = '^[n] '.repeat(3000);
        const startMs = Date.now();
        const tokens = md.parse(many, {});
        const elapsedMs = Date.now() - startMs;
        const bigInline = tokens.find(t => t.type === 'inline')!;
        const refs = (bigInline.children || []).filter(c => c.type === 'footnote_ref');
        expect(refs).toHaveLength(3000);
        expect(refs[2999].meta.inlineStartLine).toBe(0);
        expect(elapsedMs).toBeLessThan(2000);
    });

    test('W34-16: hover status bar displays full URL when anchor label contains only hostname but URL has port, path, or fragment', () => {
        installLinkStatusBar();
        const preview = document.getElementById('markdown-preview')!;
        const bar = document.getElementById('link-status-bar')!;

        preview.innerHTML = `
            <a id="a-path" href="https://example.org:8443/manual.pdf#p2">example.org</a>
            <a id="a-port" href="https://example.org:8443/">example.org</a>
            <a id="a-root" href="https://example.org/">example.org</a>
            <a id="a-hostport" href="https://example.org:8443/">example.org:8443</a>
        `;

        preview.querySelector('#a-path')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        expect(bar.classList.contains('visible')).toBe(true);
        expect(bar.textContent).toContain('https://example.org:8443/manual.pdf#p2');

        preview.querySelector('#a-port')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        expect(bar.classList.contains('visible')).toBe(true);
        expect(bar.textContent).toContain('https://example.org:8443/');

        preview.querySelector('#a-root')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        expect(bar.classList.contains('visible')).toBe(false);

        preview.querySelector('#a-hostport')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        expect(bar.classList.contains('visible')).toBe(false);
    });

    test('W34-17: synchronous exportHTML and async exportHTMLPackage emit localized <title> for all 6 supported languages', async () => {
        const expectedTitles: Record<SupportedLanguage, string> = {
            en: 'Exported Markdown',
            zh: '导出的 Markdown',
            de: 'Exportiertes Markdown',
            fr: 'Markdown exporté',
            es: 'Markdown exportado',
            ar: 'مستند Markdown مُصدَّر',
        };

        for (const [lang, expected] of Object.entries(expectedTitles) as Array<[SupportedLanguage, string]>) {
            window.__fluxLang = lang;
            await window.renderMarkdown('# Hello\n', {
                context: 'app',
                uiLanguage: lang,
                documentId: `doc-w34-17-${lang}`,
                documentGeneration: `gen-w34-17-${lang}`,
            });
            const syncHtml = window.exportHTML();
            expect(syncHtml).toContain(`<title>${expected}</title>`);
            const pkg = await window.exportHTMLPackage();
            expect(pkg.status).toBe('ok');
            expect(pkg.html).toContain(`<title>${expected}</title>`);
        }
    });

    test('Q34-03: diagram Save succeeds with distinct preflight (14s) and openApp (7s) acknowledgements without tripping 20s single-stage timeout', async () => {
        await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'quicklook',
            documentId: 'doc-q34-03',
            documentGeneration: 'gen-q34-03',
        });
        jest.useFakeTimers();
        try {
            const host = document.querySelector<HTMLElement>('.mermaid')!;
            const posted: Array<{ id: string; generation: string; action: string }> = [];
            (window.webkit!.messageHandlers!.diagramAction!.postMessage as jest.Mock).mockImplementation((msg: { id: string; generation: string; action: string }) => {
                posted.push(msg);
            });

            requestDiagramAction(host, 'png');
            expect(posted).toHaveLength(1);
            const { id, generation } = posted[0];

            // Stage 1: native acknowledges preflight; preflight takes 14s (within 15s/20s).
            diagramActionResult(id, generation, 'acknowledged', 'preflight');
            jest.advanceTimersByTime(14_000);
            expect(host.querySelector('.diagram-action-error')).toBeNull();

            // Stage 2: preflight passes and native acknowledges openApp; broker takes 7s (within 8s/20s).
            diagramActionResult(id, generation, 'acknowledged', 'openApp');
            jest.advanceTimersByTime(7_000);
            expect(host.querySelector('.diagram-action-error')).toBeNull();

            // Confirmed openApp at t = 21s succeeds cleanly without false timeout!
            diagramActionResult(id, generation, 'openApp');
            expect(host.querySelector('.diagram-action-error')).toBeNull();
        } finally {
            jest.useRealTimers();
        }
    });
});
