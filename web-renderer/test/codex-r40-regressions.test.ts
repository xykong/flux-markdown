/**
 * Regression suite for Round 40 Web Renderer audit (F-01..F-18).
 */
import * as fs from 'fs';
import * as path from 'path';
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { parseSVGLengthPx, resolveSVGExportDimensions, constrainSVGImage } from '../src/svg-image-layout';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { originalMathSource } from '../src/math-source-store';
import { diagramExportUnavailableReason } from '../src/diagram-actions';
import { rendererLabelsForLanguage, type SupportedLanguage } from '../src/renderer-strings';

const mermaidRenderMock = jest.fn();
const mermaidInitializeMock = jest.fn();

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: mermaidInitializeMock,
        render: mermaidRenderMock,
    },
}));

function buildFullShellDOM(): void {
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
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <article id="markdown-preview" class="markdown-body"></article>
            <aside id="toc-container"></aside>
        </div>
        <div id="link-status-bar"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-view-mode');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-can-open-in-host-app');
    document.documentElement.removeAttribute('data-file-backed');
    document.documentElement.removeAttribute('lang');
    document.documentElement.removeAttribute('dir');
    delete window.__fluxLang;
    delete window.__fluxContext;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
        },
    };
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
    Element.prototype.scrollIntoView = jest.fn();
}

