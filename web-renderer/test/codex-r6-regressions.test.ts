/**
 * Regression suite for Codex Astra Max 6.3 Round 6 Web Renderer audit (W6-01..W6-28).
 */
import * as fs from 'fs';
import * as path from 'path';
import { TextEncoder } from 'util';
import MarkdownIt from 'markdown-it';
import footnote from 'markdown-it-footnote';
import { installMathSyntax } from '../src/math-syntax';
import { renderMathSources } from '../src/math-engine';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { TypstCompileError } from '../src/typst-native';

if (typeof (globalThis as Record<string, unknown>).TextEncoder === 'undefined') {
    (globalThis as Record<string, unknown>).TextEncoder = TextEncoder;
}

function buildShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status">Loading...</div>
        <div id="reading-controls" hidden>
            <div id="reading-toolbar" role="group">
                <div id="reading-status" hidden></div>
                <div id="collapse-btn-container" hidden></div>
                <div id="toc-toggle-container"></div>
            </div>
        </div>
        <div id="search-container"></div>
        <div id="reading-layout">
            <article id="markdown-preview" class="markdown-body"></article>
            <aside id="toc-container"></aside>
        </div>
        <div id="link-status-bar"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-view-mode');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('lang');
    document.documentElement.removeAttribute('dir');
    document.documentElement.style.removeProperty('--zoom-scale');
    delete window.__fluxLang;
    delete window.__fluxContext;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
        },
    };
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
    Element.prototype.scrollIntoView = jest.fn();
}

