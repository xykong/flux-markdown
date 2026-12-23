const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg data-id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

import '../src/index';
import { exportDocumentHTMLPackage } from '../src/html-export';
import { getCurrentReadingZoom, setReadingZoom } from '../src/reading-zoom';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { canExportDiagramHost, diagramSVG, requestDiagramAction } from '../src/diagram-actions';
import { SearchEngine } from '../src/search';
import { getDiffStyledElementCountForTesting } from '../src/diff-animator';
import { findElementByAnchor } from '../src/anchor-navigation';

describe('Round 19 Codex audit regressions (W19-01..W19-12)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        mermaidRenderMock.mockClear();
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        document.body.innerHTML =
            '<div id="markdown-preview"></div>' +
            '<div id="toc-container"></div>' +
            '<div id="search-container"></div>' +
            '<div id="reading-controls"></div>' +
            '<div id="reading-status"></div>' +
            '<div id="collapse-btn-container"></div>';
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        delete (window as { webkit?: unknown }).webkit;
    });

    test('W19-01: Unmatched display math opener stops at backtick and tilde fenced blocks', async () => {
        for (const fence of ['```', '~~~']) {
            const md = `$$unclosed\n\n# Notes\n\n${fence}text\n$$\n${fence}\n\nAfter\n`;
            await window.renderMarkdown(md, { context: 'app', showLineNumbers: false });
            const root = document.getElementById('markdown-preview')!;
            const headings = Array.from(root.querySelectorAll('h1'));
            expect(headings).toHaveLength(1);
            expect(headings[0].textContent?.trim()).toBe('Notes');
            const codeBlocks = Array.from(root.querySelectorAll('pre code'));
            expect(codeBlocks).toHaveLength(1);
            expect(codeBlocks[0].textContent?.trim()).toBe('$$');
            const paragraphs = Array.from(root.querySelectorAll('p')).map(p => p.textContent?.trim());
            expect(paragraphs).toContain('After');
            expect(root.querySelectorAll('.flux-math-source, .flux-math')).toHaveLength(0);
        }
    });

    test('W19-02: Follow append preserves retained explicit anchor ID when appended heading matches slug', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            documentId: 'w19-02-doc',
            documentGeneration: 'gen-w19-02',
        };
        const base = '<h2 id="intro">Preface</h2>\n\nTail';
        const suffix = '\n\n# Intro';

        await window.renderMarkdown('warmup', opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, { ...opts, renderVersion: 1 });
        await window.renderMarkdown(suffix, { ...opts, followAppendBase: base.length, renderVersion: 2 });

        const root = document.getElementById('markdown-preview')!;
        const incIds = Array.from(root.querySelectorAll<HTMLElement>('[id]')).map(el => [el.tagName, el.id, el.textContent?.trim()]);
        expect(incIds).toEqual([
            ['H2', 'intro', 'Preface'],
            ['H1', 'intro-2', 'Intro'],
        ]);
        const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('#toc-container a.toc-link'));
        const introLink = tocLinks.find(a => a.textContent?.trim() === 'Intro');
        expect(introLink?.getAttribute('href')).toBe('#intro-2');
        const incPkg = await exportDocumentHTMLPackage();
        expect(incPkg.status).toBe('ok');
        expect((incPkg.html.match(/\bid="intro"/g) ?? [])).toHaveLength(1);
        expect((incPkg.html.match(/\bid="intro-2"/g) ?? [])).toHaveLength(1);

        // Fresh render must match exact IDs and anchors.
        window.resetDocumentSurface();
        window.setQuickLookFollow(false);
        await window.renderMarkdown(base + suffix, { context: 'quicklook', showLineNumbers: false, documentId: 'w19-02-fresh', documentGeneration: 'gen-w19-02-f' });
        const fullIds = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview [id]')).map(el => [el.tagName, el.id, el.textContent?.trim()]);
        expect(incIds).toEqual(fullIds);
    });

    test('W19-03: HTML export does not treat inactive <source media="not all"> as usable fallback, while active loaded source permits missing unused fallback', async () => {
        const origMatchMedia = window.matchMedia;
        window.matchMedia = jest.fn((query: string) => ({
            matches: query.trim() !== 'not all',
            media: query,
            onchange: null,
            addListener: jest.fn(),
            removeListener: jest.fn(),
            addEventListener: jest.fn(),
            removeEventListener: jest.fn(),
            dispatchEvent: jest.fn(),
        })) as unknown as typeof window.matchMedia;

        try {
            // Case 1: Inactive non-local <source media="not all"> + selected local <img> -> MUST have groupId so missing screen.png fails assembly!
            await window.renderMarkdown(
                '<picture><source media="not all" srcset="https://example.org/print.png"><img src="screen.png" alt="Screen"></picture>',
                { context: 'app', baseUrl: '/docs', renderVersion: 1 }
            );
            const img1 = document.querySelector<HTMLImageElement>('#markdown-preview picture img')!;
            const screenSrc = img1.getAttribute('src')!;
            expect(screenSrc).toMatch(/^local-md:/);
            Object.defineProperty(img1, 'currentSrc', { configurable: true, value: screenSrc });
            Object.defineProperty(img1, 'complete', { configurable: true, value: true });
            Object.defineProperty(img1, 'naturalWidth', { configurable: true, value: 64 });

            const pkg1 = await exportDocumentHTMLPackage();
            expect(pkg1.status).toBe('ok');
            expect(pkg1.slots).toHaveLength(1);
            expect(pkg1.slots[0].attribute).toBe('src');
            expect(pkg1.slots[0].groupId).toBeTruthy();
            expect(pkg1.slots[0].candidates[0].selected).toBe(true);

            // Case 2: Loaded active non-local <source media="all"> + unused local <img> fallback -> unused fallback remains optional!
            await window.renderMarkdown(
                '<picture><source media="all" srcset="https://example.org/active.png"><img src="fallback.png" alt="Fallback"></picture>',
                { context: 'app', baseUrl: '/docs', renderVersion: 1 }
            );
            const img2 = document.querySelector<HTMLImageElement>('#markdown-preview picture img')!;
            Object.defineProperty(img2, 'currentSrc', { configurable: true, value: 'https://example.org/active.png' });
            Object.defineProperty(img2, 'complete', { configurable: true, value: true });
            Object.defineProperty(img2, 'naturalWidth', { configurable: true, value: 64 });

            const pkg2 = await exportDocumentHTMLPackage();
            expect(pkg2.status).toBe('ok');
            expect(pkg2.slots).toHaveLength(1);
            expect(pkg2.slots[0].groupId).toBeUndefined();
            expect(pkg2.slots[0].required).toBe(false);
        } finally {
            window.matchMedia = origMatchMedia;
        }
    });

    test('W19-04: Zoom queued just before same-document refresh survives restoration, while switching files still cancels it', async () => {
        const queuedFrames: FrameRequestCallback[] = [];
        let nextFrameId = 1;
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation((cb: FrameRequestCallback) => {
            queuedFrames.push(cb);
            return nextFrameId++;
        });
        jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});

        const posted: Array<{ action?: string; state?: { zoom?: number } }> = [];
        window.webkit = {
            messageHandlers: {
                readingJourney: { postMessage: (msg: unknown) => posted.push(msg as { action?: string; state?: { zoom?: number } }) },
            },
        };

        const root = document.getElementById('markdown-preview')!;
        const setPropSpy = jest.spyOn(root.style, 'setProperty');

        await window.renderMarkdown('# Doc\n\nBody', { context: 'app', documentId: 'w19-04-a' });
        window.setZoomLevel(1);
        setPropSpy.mockClear();
        window.requestZoomLevel(1.5);
        await window.renderMarkdown('# Doc\n\nRefreshed body', { context: 'app', documentId: 'w19-04-a' });

        while (queuedFrames.length > 0) {
            queuedFrames.shift()!(performance.now());
        }
        expect(getCurrentReadingZoom()).toBe(1.5);
        expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('1.5');
        expect(parseFloat(root.style.getPropertyValue('--diagram-controls-zoom'))).toBeCloseTo(1 / 1.5, 5);
        expect(setPropSpy).toHaveBeenCalledWith('zoom', '1.5');
        const savedStates = posted.filter(m => m.action === 'save');
        expect(savedStates.length).toBeGreaterThan(0);
        expect(savedStates[savedStates.length - 1].state?.zoom).toBeCloseTo(1.5, 5);

        // Switching files MUST still cancel an unapplied queued zoom from the previous file.
        window.setZoomLevel(1);
        window.requestZoomLevel(2.0);
        await window.renderMarkdown('# Other File', { context: 'app', documentId: 'w19-04-b' });
        while (queuedFrames.length > 0) {
            queuedFrames.shift()!(performance.now());
        }
        expect(getCurrentReadingZoom()).toBe(1);
        expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('');
        expect(parseFloat(root.style.getPropertyValue('--diagram-controls-zoom'))).toBeCloseTo(1, 5);
    });

    test('W19-05: Native pinch and smart-magnify gestures respect Help and Diagram Focus modal ownership', async () => {
        const queuedFrames: FrameRequestCallback[] = [];
        let nextFrameId = 1;
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation((cb: FrameRequestCallback) => {
            queuedFrames.push(cb);
            return nextFrameId++;
        });
        jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});

        const svgUri = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 40" width="80" height="40"><rect width="80" height="40"/></svg>'
        );
        await window.renderMarkdown('# Title\n\n![diagram](d.svg)', {
            context: 'app',
            documentId: 'w19-05-doc',
            imageAliases: { 'd.svg': 'd.svg' },
            imageAssets: { 'd.svg': svgUri },
        });
        window.setZoomLevel(1.5);
        const root = document.getElementById('markdown-preview')!;
        const origElementFromPoint = document.elementFromPoint;

        try {
            // 1. Help modal blocks resetZoomAt, applyPinchZoom, and requestPinchZoom completely.
            expect(window.showHelp()).toBe(true);
            const helpPanel = document.querySelector('#help-overlay') || document.body;
            document.elementFromPoint = () => helpPanel;

            expect(window.resetZoomAt({ x: 10, y: 10 })).toBeNull();
            expect(window.applyPinchZoom(1.5, 0.3, { x: 10, y: 10, gesture: 1, finished: true })).toBeNull();
            expect(window.requestPinchZoom(1.5, 0.3, { x: 10, y: 10, gesture: 2, finished: true })).toBeNull();
            while (queuedFrames.length > 0) queuedFrames.shift()!(performance.now());
            expect(getCurrentReadingZoom()).toBe(1.5);
            expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('1.5');
            window.hideHelp();

            // 2. Diagram Focus: hitting the toolbar returns null and leaves document zoom untouched.
            const host = root.querySelector<HTMLElement>('.svg-image-diagram')!;
            expect(openDiagramFocus(host)).toBe(true);
            const toolbar = document.querySelector<HTMLElement>('#diagram-focus .focus-toolbar')!;
            document.elementFromPoint = () => toolbar;

            expect(window.resetZoomAt({ x: 5, y: 5 })).toBeNull();
            expect(window.applyPinchZoom(1.5, -0.4, { x: 5, y: 5, gesture: 3, finished: true })).toBeNull();
            expect(window.requestPinchZoom(1.5, -0.4, { x: 5, y: 5, gesture: 4, finished: true })).toBeNull();
            while (queuedFrames.length > 0) queuedFrames.shift()!(performance.now());
            expect(getCurrentReadingZoom()).toBe(1.5);
            expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('1.5');

            // 3. Diagram Focus: hitting the focused diagram zooms ONLY the diagram (returns null, document zoom stays 1.5).
            const focusedDrawing = document.querySelector<HTMLElement>('#diagram-focus .svg-image-diagram img')!;
            document.elementFromPoint = () => focusedDrawing;
            expect(window.applyPinchZoom(1.5, 0.5, { x: 20, y: 20, gesture: 5, finished: true })).toBeNull();
            expect(window.resetZoomAt({ x: 20, y: 20 })).toBeNull();
            expect(getCurrentReadingZoom()).toBe(1.5);
            closeDiagramFocus({ restoreState: false });
        } finally {
            document.elementFromPoint = origElementFromPoint;
        }
    });

    test('W19-06: Opening Diagram Focus on a local-md SVG during a delayed Typst render keeps versioned image tracking in Follow', async () => {
        let releaseTypst!: (html: string) => void;
        const typstMod = await import('../src/typst-renderer');
        jest.spyOn(typstMod, 'renderTypstBlock').mockImplementationOnce(() => new Promise<string>(resolve => {
            releaseTypst = resolve;
        }));

        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            baseUrl: '/docs',
            documentId: 'w19-06-doc',
            documentGeneration: 'gen-w19-06',
        };
        const base = '![Plot](plot.svg)\n\n```typst\na + b\n```\n\nTail';
        await window.renderMarkdown('warmup', opts);
        window.setQuickLookFollow(true);

        const pending = window.renderMarkdown(base, { ...opts, renderVersion: 1 });
        for (let i = 0; i < 40 && !releaseTypst; i++) {
            await new Promise(r => setTimeout(r, 15));
        }
        const svgHost = document.querySelector<HTMLElement>('#markdown-preview .svg-image-diagram')!;
        expect(svgHost).not.toBeNull();
        expect(openDiagramFocus(svgHost)).toBe(true);
        expect(isDiagramFocusOpen()).toBe(true);

        releaseTypst('<div class="typst-math-block"><svg><path d="M0 0"/></svg></div>');
        await pending;
        closeDiagramFocus({ restoreState: false });

        window.setQuickLookFollow(true);
        const appendResult = await window.renderMarkdown('\n\nMore', {
            ...opts,
            followAppendBase: base.length,
            renderVersion: 2,
        });
        expect(appendResult).toEqual({ needsFullRender: true });

        // Retry with full content at version 2 updates image URL to v=2.
        await window.renderMarkdown(base + '\n\nMore', { ...opts, renderVersion: 2 });
        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        expect(img.getAttribute('src')).toContain('v=2');
    });

    test('W19-07: Mermaid diagram with owned KaTeX failure keeps feedback controls outside SVG and blocks export until fixed', async () => {
        const postedDiagramActions: unknown[] = [];
        const postedFeedback: unknown[] = [];
        window.webkit = {
            messageHandlers: {
                diagramAction: { postMessage: (msg: unknown) => postedDiagramActions.push(msg) },
                errorFeedback: { postMessage: (msg: unknown) => postedFeedback.push(msg) },
            },
        };

        mermaidRenderMock.mockResolvedValueOnce({
            svg: '<svg viewBox="0 0 120 60" width="120" height="60"><foreignObject width="100" height="40"><span class="katex-error">ParseError</span></foreignObject></svg>',
        });

        await window.renderMarkdown('```mermaid\ngraph TD\nA["$$\\\\bad$$"]\n```', {
            context: 'app',
            documentGeneration: 'gen-w19-07-bad',
        });

        const root = document.getElementById('markdown-preview')!;
        const host = root.querySelector<HTMLElement>('.mermaid')!;
        const svg = host.querySelector('svg')!;
        expect(svg.querySelector('.error-feedback-controls')).toBeNull();
        expect(root.querySelector('.error-feedback-controls')).not.toBeNull();
        expect(canExportDiagramHost(host)).toBe(false);
        expect(() => diagramSVG(host)).toThrow(/formula error/i);

        const exportBtns = Array.from(host.querySelectorAll<HTMLButtonElement>('[data-diagram-action="copy"], [data-diagram-action="png"], [data-diagram-action="svg"]'));
        expect(exportBtns.length).toBe(3);
        expect(exportBtns.every(btn => btn.disabled)).toBe(true);

        requestDiagramAction(host, 'svg');
        expect(postedDiagramActions).toHaveLength(0);

        // Fixing the label restores copy/save with clean SVG and zero feedback controls.
        mermaidRenderMock.mockResolvedValueOnce({
            svg: '<svg viewBox="0 0 120 60" width="120" height="60"><foreignObject width="100" height="40"><span>Fixed</span></foreignObject></svg>',
        });
        await window.renderMarkdown('```mermaid\ngraph TD\nA["Fixed"]\n```', {
            context: 'app',
            documentGeneration: 'gen-w19-07-good',
        });
        const fixedHost = root.querySelector<HTMLElement>('.mermaid')!;
        expect(canExportDiagramHost(fixedHost)).toBe(true);
        const fixedExportBtns = Array.from(fixedHost.querySelectorAll<HTMLButtonElement>('[data-diagram-action="copy"], [data-diagram-action="png"], [data-diagram-action="svg"]'));
        expect(fixedExportBtns.every(btn => !btn.disabled)).toBe(true);

        requestDiagramAction(fixedHost, 'svg');
        expect(postedDiagramActions).toHaveLength(1);
        const payload = postedDiagramActions[0] as { action: string; svg: string };
        expect(payload.action).toBe('svg');
        expect(payload.svg).not.toContain('error-feedback-controls');
        expect(payload.svg).not.toContain('Report');
    });

    test('W19-08: Block and inline raw HTML <img alt> use the same RTL policy on full render and Follow append', async () => {
        for (const [caseName, base] of [
            ['block-img', 'مرحبا\n\n<img alt="A long English description">\n\n123'],
            ['inline-img', 'مرحبا <img alt="A long English description">\n\n123'],
        ] as const) {
            window.resetDocumentSurface();
            window.setQuickLookFollow(false);
            const opts = {
                context: 'quicklook' as const,
                followFile: true,
                language: 'en',
                documentId: `w19-08-${caseName}`,
                documentGeneration: `gen-w19-08-${caseName}`,
            };
            await window.renderMarkdown('warmup', opts);
            window.setQuickLookFollow(true);
            await window.renderMarkdown(base, { ...opts, renderVersion: 1 });
            const root = document.getElementById('markdown-preview')!;
            const dirBefore = root.getAttribute('dir');
            const pkgBefore = await exportDocumentHTMLPackage();
            expect(pkgBefore.status).toBe('ok');

            await window.renderMarkdown('456', { ...opts, followAppendBase: base.length, renderVersion: 2 });
            const dirAfter = root.getAttribute('dir');
            const pkgAfter = await exportDocumentHTMLPackage();
            expect(pkgAfter.status).toBe('ok');

            expect(dirAfter).toBe(dirBefore);
            expect(pkgAfter.html.includes('dir="rtl"')).toBe(pkgBefore.html.includes('dir="rtl"'));
        }
    });

    test('W19-09: Find respects computed display:block boundaries on spans while preserving ordinary inline spans', async () => {
        await window.renderMarkdown(
            '<p><span style="display:block">alpha</span><span style="display:block">beta</span></p>\n\n' +
            '<p><span>key</span><em>board</em></p>',
            { context: 'app' }
        );
        const engine = new SearchEngine();
        expect(engine.search('alphabeta', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(0);
        expect(engine.search('alpha', { caseSensitive: false, wholeWord: true, useRegex: false }, { scroll: false })).toBe(1);
        expect(engine.search('beta', { caseSensitive: false, wholeWord: true, useRegex: false }, { scroll: false })).toBe(1);
        expect(engine.search('keyboard', { caseSensitive: false, wholeWord: true, useRegex: false }, { scroll: false })).toBe(1);
        engine.clear();
    });

    test('W19-10: Failed renderSource and renderMarkdown prune detached diff rows immediately before reset', async () => {
        const mdItMod = await import('markdown-it');
        const parseSpy = jest.spyOn(mdItMod.default.prototype, 'parse').mockImplementationOnce(() => {
            throw new Error('injected-source-parse-failure');
        });
        try {
            window.renderSource('a\nb', 'default', 'a', { context: 'app', documentId: 'w19-10-src' });
            expect(document.querySelector('#markdown-preview .source-render-error')).not.toBeNull();
            expect(getDiffStyledElementCountForTesting()).toBe(0);
        } finally {
            parseSpy.mockRestore();
        }

        // Also check renderMarkdown failure path after prior diff marks exist.
        await window.renderMarkdown('Alpha\n\nBeta', { context: 'app', prevContent: 'Alpha', documentId: 'w19-10-md' });
        expect(getDiffStyledElementCountForTesting()).toBeGreaterThan(0);
        const mdParseSpy = jest.spyOn(mdItMod.default.prototype, 'parse').mockImplementationOnce(() => {
            throw new Error('injected-md-parse-failure');
        });
        try {
            await window.renderMarkdown('Gamma', { context: 'app', documentId: 'w19-10-md' });
            expect(document.querySelector('#markdown-preview .render-error')).not.toBeNull();
            expect(getDiffStyledElementCountForTesting()).toBe(0);
        } finally {
            mdParseSpy.mockRestore();
        }
    });

    test('W19-11: Live <pre id> and <code id> elements reserve explicit IDs without colliding with generated headings', async () => {
        for (const md of [
            '# Sample Block\n\n<pre id="sample-block">example</pre>\n\n[Code](#sample-block)',
            '<pre id="sample-block">example</pre>\n\n# Sample Block\n\n[Code](#sample-block)',
        ]) {
            await window.renderMarkdown(md, { context: 'app', showLineNumbers: false });
            const root = document.getElementById('markdown-preview')!;
            const pre = root.querySelector<HTMLElement>('pre#sample-block')!;
            const h1 = root.querySelector<HTMLElement>('h1')!;
            expect(pre).not.toBeNull();
            expect(h1.id).not.toBe('sample-block');
            expect(h1.id).toMatch(/^sample-block-/);
            expect(root.querySelectorAll('#sample-block')).toHaveLength(1);
            expect(findElementByAnchor('sample-block')).toBe(pre);

            const pkg = await exportDocumentHTMLPackage();
            expect(pkg.status).toBe('ok');
            expect((pkg.html.match(/\bid="sample-block"/g) ?? [])).toHaveLength(1);
        }
    });
});