describe('Round 40 Web Renderer Regressions (F-01..F-18)', () => {
    beforeAll(async () => {
        buildFullShellDOM();
        await import('../src/index');
    });

    beforeEach(() => {
        mermaidRenderMock.mockReset();
        mermaidInitializeMock.mockReset();
        window.resetDocumentSurface?.();
        buildFullShellDOM();
    });

    afterEach(() => {
        window.resetDocumentSurface?.();
        jest.restoreAllMocks();
    });

    async function ensureEntryLoaded(): Promise<void> {
        // Single entry instance shares WeakMap stores with top-level test imports;
        // `buildFullShellDOM()` preserves `document.body` so `installErrorFeedback` stays live.
    }

    test('F-01: Failed Mermaid theme refresh preserves author .diagram-theme-error SVG node, records feedback once, blocks both export gates, and recovers on retry', async () => {
        await ensureEntryLoaded();
        const fbSpy = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: fbSpy },
            },
        };
        const svgWithAuthorThemeClass =
            '<svg id="m1" viewBox="0 0 200 100" width="200" height="100">' +
            '<g class="node default diagram-theme-error" id="nodeA"><rect width="80" height="30"></rect><text>Plant</text></g>' +
            '<g class="node default" id="nodeB"><rect width="80" height="30"></rect><text>Grow</text></g>' +
            '</svg>';
        const darkSvgWithAuthorThemeClass =
            '<svg id="m1-dark" viewBox="0 0 200 100" width="200" height="100">' +
            '<g class="node default diagram-theme-error" id="nodeA"><rect width="80" height="30" fill="#222"></rect><text>Plant</text></g>' +
            '<g class="node default" id="nodeB"><rect width="80" height="30" fill="#222"></rect><text>Grow</text></g>' +
            '</svg>';

        mermaidRenderMock
            .mockResolvedValueOnce({ svg: svgWithAuthorThemeClass })
            .mockRejectedValueOnce(new Error('theme render failure'))
            .mockResolvedValueOnce({ svg: darkSvgWithAuthorThemeClass });

        window.setFeedbackGeneration?.('doc');
        await window.renderMarkdown(
            '```mermaid\nflowchart TD\nA[Plant] --> B[Grow]\nclassDef diagram-theme-error fill:#f88\nclass A diagram-theme-error\n```',
            { context: 'app', theme: 'light', documentGeneration: 'doc', documentId: 'doc-f01' }
        );

        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('#nodeA text')?.textContent).toBe('Plant');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        // Inject failure on dark theme switch.
        window.updateTheme('dark');
        const prepFailed = await window.prepareExport();
        expect(prepFailed).toEqual({ status: 'diagram', engine: 'mermaid' });

        const htmlFailed = await window.exportHTMLPackage();
        expect(htmlFailed.status).toBe('failed');
        expect(htmlFailed.error).toBe('theme-refresh-pending');

        // Author's SVG node A MUST survive untouched (both children intact!).
        const nodeA = root.querySelector('#nodeA')!;
        expect(nodeA).not.toBeNull();
        expect(nodeA.querySelector('rect')).not.toBeNull();
        expect(nodeA.querySelector('text')?.textContent).toBe('Plant');

        // Separate renderer-owned div notice exists and recorded feedback once.
        const ownedNotice = root.querySelector('div.mermaid-error.diagram-theme-error');
        expect(ownedNotice).not.toBeNull();
        await new Promise(r => setTimeout(r, 20));
        const mermaidRecords = fbSpy.mock.calls.filter(
            ([msg]) => msg && msg.action === 'record' && msg.kind === 'mermaid'
        );
        expect(mermaidRecords).toHaveLength(1);

        // Retry theme switch succeeds: tracked notice removed, dark SVG mounted, both gates recover.
        window.updateTheme('dark');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const htmlOk = await window.exportHTMLPackage();
        expect(htmlOk.status).toBe('ok');
        expect(root.querySelector('div.mermaid-error.diagram-theme-error')).toBeNull();
        expect(root.querySelector('.mermaid svg g.diagram-theme-error rect')?.getAttribute('fill')).toBe('#222');
    });

    test('F-02: Quick Look Follow does not duplicate multi-root HTML siblings across repeated appends', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        const base = '<p>A</p><p>B</p>';
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-f02',
            documentGeneration: 'gen-f02',
        };

        await window.renderMarkdown(base, opts);
        window.setQuickLookFollow?.(true);
        await window.renderMarkdown(base, opts);

        const append1 = '\n<p>C</p>';
        await window.renderMarkdown(append1, { ...opts, followAppendBase: base.length });
        window.clearDiffMarks?.();
        expect(Array.from(root.querySelectorAll('p')).map(p => p.textContent)).toEqual(['A', 'B', 'C']);

        const lenAfter1 = base.length + append1.length;
        const append2 = '\n<p>D</p>';
        await window.renderMarkdown(append2, { ...opts, followAppendBase: lenAfter1 });
        window.clearDiffMarks?.();
        const deltaTexts = Array.from(root.querySelectorAll('p')).map(p => p.textContent);
        expect(deltaTexts).toEqual(['A', 'B', 'C', 'D']);

        // Compare against a fresh full render of ABCD.
        window.resetDocumentSurface?.();
        await window.renderMarkdown(`${base}${append1}${append2}`, opts);
        const fullTexts = Array.from(root.querySelectorAll('p')).map(p => p.textContent);
        expect(deltaTexts).toEqual(fullTexts);
    });

    test('F-03: Author-defined Mermaid katex-error and mermaid-error classes do not trigger false errors or suppress recoloring', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;

        // 1. Author `classDef katex-error` on SVG <g> must NOT block export or standalone export.
        mermaidRenderMock.mockResolvedValueOnce({
            svg: '<svg id="mk1" viewBox="0 0 200 100" width="200" height="100">' +
                '<g class="node default katex-error"><rect width="80" height="30"></rect><text>Plant</text></g>' +
                '</svg>',
        });
        await window.renderMarkdown(
            '```mermaid\nflowchart TD\nA[Plant] --> B[Grow]\nclassDef katex-error fill:#f88\nclass A katex-error\n```',
            { context: 'app', theme: 'light', documentGeneration: 'gen-f03-katex' }
        );
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const hostKatex = root.querySelector('.mermaid')!;
        expect(diagramExportUnavailableReason(hostKatex)).toBeNull();

        // 2. Author `classDef mermaid-error` on SVG <g> must NOT prevent dark-mode theme recoloring.
        mermaidRenderMock
            .mockResolvedValueOnce({
                svg: '<svg id="mm1" viewBox="0 0 200 100" width="200" height="100">' +
                    '<g class="node default mermaid-error"><rect fill="#f88" width="80" height="30"></rect><text>Light</text></g>' +
                    '</svg>',
            })
            .mockResolvedValueOnce({
                svg: '<svg id="mm2" viewBox="0 0 200 100" width="200" height="100">' +
                    '<g class="node default mermaid-error"><rect fill="#444" width="80" height="30"></rect><text>Dark</text></g>' +
                    '</svg>',
            });
        await window.renderMarkdown(
            '```mermaid\nflowchart TD\nA[Plant] --> B[Grow]\nclassDef mermaid-error fill:#f88\nclass A mermaid-error\n```',
            { context: 'app', theme: 'light', documentGeneration: 'gen-f03-mermaid' }
        );
        expect(root.querySelector('.mermaid svg text')?.textContent).toBe('Light');
        window.updateTheme('dark');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(root.querySelector('.mermaid svg text')?.textContent).toBe('Dark');

        // 3. Control: Real Mermaid KaTeX parse error inside <foreignObject><span class="katex-error"> MUST block export.
        mermaidRenderMock.mockResolvedValueOnce({
            svg: '<svg id="mk2" viewBox="0 0 200 100" width="200" height="100">' +
                '<foreignObject width="120" height="40"><span class="katex-error" title="ParseError: KaTeX parse error">\\frac{1}</span></foreignObject>' +
                '</svg>',
        });
        await window.renderMarkdown(
            '```mermaid\nflowchart TD\nA["$$\\\\frac{1}$$"] --> B[Grow]\n```',
            { context: 'app', theme: 'light', documentGeneration: 'gen-f03-real-katex' }
        );
        expect(await window.prepareExport()).toEqual({ status: 'mathematics' });
        expect(diagramExportUnavailableReason(root.querySelector('.mermaid')!)).toBe('formula-error');
    });

    test('F-04: Exponential SVG dimensions parse cleanly, preserve sizing/export parity, and distinguish unknown dimensions from external SVGs', async () => {
        await ensureEntryLoaded();
        expect(parseSVGLengthPx('1e2')).toBe(100);
        expect(parseSVGLengthPx('1.5e2px')).toBe(150);
        expect(parseSVGLengthPx('.5e2')).toBe(50);
        expect(parseSVGLengthPx('-1e2')).toBeUndefined();
        expect(parseSVGLengthPx('0e2')).toBeUndefined();

        const expSvgNoVb = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="1e2" height="50"><rect width="100" height="50"/></svg>'
        );
        const decSvgNoVb = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50"><rect width="100" height="50"/></svg>'
        );
        const expSvgWithVb = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="1e2" height="50" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>'
        );
        const dimensionlessSvg = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
        );

        const imgVb = document.createElement('img');
        const normalized = constrainSVGImage(imgVb, expSvgWithVb);
        const decodedNormalized = decodeURIComponent(normalized.slice(normalized.indexOf(',') + 1));
        const parsedNorm = new DOMParser().parseFromString(decodedNormalized, 'image/svg+xml').documentElement as unknown as SVGSVGElement;
        expect(resolveSVGExportDimensions(parsedNorm)).toEqual({ width: 100, height: 50 });

        const root = document.getElementById('markdown-preview')!;
        for (const src of [expSvgNoVb, decSvgNoVb]) {
            await window.renderMarkdown(`![diagram](${src})`, { context: 'app', documentGeneration: `f04-${src.length}` });
            const img = root.querySelector<HTMLImageElement>('img')!;
            Object.defineProperty(img, 'naturalWidth', { value: 100, configurable: true });
            Object.defineProperty(img, 'naturalHeight', { value: 50, configurable: true });
            img.getBoundingClientRect = () => ({ width: 100, height: 50, top: 0, left: 0, right: 100, bottom: 50, x: 0, y: 0, toJSON() {} });
            img.dispatchEvent(new Event('load'));
            const host = img.closest('.svg-image-diagram')!;
            expect(diagramExportUnavailableReason(host)).toBeNull();
            const exportButtons = Array.from(host.querySelectorAll<HTMLButtonElement>('[data-diagram-action="copy"], [data-diagram-action="png"], [data-diagram-action="svg"]'));
            expect(exportButtons.length).toBe(3);
            expect(exportButtons.every(b => !b.disabled)).toBe(true);
        }

        // Embedded SVG without any dimensions gets `unknown-dimensions`, NOT `external-svg`.
        await window.renderMarkdown(`![no-dims](${dimensionlessSvg})`, { context: 'app', documentGeneration: 'f04-nodims' });
        const imgNoDims = root.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgNoDims, 'naturalWidth', { value: 100, configurable: true });
        Object.defineProperty(imgNoDims, 'naturalHeight', { value: 50, configurable: true });
        imgNoDims.getBoundingClientRect = () => ({ width: 100, height: 50, top: 0, left: 0, right: 100, bottom: 50, x: 0, y: 0, toJSON() {} });
        imgNoDims.dispatchEvent(new Event('load'));
        const hostNoDims = imgNoDims.closest('.svg-image-diagram')!;
        expect(diagramExportUnavailableReason(hostNoDims)).toBe('unknown-dimensions');
        const exportBtn = hostNoDims.querySelector<HTMLButtonElement>('[data-diagram-action="svg"]')!;
        expect(exportBtn.disabled).toBe(true);
        expect(exportBtn.title).toContain('dimensions');
        expect(exportBtn.title).not.toContain('external');
    });

    test('F-05: Picture unconditional source governs provenance and recovery over unused mixed img fallback', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;

        // 1. Unconditional local <source> + mixed <img> fallback -> local + Choose Image Folder on BOTH surfaces.
        await window.renderMarkdown(
            '<picture><source srcset="local.png 1x"><img srcset="other.png 1x, https://img.example.org/b.png 2x"></picture>',
            { context: 'app', isFileBacked: true, canChooseImageFolder: true, documentGeneration: 'f05-local' }
        );
        const imgLocal = root.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgLocal, 'currentSrc', { value: '', configurable: true });
        imgLocal.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));
        expect(imgLocal.dataset.imageProvenance).toBe('local');
        expect(imgLocal.dataset.chooseImageFolder).toBe('true');
        const localRecoverBtn = root.querySelector<HTMLButtonElement>('.error-feedback-recover')!;
        expect(localRecoverBtn.textContent).toBe('Choose Image Folder…');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'local',
            canChooseImageFolder: true,
        });

        // 2. Unconditional remote <source> + mixed <img> fallback -> remote + Try Again (NOT Open in Editor).
        await window.renderMarkdown(
            '<picture><source srcset="https://img.example.org/a.png 1x"><img srcset="other.png 1x, https://img.example.org/b.png 2x"></picture>',
            { context: 'app', isFileBacked: true, canChooseImageFolder: true, documentGeneration: 'f05-remote' }
        );
        const imgRemote = root.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgRemote, 'currentSrc', { value: '', configurable: true });
        imgRemote.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));
        expect(imgRemote.dataset.imageProvenance).toBe('remote');
        expect(imgRemote.dataset.chooseImageFolder).toBeUndefined();
        const remoteRecoverBtn = root.querySelector<HTMLButtonElement>('.error-feedback-recover')!;
        expect(remoteRecoverBtn.textContent).toBe('Try Again');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'remote',
            canChooseImageFolder: false,
        });

        // 3. Conditional <source> + mixed <img> fallback -> ambiguous ('unknown' / 'mixed').
        await window.renderMarkdown(
            '<picture><source media="(min-width: 800px)" srcset="local.png 1x"><img srcset="https://img.example.org/b.png 2x"></picture>',
            { context: 'app', isFileBacked: true, canChooseImageFolder: true, documentGeneration: 'f05-cond' }
        );
        const imgCond = root.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(imgCond, 'currentSrc', { value: '', configurable: true });
        imgCond.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));
        expect(imgCond.dataset.imageProvenance).toBe('unknown');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'mixed',
            canChooseImageFolder: false,
        });
    });

    test('F-06: Typst transpiler preserves norm/abs bars after leading-dot numeric coefficients in Quick Look and Finder', async () => {
        await ensureEntryLoaded();
        expect(transpileTypstToLatex('.5norm(x)')).toContain('\\lVert');
        expect(transpileTypstToLatex('.5norm(x)')).toContain('\\rVert');
        expect(transpileTypstToLatex('.5abs(x)')).toContain('\\lvert');
        expect(transpileTypstToLatex('.5abs(x)')).toContain('\\rvert');
        expect(transpileTypstToLatex('+.5norm(x)')).toContain('\\lVert');
        // Controls: identifiers containing digits or letters before dot stay identifiers.
        expect(transpileTypstToLatex('x2norm(y)')).not.toContain('\\lVert');
        expect(transpileTypstToLatex('a.5norm(y)')).not.toContain('\\lVert');

        const root = document.getElementById('markdown-preview')!;
        for (const ctx of ['quicklook', 'finder'] as const) {
            await window.renderMarkdown('```typst\n.5norm(x)\n```', {
                context: ctx,
                documentGeneration: `f06-${ctx}`,
            });
            const mml = root.querySelector('mjx-assistive-mml')?.textContent || '';
            expect(mml).toContain('‖');
        }
    });

    test('F-07: Reference definition detection scans linearly once per parse and stays isolated across reused parsers', () => {
        const md = new MarkdownIt({ html: true });
        installMathSyntax(md, 'f07');

        const counts: number[] = [];
        const origExec = RegExp.prototype.exec;
        for (const n of [100, 200, 400]) {
            let defRegexHits = 0;
            RegExp.prototype.exec = function (this: RegExp, str: string) {
                if (this.source === '^\\[((?:\\\\.|[^\\]\\\\])+)\\]:[ \\t]*(.*)$') {
                    defRegexHits++;
                }
                return origExec.call(this, str);
            };
            try {
                const doc = '$$\na\n\n[x][y]\n\nb\n$$\n\n'.repeat(n);
                md.parse(doc, {});
            } finally {
                RegExp.prototype.exec = origExec;
            }
            counts.push(defRegexHits);
        }
        // Strictly linear O(n): one document scan per parse (NOT 80,000 / 320,000 / 1,280,000!).
        expect(counts[1]).toBeLessThanOrEqual(counts[0] * 2 + 10);
        expect(counts[2]).toBeLessThanOrEqual(counts[0] * 4 + 20);
        expect(counts[2]).toBeLessThan(5000);

        // Control: `(x)(y)` triggers zero reference-definition scans.
        let controlHits = 0;
        RegExp.prototype.exec = function (this: RegExp, str: string) {
            if (this.source === '^\\[((?:\\\\.|[^\\]\\\\])+)\\]:[ \\t]*(.*)$') {
                controlHits++;
            }
            return origExec.call(this, str);
        };
        try {
            md.parse('$$\na\n\n(x)(y)\n\nb\n$$\n\n'.repeat(100), {});
        } finally {
            RegExp.prototype.exec = origExec;
        }
        expect(controlHits).toBe(0);

        // Isolation across reused parser: doc1 defines `[doc]`, doc2 does NOT.
        const docWithDef = '$$\nunfinished\n\n[Manual][doc]\n\n$$\nx^2\n$$\n\n[doc]: https://example.org';
        const docWithoutDef = '$$\na\n\n[Manual][doc]\n\nb\n$$';
        const isoMd = new MarkdownIt({ html: true });
        const isoSources = installMathSyntax(isoMd, 'f07-iso2');
        const envShared = {};
        isoMd.render(docWithDef, envShared);
        expect(isoSources.map(s => s.raw)).toEqual(['$$\nx^2\n$$']);
        isoMd.render(docWithoutDef, {});
        expect(isoSources.map(s => s.raw)).toEqual([docWithoutDef]);
    });

    test('F-08: Price followed by comma and short or accented label does not consume next inline formula', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        for (const [doc, expected] of [
            ['Price $5, y=$x$.', ['$x$']],
            ['Prix $5, coût=$x$.', ['$x$']],
            ['$5 = y$', ['$5 = y$']],
            ['$5, x$', ['$5, x$']],
        ] as const) {
            await window.renderMarkdown(doc, { context: 'app' });
            const sources = Array.from(root.querySelectorAll('.flux-math-source')).map(el => originalMathSource(el));
            expect(sources).toEqual(expected);
        }
    });

    test('F-09: Unmatched display opener preserves Unicode bare link and following equation', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        const doc = '$$\nunfinished\n\n[Manual](指南)\n\n$$\nx^2\n$$';
        await window.renderMarkdown(doc, { context: 'app' });
        const link = root.querySelector<HTMLAnchorElement>('a');
        expect(link).not.toBeNull();
        expect(link?.textContent).toBe('Manual');
        expect(decodeURIComponent(link?.getAttribute('href') || '')).toBe('指南');
        const sources = Array.from(root.querySelectorAll('.flux-math-source')).map(el => originalMathSource(el));
        expect(sources).toEqual(['$$\nx^2\n$$']);

        // Control: bracketed math stays a single equation.
        const mathControl = '$$\n[f](x)\n\n[x](a + b)\n$$';
        await window.renderMarkdown(mathControl, { context: 'app' });
        const controlSources = Array.from(root.querySelectorAll('.flux-math-source')).map(el => originalMathSource(el));
        expect(controlSources).toEqual([mathControl]);
    });

    test('F-10: Display MathML inside prose stays valid phrasing HTML and does not split exported paragraphs', async () => {
        await ensureEntryLoaded();
        for (const copyButtons of [false, true]) {
            await window.renderMarkdown('Before <math display="block"><mi>x</mi></math> after.', {
                context: 'app',
                showCopyButtons: copyButtons,
                documentGeneration: `f10-${copyButtons}`,
            });
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
            const pkg = await window.exportHTMLPackage();
            expect(pkg.status).toBe('ok');
            const parsed = new DOMParser().parseFromString(pkg.html, 'text/html');
            const preview = parsed.getElementById('markdown-preview')!;
            const paragraphs = Array.from(preview.querySelectorAll('p'));
            expect(paragraphs).toHaveLength(1);
            expect(paragraphs[0].querySelector('div')).toBeNull();
            expect(paragraphs[0].querySelector('span.flux-math-source.flux-math-display-inline')).not.toBeNull();
            expect(paragraphs[0].textContent).toContain('Before');
            expect(paragraphs[0].textContent).toContain('after.');
            expect(preview.textContent?.indexOf('Before')).toBeLessThan(preview.textContent?.indexOf('after.') ?? -1);
        }
    });

    test('F-11: Copy as Markdown preserves strikethrough, insertion, highlight, links, and subscripts across round-trip', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        const doc = '~~deleted~~ ++new++ ==urgent== H~2~O [source][ref]\n\n[ref]: https://example.org';
        await window.renderMarkdown(doc, { context: 'app' });
        const p = root.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        const copied = selectedContent(root, range, 'markdown');
        expect(copied).toBe('~~deleted~~ ++new++ ==urgent== H~2~O [source](https://example.org)');

        // Round-trip the copied Markdown back into the renderer.
        await window.renderMarkdown(copied!, { context: 'app' });
        expect(root.querySelector('s')?.textContent).toBe('deleted');
        expect(root.querySelector('ins')?.textContent).toBe('new');
        expect(root.querySelector('mark')?.textContent).toBe('urgent');
        expect(root.querySelector('sub')?.textContent).toBe('2');
        expect(root.querySelector<HTMLAnchorElement>('a')?.getAttribute('href')).toBe('https://example.org');

        // Delimiter collisions escape literal tildes or fall back to safe inline HTML so
        // round-tripping never produces broken syntax or unintended subscripts.
        await window.renderMarkdown('<del>~tilde</del> [source][ref]\n\n[ref]: https://example.org', { context: 'app' });
        const p2 = root.querySelector('p')!;
        const r2 = document.createRange();
        r2.selectNodeContents(p2);
        const copiedCollision = selectedContent(root, r2, 'markdown')!;
        expect(copiedCollision).not.toContain('~~~tilde~~');
        await window.renderMarkdown(copiedCollision, { context: 'app' });
        expect(root.querySelector('s, del')?.textContent).toBe('~tilde');
        expect(root.querySelector('sub')).toBeNull();

        await window.renderMarkdown('<del>x</del>~y [source][ref]\n\n[ref]: https://example.org', { context: 'app' });
        const p3 = root.querySelector('p')!;
        const r3 = document.createRange();
        r3.selectNodeContents(p3);
        const copiedTouching = selectedContent(root, r3, 'markdown')!;
        expect(copiedTouching).toContain('<del>x</del>');
        await window.renderMarkdown(copiedTouching, { context: 'app' });
        expect(root.querySelector('del')?.textContent).toBe('x');
        expect(root.querySelector('p')?.textContent).toContain('x~y');
    });

    test('F-12: Missing section notice offers Open in FluxMarkdown in Finder and closes Help before opening visible Find in App', async () => {
        await ensureEntryLoaded();
        const fbSpy = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: fbSpy },
            },
        };

        // 1. Finder context: no Find button; offers supported Open in FluxMarkdown recovery.
        window.setFeedbackGeneration?.('f12-finder');
        await window.renderMarkdown('[details](#gone)', {
            context: 'finder',
            canOpenInHostApp: true,
            documentGeneration: 'f12-finder',
        });
        document.querySelector<HTMLAnchorElement>('#markdown-preview a')!.click();
        const finderNotice = document.getElementById('flux-link-open-failure-notice')!;
        expect(finderNotice).not.toBeNull();
        expect(finderNotice.querySelector('.link-open-failure-find')).toBeNull();
        const recoverBtn = finderNotice.querySelector<HTMLButtonElement>('.link-open-failure-recover')!;
        expect(recoverBtn).not.toBeNull();
        expect(recoverBtn.textContent).toBe('Open in FluxMarkdown');
        expect(window.toggleSearchWithStatus?.()).toBe('unavailable');
        recoverBtn.click();
        expect(fbSpy).toHaveBeenCalledWith(expect.objectContaining({
            action: 'recover',
            kind: 'link',
            recoveryAction: 'openDocument',
        }));

        // 2. App context with Help open: clicking Find closes Help, opens visible search outside aria-hidden, focuses input, and dismisses notice.
        window.setFeedbackGeneration?.('f12-app');
        await window.renderMarkdown('[details](#gone)\n\n# Body', {
            context: 'app',
            documentGeneration: 'f12-app',
        });
        document.querySelector<HTMLAnchorElement>('#markdown-preview a')!.click();
        expect(window.showHelp?.()).toBe(true);
        const helpEl = document.getElementById('help-overlay')!;
        expect(helpEl.classList.contains('help-overlay-visible')).toBe(true);
        const searchContainer = document.getElementById('search-container')!;
        expect(searchContainer.getAttribute('aria-hidden')).toBe('true');

        const findBtn = helpEl.querySelector<HTMLButtonElement>('.link-open-failure-find')!;
        expect(findBtn).not.toBeNull();
        findBtn.click();

        expect(helpEl.classList.contains('help-overlay-visible')).toBe(false);
        expect(searchContainer.getAttribute('aria-hidden')).toBeNull();
        expect(searchContainer.style.display).toBe('flex');
        expect(document.activeElement).toBe(searchContainer.querySelector('input'));
        expect(document.getElementById('flux-link-open-failure-notice')).toBeNull();
    });

    test('F-13: Clicking a link to a hidden section keeps it hidden, shows recovery notice, and records feedback', async () => {
        await ensureEntryLoaded();
        const fbSpy = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: fbSpy },
            },
        };
        window.setFeedbackGeneration?.('f13-doc');
        await window.renderMarkdown(
            '[hidden](#private)\n\n<div hidden id="private">secret</div>\n\n<details><summary>More</summary><p id="inside">Visible after expand</p></details>\n\n[open](#inside)',
            { context: 'app', documentGeneration: 'f13-doc' }
        );
        const root = document.getElementById('markdown-preview')!;
        const hiddenDiv = root.querySelector<HTMLElement>('#private')!;
        const hiddenLink = root.querySelector<HTMLAnchorElement>('a[href="#private"]')!;
        hiddenLink.click();

        // Authored hidden content MUST stay hidden.
        expect(hiddenDiv.hidden).toBe(true);
        const notice = document.getElementById('flux-link-open-failure-notice')!;
        expect(notice).not.toBeNull();
        expect(notice.textContent).toContain(rendererLabelsForLanguage('en').hiddenSectionTarget);
        expect(fbSpy).toHaveBeenCalledWith(expect.objectContaining({ action: 'record', kind: 'link' }));

        // Control: expandable <details> target still expands and jumps cleanly.
        const detailsEl = root.querySelector<HTMLDetailsElement>('details')!;
        expect(detailsEl.open).toBe(false);
        root.querySelector<HTMLAnchorElement>('a[href="#inside"]')!.click();
        expect(detailsEl.open).toBe(true);
    });

    test('F-14: Reading state restoration follows heading when a prepended non-heading div inherits the heading ID', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy as unknown as typeof window.scrollBy;

        await window.renderMarkdown('# Overview\n\n## News\n\ntext\n\n## Close', {
            context: 'app',
            documentId: 'doc-f14',
        });
        const h2Before = root.querySelector<HTMLElement>('h2#news')!;
        expect(h2Before).not.toBeNull();
        // Position ## News at top=88 so captureReadingState picks it.
        const mockRect = (top: number) => () => ({
            top, bottom: top + 30, left: 0, right: 600, width: 600, height: 30, x: 0, y: top, toJSON() {},
        });
        root.querySelector<HTMLElement>('h1')!.getBoundingClientRect = mockRect(10);
        h2Before.getBoundingClientRect = mockRect(88);
        root.querySelector<HTMLElement>('p')!.getBoundingClientRect = mockRect(140);
        root.querySelectorAll<HTMLElement>('h2')[1]!.getBoundingClientRect = mockRect(220);

        const captured = window.captureReadingState();
        expect(captured.id).toBe('news');
        expect(captured.kind).toBe('heading');
        expect(captured.top).toBe(88);

        // Prepend `<div id="news">Other</div>` so `## News` shifts to `id="news-2"`.
        await window.renderMarkdown('<div id="news">Other</div>\n\n# Overview\n\n## News\n\ntext\n\n## Close', {
            context: 'app',
            documentId: 'doc-f14',
        });
        const divNews = root.querySelector<HTMLElement>('div#news')!;
        const h2NewsShifted = root.querySelector<HTMLElement>('h2#news-2')!;
        expect(divNews).not.toBeNull();
        expect(h2NewsShifted).not.toBeNull();
        divNews.getBoundingClientRect = mockRect(125);
        h2NewsShifted.getBoundingClientRect = mockRect(604);

        scrollBySpy.mockClear();
        window.restoreReadingState(captured);
        // Must scroll to h2#news-2 (604 - 88 = +516), NOT div#news (125 - 88 = +37).
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 516 }));

        // Control: an explicitly anchored `<div id="news">` snapshot (`kind: 'block'`) stays bound to `<div id="news">`.
        const divSnapshot = { ...captured, kind: 'block' as const, top: 88 };
        scrollBySpy.mockClear();
        window.restoreReadingState(divSnapshot);
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 37 }));
    });

    test('F-16: Highlighted fenced code blocks preserve authored language during DOM-to-Markdown conversion', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        for (const lang of ['js', 'typescript', 'py', 'unknownlang']) {
            const doc = `> [source][ref]\n>\n> ~~~${lang}\n> foo()\n> ~~~\n\n[ref]: https://example.org`;
            await window.renderMarkdown(doc, { context: 'app' });
            const quote = root.querySelector('blockquote')!;
            const range = document.createRange();
            range.selectNodeContents(quote);
            const copied = selectedContent(root, range, 'markdown')!;
            expect(copied).toContain(`\`\`\`${lang}`);
            expect(copied).toContain('foo()');
        }
    });

    test('F-17: Standalone MathML source copy preserves exact LF, CRLF, and CR line endings including after YAML front matter', async () => {
        await ensureEntryLoaded();
        const root = document.getElementById('markdown-preview')!;
        for (const [doc, expected] of [
            ['<math display="block">\r\n<mi>x</mi>\r\n</math>', '<math display="block">\r\n<mi>x</mi>\r\n</math>'],
            ['<math display="block">\r<mi>x</mi>\r</math>', '<math display="block">\r<mi>x</mi>\r</math>'],
            ['<math display="block">\n<mi>x</mi>\n</math>', '<math display="block">\n<mi>x</mi>\n</math>'],
            ['---\r\ntitle: Demo\r\n---\r\n\r\n<math display="block">\r\n<mi>x</mi>\r\n</math>', '<math display="block">\r\n<mi>x</mi>\r\n</math>'],
        ] as const) {
            await window.renderMarkdown(doc, { context: 'app' });
            const mathEl = root.querySelector('.flux-math-source')!;
            expect(originalMathSource(mathEl)).toBe(expected);
            expect(blockPlainText(mathEl)).toBe(expected);
        }
    });

    test('F-18: All src/ paths referenced in web-renderer/AGENTS.md exist on disk', () => {
        const agentsPath = path.resolve(__dirname, '../AGENTS.md');
        const text = fs.readFileSync(agentsPath, 'utf8');
        const matches = Array.from(text.matchAll(/`(src\/[A-Za-z0-9._/-]+\.ts)`/g)).map(m => m[1]);
        expect(matches.length).toBeGreaterThan(10);
        expect(matches).toContain('src/tsv.ts');
        expect(matches).not.toContain('src/tsv-renderer.ts');
        for (const rel of matches) {
            expect(fs.existsSync(path.resolve(__dirname, '..', rel))).toBe(true);
        }
    });

    // F-15 (module-reset listener replacement) lives in codex-r40-reimport-listeners.test.ts
    // so resetModules() never disconnects top-level helper WeakMaps in this suite (R41 F-13).
});