describe('Codex Round 6 Web Renderer Regressions (W6-01..W6-28)', () => {
    beforeEach(() => {
        jest.resetModules();
        buildShellDOM();
    });

    afterEach(() => {
        jest.dontMock('../src/typst-native');
        jest.dontMock('tex2typst');
        jest.dontMock('@hpcc-js/wasm-graphviz');
        jest.dontMock('mermaid');
        jest.dontMock('../src/math-engine');
        jest.dontMock('../src/diff-engine');
        jest.restoreAllMocks();
        jest.clearAllMocks();
        if (typeof window.resetDocumentSurface === 'function') {
            window.resetDocumentSurface();
        }
        const disposeKey = Symbol.for('flux.markdown.rendererDocumentListeners');
        const host = document as Document & { [key: symbol]: (() => void) | undefined };
        host[disposeKey]?.();
        delete host[disposeKey];
    });

    test('W6-01: inline footnotes containing math render cleanly across app, quicklook, and finder without crashing', async () => {
        const md = new MarkdownIt({ html: true });
        md.use(footnote);
        const sources = installMathSyntax(md, 'inline-fn');
        const html = md.render('# Title\n\nhello ^[foo $a$] test\n\nEnd');
        expect(sources).toHaveLength(1);
        expect(sources[0].raw).toBe('$a$');
        expect(html).toContain('data-math-id="inline-fn-0"');
        expect(html).not.toContain('data-flux-unregistered-math');

        await import('../src/index');
        for (const ctx of ['app', 'quicklook', 'finder'] as const) {
            await window.renderMarkdown('# Title\n\nhello ^[foo $a$] test\n\nEnd', {
                context: ctx,
                documentId: `doc-w6-01-${ctx}`,
                documentGeneration: `gen-w6-01-${ctx}`,
            });
            const preview = document.getElementById('markdown-preview')!;
            expect(window.lastRenderStatus().status).toBe('completed');
            expect(preview.querySelector('.render-error')).toBeNull();
            expect(preview.querySelector('h1')?.textContent).toBe('Title');
            expect(preview.textContent).toContain('End');
            expect(preview.querySelector('mjx-container')).not.toBeNull();
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
        }
    });

    test('W6-02: unconsumed TeX math ($x^{$, $$\\frac{1}{2$$, math fence x^{, Typst \\) marks output error and blocks export', async () => {
        const direct = await renderMathSources(
            [
                { id: 'bad-1', kind: 'tex', raw: '$x^{$', payload: 'x^{', display: false, firstLine: 1, lastLine: 1 },
                { id: 'ok-1', kind: 'tex', raw: '$y^2$', payload: 'y^2', display: false, firstLine: 1, lastLine: 1 },
            ],
            'w6-02-direct'
        );
        expect(direct.errors).toEqual([{ sourceId: 'bad-1', code: 'output' }]);
        expect(direct.items[0].html).toBe('$x^{$');
        expect(direct.items[1].html).toContain('mjx-container');

        await import('../src/index');
        const feedback = window.webkit!.messageHandlers!.errorFeedback!.postMessage as jest.Mock;
        for (const [label, doc] of [
            ['inline-unclosed', 'Line 1\n\n$x^{$ and $y^2$'],
            ['display-unclosed', 'Line 1\n\n$$\n\\frac{1}{2\n$$'],
            ['fence-unclosed', 'Line 1\n\n```math\nx^{\n```'],
            ['typst-backslash', 'Line 1\n\n```typst\n\\\n```'],
        ] as const) {
            feedback.mockClear();
            await window.renderMarkdown(doc, {
                context: 'quicklook',
                documentId: `doc-w6-02-${label}`,
                documentGeneration: `gen-w6-02-${label}`,
            });
            const prep = await window.prepareExport();
            if (label === 'typst-backslash') {
                expect(prep).toEqual({ status: 'diagram', engine: 'typst' });
            } else {
                expect(prep).toEqual({ status: 'mathematics' });
                const errNode = document.querySelector('#markdown-preview .math-error');
                expect(errNode).not.toBeNull();
                expect(errNode?.getAttribute('data-math-failure')).toBe('output');
                expect(errNode?.textContent).not.toContain('\\(');
                expect(feedback).toHaveBeenCalledWith(expect.objectContaining({
                    action: 'record',
                    kind: 'math',
                    reason: 'mathOutput',
                    lineStart: 3,
                }));
            }
        }

        // Fixing the formula clears the blocker.
        await window.renderMarkdown('Line 1\n\n$x^{2}$ and $y^2$', {
            context: 'quicklook',
            documentId: 'doc-w6-02-fixed',
            documentGeneration: 'gen-w6-02-fixed',
        });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('W6-03: Typst compile diagnostics never fall back to lossy tex2typst; transpiler rejects dangling slash', async () => {
        for (const bad of ['x/', '1/', '(1+2)/', 'a+b/', '(x/)']) {
            expect(() => transpileTypstToLatex(bad)).toThrow(/expected expression/i);
        }
        // Valid expressions including strings and comments still transpile cleanly.
        expect(transpileTypstToLatex('x/y')).toContain('\\frac');
        expect(() => transpileTypstToLatex('"a/" + x/y')).not.toThrow();
        expect(() => transpileTypstToLatex('x/y // trailing /')).not.toThrow();

        // Simulate real compiler SourceDiagnostic on native path in app context with an input (`x/y`)
        // that the transpiler WOULD accept, proving compile errors stay on native diagnostics and
        // never fall back to tex2typst transpilation (W10-29).
        const transpileSpy = jest.fn(() => '\\frac{x}{y}');
        jest.doMock('../src/typst-native', () => {
            const actual = jest.requireActual('../src/typst-native');
            return {
                ...actual,
                renderTypstViaNative: jest.fn().mockRejectedValue(
                    new actual.TypstCompileError('SourceDiagnostic { message: "native compile diag" }')
                ),
            };
        });
        jest.doMock('tex2typst', () => ({
            typst2tex: transpileSpy,
        }));
        const { renderTypstBlock: mockedRenderTypstBlock } = await import('../src/typst-renderer');
        const html = await mockedRenderTypstBlock('x/y', 'app');
        expect(transpileSpy).not.toHaveBeenCalled();
        expect(html).toContain('typst-error');
        expect(html).toContain('native compile diag');
        expect(html).toContain('x/y');
        expect(html).not.toContain('typst-transpiled');
        expect(new TypstCompileError('diag').name).toBe('TypstCompileError');
    });

    test('W6-04 & W6-05: Graphviz comment-only input preserves pre + blocks export, and Follow append preserves prior diagram errors', async () => {
        jest.doMock('@hpcc-js/wasm-graphviz', () => ({
            Graphviz: {
                load: jest.fn().mockResolvedValue({
                    dot: (src: string) => {
                        if (src.trim().startsWith('//') || src.trim().startsWith('/*')) return '';
                        if (src.includes('digraph G {') && !src.includes('}')) throw new Error('syntax error');
                        return '<svg viewBox="0 0 10 10"><rect width="10" height="10"/></svg>';
                    },
                }),
            },
        }));

        await import('../src/index');

        // W6-05: comment-only Graphviz returns empty string -> error preserved & blocks export.
        await window.renderMarkdown('```dot\n// comment only\n```\n', {
            context: 'app',
            documentId: 'doc-w6-05',
            documentGeneration: 'gen-w6-05',
        });
        expect(document.querySelector('#markdown-preview .graphviz-diagram')).toBeNull();
        expect(document.querySelector('#markdown-preview pre code.language-dot')?.textContent).toContain('// comment only');
        expect(document.querySelector('#markdown-preview .graphviz-error')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'graphviz' });

        // W6-04: Follow append after failed dot fence keeps visible error, feedback, and export blocker.
        const base = 'Head\n\n~~~dot\ndigraph G {\n~~~\n\n';
        const followOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w6-04',
            documentGeneration: 'gen-w6-04-1',
        };
        await window.renderMarkdown(base, followOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, followOpts);
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'graphviz' });
        expect(document.querySelectorAll('#markdown-preview .error-feedback-trigger').length).toBe(1);

        const res = await window.renderMarkdown('after\n', {
            ...followOpts,
            followAppendBase: base.length,
        });
        expect(res).toBeUndefined();
        expect(document.querySelector('#markdown-preview .graphviz-error')).not.toBeNull();
        expect(document.querySelectorAll('#markdown-preview .error-feedback-trigger').length).toBe(1);
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'graphviz' });
    });

    test('W6-06, W6-09 & W6-10: Focus modal during pending theme refresh cannot hide diagram errors; retry recovery clears error; exportHTMLPackage blocks mixed theme', async () => {
        let rejectThemeRender: ((err: Error) => void) | null = null;
        let resolveThemeRender: ((val: { svg: string }) => void) | null = null;
        let mode: 'ok-light' | 'pending-fail' | 'pending-dark' | 'ok-dark' = 'ok-light';

        const renderMock = jest.fn().mockImplementation((_id: string, _code: string) => {
            if (mode === 'ok-light') {
                return Promise.resolve({ svg: '<svg viewBox="0 0 120 80"><text>LIGHT_SVG</text></svg>' });
            }
            if (mode === 'pending-fail') {
                return new Promise((_res, rej) => { rejectThemeRender = rej; });
            }
            if (mode === 'pending-dark') {
                return new Promise((res) => { resolveThemeRender = res; });
            }
            return Promise.resolve({ svg: '<svg viewBox="0 0 120 80"><text>DARK_SVG</text></svg>' });
        });

        jest.doMock('mermaid', () => ({
            __esModule: true,
            default: {
                initialize: jest.fn(),
                render: renderMock,
            },
        }));

        await import('../src/index');
        const { openDiagramFocus } = await import('../src/diagram-focus');

        await window.renderMarkdown('```mermaid\ngraph TD; A-->B\n```', {
            context: 'app',
            theme: 'default',
            documentId: 'doc-w6-06',
            documentGeneration: 'gen-w6-06',
        });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        // W6-10: Start pending dark refresh and immediately call exportHTMLPackage -> must reject mixed theme!
        mode = 'pending-dark';
        window.updateTheme('dark');
        const midPkg = await window.exportHTMLPackage();
        expect(midPkg.status).toBe('failed');
        expect(midPkg.error).toBe('theme-refresh-pending');

        resolveThemeRender!({ svg: '<svg viewBox="0 0 120 80"><text>DARK_SVG</text></svg>' });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const readyPkg = await window.exportHTMLPackage();
        expect(readyPkg.status).toBe('ok');
        expect(readyPkg.html).toContain('DARK_SVG');

        // W6-06: Start failing refresh, start prepareExport, open Focus modal during wait, then fail!
        mode = 'pending-fail';
        window.updateTheme('default');
        const exportPromise = window.prepareExport();
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        rejectThemeRender!(new Error('theme fail'));
        expect(await exportPromise).toEqual({ status: 'diagram', engine: 'mermaid' });
        expect(document.querySelector('body > section#diagram-focus')).toBeNull();

        // W6-09: Subsequent successful theme refresh removes wrapped .diagram-theme-error and unblocks export!
        mode = 'ok-dark';
        window.updateTheme('dark');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(document.querySelector('#markdown-preview .diagram-theme-error')).toBeNull();
    });

    test('W6-07: responsive <picture> image failing while another slow image loads still fails prepareExport', async () => {
        await import('../src/index');
        await window.renderMarkdown(
            '<picture><source srcset="wide.png" media="(min-width: 800px)"><img id="pic-img" src="small.png"></picture>\n\n<img id="slow-img" src="slow.png">',
            { context: 'app', documentId: 'doc-w6-07', documentGeneration: 'gen-w6-07' }
        );
        const imgs = Array.from(document.querySelectorAll<HTMLImageElement>('#markdown-preview img'));
        expect(imgs).toHaveLength(2);
        const [first, second] = imgs;

        let firstComplete = true;
        let firstNatWidth = 100;
        let firstCurrentSrc = 'https://example.test/small.png';
        Object.defineProperty(first, 'complete', { get: () => firstComplete, configurable: true });
        Object.defineProperty(first, 'naturalWidth', { get: () => firstNatWidth, configurable: true });
        Object.defineProperty(first, 'naturalHeight', { get: () => firstNatWidth, configurable: true });
        Object.defineProperty(first, 'currentSrc', { get: () => firstCurrentSrc, configurable: true });

        let secondComplete = false;
        Object.defineProperty(second, 'complete', { get: () => secondComplete, configurable: true });
        Object.defineProperty(second, 'naturalWidth', { get: () => (secondComplete ? 50 : 0), configurable: true });
        Object.defineProperty(second, 'naturalHeight', { get: () => (secondComplete ? 50 : 0), configurable: true });

        const exportPromise = window.prepareExport();
        await new Promise(r => setTimeout(r, 10));

        // While second is still pending, first switches candidate and fails!
        firstCurrentSrc = 'https://example.test/wide.png';
        firstNatWidth = 0;
        first.dispatchEvent(new Event('error'));
        expect(first.classList.contains('image-load-failed')).toBe(true);

        // Now second finishes loading.
        secondComplete = true;
        second.dispatchEvent(new Event('load'));

        expect(await exportPromise).toEqual({ status: 'image', imageCategory: 'remote', canChooseImageFolder: false });

        // Recovery clears the blocker.
        firstNatWidth = 200;
        first.dispatchEvent(new Event('load'));
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('W6-08 & W6-27: Focus opened during Quick Look selection wait is closed cleanly on commit; closeDiagramFocus returns boolean', async () => {
        jest.doMock('mermaid', () => ({
            __esModule: true,
            default: {
                initialize: jest.fn(),
                render: jest.fn().mockResolvedValue({ svg: '<svg viewBox="0 0 100 60"><rect width="100" height="60"/></svg>' }),
            },
        }));

        await import('../src/index');
        const { openDiagramFocus, closeDiagramFocus } = await import('../src/diagram-focus');

        expect(closeDiagramFocus()).toBe(false);

        await window.renderMarkdown('```mermaid\ngraph TD; A-->B\n```\n\nSelect me', {
            context: 'quicklook',
            documentId: 'doc-w6-08',
            documentGeneration: 'gen-w6-08-1',
        });

        const p = document.querySelector('#markdown-preview p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        // Start same-document reload (pauses on selection), open Focus while pending, then clear selection!
        const reloadPromise = window.renderMarkdown('# Replaced', {
            context: 'quicklook',
            documentId: 'doc-w6-08',
            documentGeneration: 'gen-w6-08-2',
        });
        await new Promise(r => setTimeout(r, 20));
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        expect(document.body.style.overflow).toBe('hidden');

        sel.removeAllRanges();
        await reloadPromise;

        expect(window.lastRenderStatus().status).toBe('completed');
        expect(document.querySelector('body > section#diagram-focus')).toBeNull();
        expect(document.body.style.overflow).not.toBe('hidden');
        expect(document.getElementById('reading-layout')?.getAttribute('aria-hidden')).toBeNull();
        expect(document.querySelector('#markdown-preview h1')?.textContent).toBe('Replaced');
        expect(window.closeDiagramFocus()).toBe(false);
    });

    test('W6-11: setFeedbackGeneration invalidating an in-flight render rejects waitForRenderComplete cleanly', async () => {
        let resolveMath: (() => void) | null = null;
        jest.doMock('../src/math-engine', () => ({
            renderMathSources: jest.fn().mockImplementation(() => new Promise(resolve => {
                resolveMath = () => resolve({ items: [], errors: [], css: '' });
            })),
        }));

        await import('../src/index');
        const renderPromise = window.renderMarkdown('$x$', { context: 'app', documentGeneration: 'gA' });
        const waitPromise = window.waitForRenderComplete();
        await new Promise(r => setTimeout(r, 10));
        expect(resolveMath).not.toBeNull();
        window.setFeedbackGeneration('gB', { sameDocument: false });
        resolveMath!();
        await renderPromise;

        expect(window.lastRenderStatus().status).toBe('invalidated');
        await expect(waitPromise).rejects.toThrow('Document changed during export');
    });

    test('W6-12 & W6-25: failed render clears previous filename, TOC, collapse button, and link status bar', async () => {
        let throwDiff = false;
        jest.doMock('../src/diff-engine', () => {
            const actual = jest.requireActual('../src/diff-engine');
            return {
                ...actual,
                computeLineDiff: (...args: Parameters<typeof actual.computeLineDiff>) => {
                    if (throwDiff) throw new Error('simulated diff error');
                    return actual.computeLineDiff(...args);
                },
            };
        });
        await import('../src/index');
        await window.renderMarkdown('# Alpha\n\n> Quoted\n\n[guide](https://example.org/start)', {
            context: 'quicklook',
            filename: 'old.md',
            documentId: 'doc-old',
            documentGeneration: 'gen-old',
        });

        // Hover link to make status bar visible (W6-25).
        const link = document.querySelector('#markdown-preview a')!;
        link.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        const bar = document.getElementById('link-status-bar')!;
        expect(bar.classList.contains('visible')).toBe(true);
        expect(bar.textContent).toContain('https://example.org/start');

        // Re-render plain doc -> status bar clears!
        await window.renderMarkdown('# Clean', { context: 'quicklook', filename: 'clean.md', documentId: 'doc-clean' });
        expect(bar.classList.contains('visible')).toBe(false);
        expect(bar.textContent).toBe('');

        // Force render error inside renderMarkdownImpl after a valid document with filename/TOC/blockquote.
        await window.renderMarkdown('# Alpha\n\n> Quoted', {
            context: 'quicklook',
            filename: 'old.md',
            documentId: 'doc-old-2',
            documentGeneration: 'gen-old-2',
        });
        expect(document.querySelector('.reading-filename')?.textContent).toBe('old.md');
        expect(document.querySelectorAll('#toc-container .toc-link').length).toBeGreaterThan(0);

        throwDiff = true;
        await window.renderMarkdown('# Broken', {
            context: 'quicklook',
            filename: 'broken.md',
            prevContent: '# Previous',
            documentId: 'doc-broken',
            documentGeneration: 'gen-broken',
        });
        throwDiff = false;
        expect(window.lastRenderStatus().status).toBe('failed');
        expect(document.querySelector('.reading-filename')?.textContent).toBe('');
        expect(document.querySelectorAll('#toc-container .toc-link')).toHaveLength(0);
    });

    test('W6-13: repeated diff renders and resetDocumentSurface prune disconnected nodes from diffStyledElements', async () => {
        await import('../src/index');
        const { getDiffStyledElementCountForTesting } = await import('../src/diff-animator');

        for (let i = 1; i <= 10; i++) {
            await window.renderMarkdown(`Paragraph v${i}`, {
                context: 'app',
                prevContent: `Paragraph v${i - 1}`,
                documentId: 'doc-w6-13',
            });
        }
        expect(getDiffStyledElementCountForTesting()).toBe(1);
        window.resetDocumentSurface();
        expect(getDiffStyledElementCountForTesting()).toBe(0);
    });

    test('W6-14: queued scroll resync and zoom RAFs from document A never apply to document B/C', async () => {
        const frames = new Map<number, FrameRequestCallback>();
        let nextFrameId = 1;
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            const id = nextFrameId++;
            frames.set(id, cb);
            return id;
        });
        jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(id => {
            frames.delete(id);
        });

        await import('../src/index');
        await window.renderMarkdown('# Doc A\n\nBody A', { context: 'app', documentId: 'doc-A' });

        Object.defineProperty(window, 'scrollY', { value: 440, configurable: true });
        window.resyncScrollPosition();
        window.requestZoomLevel(1.7);

        // Switch to Doc B and reset surface before old RAFs run.
        window.resetDocumentSurface();
        Object.defineProperty(window, 'scrollY', { value: 0, configurable: true });
        (window.scrollTo as jest.Mock).mockClear();
        await window.renderMarkdown('# Doc B\n\nBody B', { context: 'app', documentId: 'doc-B' });
        (window.scrollTo as jest.Mock).mockClear();

        // Drain any remaining RAFs.
        for (const cb of Array.from(frames.values())) cb(performance.now());
        expect(document.documentElement.style.getPropertyValue('--zoom-scale')).toBe('');
        expect(window.scrollTo).not.toHaveBeenCalledWith(expect.objectContaining({ top: 440 }));
    });

    test('W6-15: switching to a different document while Follow is active never sends mixed documentId to readingJourney', async () => {
        await import('../src/index');
        const journey = window.webkit!.messageHandlers!.readingJourney!.postMessage as jest.Mock;

        await window.renderMarkdown('# First', {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-A',
            documentGeneration: 'gen-A',
        });
        window.setQuickLookFollow(true);
        journey.mockClear();

        await window.renderMarkdown('# Second', {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-B',
            documentGeneration: 'gen-B',
        });

        const saves = journey.mock.calls.map(c => c[0]).filter(m => m.action === 'save');
        expect(saves.length).toBeGreaterThan(0);
        for (const msg of saves) {
            expect(msg.documentId).toBe('doc-B');
            expect(msg.generation).toBe('gen-B');
        }
    });

    test('W6-16: document without baseUrl does not inherit previous document base directory', async () => {
        await import('../src/index');
        await window.renderMarkdown('![A](pic.png)', {
            context: 'app',
            baseUrl: '/work/tree A',
            documentId: 'doc-base-A',
        });
        expect(document.head.querySelector('base')?.getAttribute('href')).toContain('/work/tree%20A/');

        window.resetDocumentSurface();
        expect(document.head.querySelector('base')).toBeNull();

        await window.renderMarkdown('![B](pic.png)', {
            context: 'app',
            documentId: 'doc-base-B',
        });
        expect(document.head.querySelector('base')).toBeNull();
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots).toHaveLength(0);
    });

    test('W6-17 & W6-18: Source mode preserves tail window sourceLineStart and matches Preview emoji heading slugs', async () => {
        await import('../src/index');
        const sample = 'top\n\n# Head\n\nlast';
        window.renderSource(sample, 'default', undefined, {
            context: 'app',
            sourceLineStart: 50,
            documentId: 'doc-w6-17',
        });
        const line53 = document.querySelector('#markdown-preview [data-source-line="53"]');
        expect(line53?.textContent).toBe('# Head');
        expect(window.navigateDocumentPosition({ line: 53 })).toBe(true);
        expect(line53?.scrollIntoView).toHaveBeenCalled();

        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('data-source-line="53"');

        // W6-18: Emoji heading slug parity across Preview and Source modes.
        const emojiDoc = '# Intro :smile:\n\nFirst\n\n# Intro\n\nSecond';
        await window.renderMarkdown(emojiDoc, { context: 'app', enableEmoji: true, documentId: 'doc-w6-18' });
        const previewIds = Array.from(document.querySelectorAll('#markdown-preview h1')).map(h => h.id);
        window.renderSource(emojiDoc, 'default', undefined, { context: 'app', enableEmoji: true, documentId: 'doc-w6-18' });
        const sourceIds = Array.from(document.querySelectorAll('#markdown-preview .source-diff-line[id]')).map(el => el.id);
        expect(sourceIds).toEqual(previewIds);
    });

    test('W6-19: Copy as Markdown preserves multi-block footnotes, sorts definitions in source order, and never duplicates inline footnotes', async () => {
        await import('../src/index');
        const { selectedContent } = await import('../src/selection-content');
        const multiDoc = 'See[^a].\n\n[^a]: first\n\n    second paragraph\n\n    - last';
        await window.renderMarkdown(multiDoc, { context: 'app', documentId: 'doc-w6-19-a' });
        const preview = document.getElementById('markdown-preview')!;
        const range = document.createRange();
        range.selectNodeContents(preview);
        expect(selectedContent(preview, range, 'markdown')).toBe(multiDoc);

        const inlineDoc = 'A ^[footnote] end';
        await window.renderMarkdown(inlineDoc, { context: 'app', documentId: 'doc-w6-19-b' });
        range.selectNodeContents(preview);
        expect(selectedContent(preview, range, 'markdown')).toBe(inlineDoc);

        const reverseDoc = 'First[^b], second[^a].\n\n[^a]: alpha\n\n[^b]: beta';
        await window.renderMarkdown(reverseDoc, { context: 'app', documentId: 'doc-w6-19-c' });
        range.selectNodeContents(preview);
        expect(selectedContent(preview, range, 'markdown')).toBe(reverseDoc);
    });

    test('W6-20: plain text copy preserves inline soft-break spacing and avoids double newline after hard break', async () => {
        await import('../src/index');
        const { blockPlainText } = await import('../src/block-copy');
        const preview = document.getElementById('markdown-preview')!;

        await window.renderMarkdown('**Hello**\n**World**\n\n[A](a)\n[B](b)\n\nOne  \nTwo', {
            context: 'app',
            documentId: 'doc-w6-20',
        });
        const [p1, p2, p3] = Array.from(preview.querySelectorAll('p'));
        expect(blockPlainText(p1)).toBe('Hello World');
        expect(blockPlainText(p2)).toBe('A B');
        expect(blockPlainText(p3)).toBe('One\nTwo');
    });

    test('W6-21: multiline standalone MathML preserves untouched author markup and full line range with YAML frontmatter', async () => {
        await import('../src/index');
        const { originalMathSource } = await import('../src/math-source-store');
        const { selectedContent } = await import('../src/selection-content');
        const doc = '---\ntitle: Math\n---\nstart\n\n<math display="block" data-author="keep">\n<mi>x</mi>\n</math>\n\nend';
        await window.renderMarkdown(doc, { context: 'app', documentId: 'doc-w6-21' });
        const preview = document.getElementById('markdown-preview')!;
        const holder = preview.querySelector<HTMLElement>('.flux-math-source')!;
        expect(holder).not.toBeNull();
        expect(holder.getAttribute('data-source-line')).toBe('6');
        expect(holder.getAttribute('data-source-line-end')).toBe('8');
        const stored = originalMathSource(holder);
        expect(stored).toBe('<math display="block" data-author="keep">\n<mi>x</mi>\n</math>');
        expect(stored).not.toContain('data-source-line');

        const range = document.createRange();
        range.selectNodeContents(preview);
        const copied = selectedContent(preview, range, 'markdown')!;
        expect(copied).toContain('<math display="block" data-author="keep">\n<mi>x</mi>\n</math>');
        expect(copied).not.toContain('data-source-line=');
    });

    test('W6-22: cross-container body Select All works for Quick Look selection copy and Follow selection protection', async () => {
        await import('../src/index');
        const { documentSelection } = await import('../src/follow-file');
        const selectionCopy = window.webkit!.messageHandlers!.selectionCopy!.postMessage as jest.Mock;

        await window.renderMarkdown('This is **bold**.', {
            context: 'quicklook',
            selectionCopy: true,
            documentId: 'doc-w6-22',
            documentGeneration: 'gen-w6-22',
        });
        const preview = document.getElementById('markdown-preview')!;
        const range = document.createRange();
        range.selectNodeContents(document.body);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        expect(documentSelection(preview)).toBe(true);
        window.copyQuickLookSelection?.('markdown');
        expect(selectionCopy).toHaveBeenCalledWith(expect.objectContaining({
            text: 'This is **bold**.',
        }));

        // Selecting strictly inside reading controls must NOT count as document selection.
        selectionCopy.mockClear();
        const controls = document.getElementById('reading-controls')!;
        controls.hidden = false;
        controls.append(document.createTextNode('Toolbar text'));
        const ctrlRange = document.createRange();
        ctrlRange.selectNodeContents(controls);
        sel.removeAllRanges();
        sel.addRange(ctrlRange);
        expect(documentSelection(preview)).toBe(false);
        window.copyQuickLookSelection?.('markdown');
        expect(selectionCopy).not.toHaveBeenCalled();
    });

    test('W6-23: IME composition ignores Enter and Escape in SearchUI until composition ends', async () => {
        await import('../src/index');
        await window.renderMarkdown('文甲\n\n文乙', { context: 'app', documentId: 'doc-w6-23' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        input.value = '文';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(counter.textContent).toBe('1/2');

        // Enter during composition must NOT advance match or preventDefault.
        const compEnter = new KeyboardEvent('keydown', { key: 'Enter', cancelable: true, bubbles: true });
        Object.defineProperty(compEnter, 'isComposing', { value: true });
        input.dispatchEvent(compEnter);
        expect(compEnter.defaultPrevented).toBe(false);
        expect(counter.textContent).toBe('1/2');

        // Escape during composition must NOT close search panel.
        const compEsc = new KeyboardEvent('keydown', { key: 'Escape', cancelable: true, bubbles: true });
        Object.defineProperty(compEsc, 'isComposing', { value: true });
        input.dispatchEvent(compEsc);
        expect(compEsc.defaultPrevented).toBe(false);
        expect(document.getElementById('search-container')!.style.display).toBe('flex');

        // Normal Enter advances after composition ends.
        const normalEnter = new KeyboardEvent('keydown', { key: 'Enter', cancelable: true, bubbles: true });
        input.dispatchEvent(normalEnter);
        expect(normalEnter.defaultPrevented).toBe(true);
        expect(counter.textContent).toBe('2/2');
    });

    test('W6-24: explicit theme stylesheets define dark/default overrides independent of OS prefers-color-scheme', () => {
        const stylesDir = path.join(__dirname, '..', 'src', 'styles');
        const themeCss = fs.readFileSync(path.join(stylesDir, 'theme-overrides.css'), 'utf8');
        expect(themeCss).toContain('[data-theme="dark"] .markdown-body');
        expect(themeCss).toContain('[data-theme="default"] .markdown-body');
        expect(themeCss).toContain('--bgColor-default: #0d1117');
        expect(themeCss).toContain('--bgColor-default: #ffffff');

        for (const file of ['search.css', 'help-overlay.css', 'callouts.css', 'blockquote-collapse.css', 'rtl.css', 'typst.css']) {
            const css = fs.readFileSync(path.join(stylesDir, file), 'utf8');
            expect(css).toContain('[data-theme="dark"]');
            // Every prefers-color-scheme: dark block must guard against explicit light/default theme.
            const mediaBlocks = css.split('@media (prefers-color-scheme: dark)').slice(1);
            for (const block of mediaBlocks) {
                expect(block.slice(0, 220)).toContain(':not([data-theme="default"])');
            }
        }
    });

    test('W6-26: ReadingStatus preserves math source text in formula-only and mixed headings', async () => {
        await import('../src/index');
        await window.renderMarkdown('# $x^2$\n\n## Eq $x + y$ and $y^2$\n\nBody', {
            context: 'app',
            documentId: 'doc-w6-26',
        });
        const current = document.querySelector('#reading-status .reading-current')!;
        expect(current.textContent).toBe('$x^2$');

        const h2 = document.querySelector<HTMLElement>('#markdown-preview h2')!;
        document.dispatchEvent(new CustomEvent('reading-heading', { detail: h2.id }));
        expect(current.textContent).toBe('Eq $x + y$ and $y^2$');
    });

    test('W6-28: uppercase language tags (ZH-CN, AR) localize search, copy, feedback, and workflow controls consistently', async () => {
        await import('../src/index');
        await window.renderMarkdown('# 标题\n\n```js\nconst a = 1;\n```\n\n$$\\undefinedmacro{1}$$', {
            context: 'quicklook',
            uiLanguage: 'ZH-CN',
            showCopyButtons: true,
            documentId: 'doc-w6-28-zh',
            documentGeneration: 'gen-w6-28-zh',
        });
        expect(document.documentElement.getAttribute('lang')).toBe('zh');
        window.showSearch();
        expect(document.querySelector<HTMLInputElement>('#search-container .search-input')?.placeholder).toBe('在页面中查找');
        expect(document.querySelector('#markdown-preview .block-copy-tools button')?.getAttribute('aria-label')).toBe('复制');
        expect(document.querySelector('#markdown-preview .error-feedback-trigger')?.textContent).toContain('反馈');

        await window.renderMarkdown('# عنوان\n\n```js\nconst b = 2;\n```', {
            context: 'quicklook',
            uiLanguage: 'AR',
            showCopyButtons: true,
            documentId: 'doc-w6-28-ar',
            documentGeneration: 'gen-w6-28-ar',
        });
        expect(document.documentElement.getAttribute('lang')).toBe('ar');
        expect(document.documentElement.getAttribute('dir')).toBe('rtl');
        expect(document.querySelector<HTMLInputElement>('#search-container .search-input')?.placeholder).toBe('البحث في الصفحة');
        expect(document.querySelector('#markdown-preview .block-copy-tools button')?.getAttribute('aria-label')).toBe('نسخ');
    });
});
