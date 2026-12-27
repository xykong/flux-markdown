/**
 * @jest-environment jsdom
 *
 * Round 15 Web Renderer Regressions (W15-01..W15-24).
 */
import fs from 'fs';
import path from 'path';
import { TextEncoder, TextDecoder } from 'util';
import { prepareAndApplyVegaThemeForTesting, renderMermaidDiagrams, renderTypstDiagrams } from '../src/diagram-engines';
import { transpileTypstToLatex, renderTypstViaTranspilation } from '../src/typst-renderer';
import { extractFrontMatter, renderFrontMatterHtml } from '../src/frontmatter';
import { getCurrentReadingZoom, requestReadingZoom, setReadingZoom } from '../src/reading-zoom';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { openDiagramFocus, isDiagramFocusOpen, closeDiagramFocus } from '../src/diagram-focus';
import { requestDiagramAction } from '../src/diagram-actions';
import { SearchEngine } from '../src/search';
import { selectedContent } from '../src/selection-content';

const mockMermaidRender = jest.fn(async (id: string, code: string) => {
    if (code.length > 50000) {
        // Reproduce real Mermaid 11.17.2 fallback node ID (`<svgId>-flowchart-a-0`) + `#faa` fill.
        return {
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="320" height="80"><g class="nodes"><g class="node" id="${id}-flowchart-a-0" style="fill:#faa"><rect width="260" height="40" style="fill:#faa"/><text>Maximum text size in diagram exceeded</text></g></g></svg>`,
        };
    }
    return {
        svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 100" width="240" height="100"><g class="nodes"><g class="node" id="${id}-flowchart-A-0"><text>${code.includes('Alpha') ? 'Alpha' : 'NodeA'}</text></g></g></svg>`,
    };
});

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: (id: string, code: string) => mockMermaidRender(id, code),
    },
}));

function setupShell(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls"><div id="reading-toolbar"></div><div id="collapse-btn-container"></div></div>
        <div id="reading-status"></div>
        <div id="toc-container"></div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout"><div id="markdown-preview" class="markdown-body"></div></div>
        <div id="loading-status"></div>
    `;
    return document.getElementById('markdown-preview')!;
}

describe('Codex Round 15 Web Renderer Regressions (W15-01..W15-24)', () => {
    beforeAll(async () => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
        if (!window.crypto) {
            Object.defineProperty(window, 'crypto', {
                value: { getRandomValues: (arr: Uint32Array) => arr.fill(123456) },
                configurable: true,
            });
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setupShell();
        await import('../src/index');
    });

    beforeEach(() => {
        mockMermaidRender.mockClear();
        window.resetDocumentSurface();
        setupShell();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
            },
        };
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.hideSearch();
        window.getSelection()?.removeAllRanges();
        jest.restoreAllMocks();
    });

    test('W15-01: Mermaid 11 prefixed fallback node IDs and comment-disguised over-limit charts are caught on initial render and theme refresh', async () => {
        // 1) Over-limit chart with Mermaid 11 prefixed fallback ID (`mermaid-1-0-svg-flowchart-a-0`)
        const bigLines = ['graph TB'];
        for (let i = 0; i < 600; i++) {
            bigLines.push(`  n${i}["Weather station sensor reading payload ${i} ${'x'.repeat(70)}"] --> n${i + 1}`);
        }
        const bigMermaid = '```mermaid\n' + bigLines.join('\n') + '\n```';
        await window.renderMarkdown(bigMermaid, { context: 'app', documentId: 'w15-01-big', documentGeneration: 'g-w15-01-1' });
        expect(document.querySelector('#markdown-preview .mermaid-size-limit-error')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'mermaid' });

        // 2) Over-limit chart containing a comment with the sentinel phrase must NOT defeat detection
        const commentOverLimit = '```mermaid\n%% Maximum text size in diagram exceeded\n' + bigLines.join('\n') + '\n```';
        await window.renderMarkdown(commentOverLimit, { context: 'app', documentId: 'w15-01-comment', documentGeneration: 'g-w15-01-2' });
        expect(document.querySelector('#markdown-preview .mermaid-size-limit-error')).not.toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'mermaid' });

        // 3) Theme refresh returning Mermaid 11 prefixed fallback ID (`mermaid-theme-N-flowchart-a-0`) fails theme refresh cleanly
        await window.renderMarkdown('```mermaid\ngraph TB\n  A --> B\n```', { context: 'app', documentId: 'w15-01-theme', documentGeneration: 'g-w15-01-3' });
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        mockMermaidRender.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg"><g class="node" id="${id}-flowchart-a-0" style="fill:#faa"><text>Maximum text size in diagram exceeded</text></g></svg>`,
        }));
        window.updateTheme('dark');
        expect(await window.prepareExport()).toEqual({ status: 'diagram', engine: 'mermaid' });

        // 4) Intentionally authored single-node flowchart with the warning text is NOT misclassified
        mockMermaidRender.mockImplementationOnce(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg"><g class="node" id="${id}-flowchart-a-0" style="fill:#faa"><text>Maximum text size in diagram exceeded</text></g></svg>`,
        }));
        await window.renderMarkdown('```mermaid\ngraph TB\na[Maximum text size in diagram exceeded]\nstyle a fill:#faa\n```', {
            context: 'app',
            documentId: 'w15-01-author',
            documentGeneration: 'g-w15-01-4',
        });
        expect(document.querySelector('#markdown-preview .mermaid-size-limit-error')).toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('W15-02: Typst fences with long arrows (--> and <-->) survive sanitization into MathJax output and missing map entries fail closed', async () => {
        for (const expr of ['x --> y', 'x <--> y']) {
            await window.renderMarkdown('```typst\n' + expr + '\n```', {
                context: 'quicklook',
                documentId: `w15-02-${expr}`,
                documentGeneration: `g-w15-02-${expr}`,
            });
            const paths = document.querySelectorAll('#markdown-preview .typst-math-block svg path');
            expect(paths.length).toBeGreaterThanOrEqual(3);
            expect(document.querySelector('#markdown-preview .typst-error')).toBeNull();
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
            const pkg = await window.exportHTMLPackage();
            expect(pkg.status).toBe('ok');
            expect(pkg.html).toContain('<path');
        }

        // Missing render-local table entry must become an owned .typst-error instead of silently rendering empty!
        const root = setupShell();
        root.innerHTML = '<div class="typst-placeholder" data-typst-id="missing-id" data-typst-lang="typst"></div>';
        await renderTypstDiagrams([root], root, 'quicklook', false, () => true, () => {}, undefined, { typstSources: new Map() });
        expect(root.querySelector('.typst-error')).not.toBeNull();
    });

    test('W15-03: Typst bare similarity relation ~ renders operator 223C matching ∼ and tilde.op while preserving ~> and <~ arrows', async () => {
        const htmlBare = await renderTypstViaTranspilation('x ~ y');
        const htmlUnicode = await renderTypstViaTranspilation('x ∼ y');
        const htmlNamed = await renderTypstViaTranspilation('x tilde.op y');

        for (const html of [htmlBare, htmlUnicode, htmlNamed]) {
            expect(html).toContain('data-c="223C"');
            expect(html).not.toContain('data-c="A0"');
        }
        const tpl = document.createElement('template');
        tpl.innerHTML = htmlBare;
        expect(tpl.content.querySelector('mjx-assistive-mml')?.textContent).toContain('∼');

        // Squiggly arrows transpile to verified MathJax-supported glyphs with zero error nodes (R42 F-06).
        const htmlRight = await renderTypstViaTranspilation('x ~> y');
        const htmlLeft = await renderTypstViaTranspilation('x <~ y');
        expect(htmlRight).toContain('⇝');
        expect(htmlLeft).toContain('⇜');
        expect(htmlRight).not.toContain('merror');
        expect(htmlLeft).not.toContain('merror');
    });

    test('W15-04: Quoted Typst string literals preserve %, _, &, escaped quotes alongside real subscripts', async () => {
        const pctHtml = await renderTypstViaTranspilation('x "100%" y');
        const tplPct = document.createElement('template');
        tplPct.innerHTML = pctHtml;
        expect(tplPct.content.querySelector('mjx-assistive-mml')?.textContent).toContain('100%');
        expect(pctHtml).toContain('data-c="25"'); // '%' glyph in MathJax SVG

        const subAndAmp = await renderTypstViaTranspilation('a_i + "a_b" + "a&b" + "say \\"hi\\""');
        const tplMixed = document.createElement('template');
        tplMixed.innerHTML = subAndAmp;
        const mml = tplMixed.content.querySelector('mjx-assistive-mml');
        expect(mml?.querySelector('msub')).not.toBeNull();
        expect(mml?.textContent).toContain('a_b');
        expect(mml?.textContent).toContain('a&b');
        expect(mml?.textContent).toContain('say "hi"');

        // Full pipeline export check for quoted % and _
        await window.renderMarkdown('```typst\nx "100%" y + "a_b" + "a&b"\n```', {
            context: 'quicklook',
            documentId: 'w15-04-full',
            documentGeneration: 'g-w15-04',
        });
        expect(document.querySelector('#markdown-preview .typst-error')).toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('W15-05: Real Vega 6 and Vega-Lite 6 render light text on color(srgb 0 0 0), hwb(0 0% 100%), rebeccapurple, and preserve explicit mark colors', async () => {
        const { execFileSync } = await import('child_process');
        const rootDir = path.resolve(__dirname, '..');
        const darkBackdrops = ['color(srgb 0 0 0)', 'hwb(0 0% 100%)', 'rebeccapurple', '#663399', 'oklch(0.1 0 0)'];

        // Pre-compile themed Vega specs through production prepareAndApplyVegaThemeForTesting and
        // execute real Vega 6.4.0 + real Vega-Lite 6.5.0 in Node ESM to verify emitted SVG text fills.
        const vegaCases = darkBackdrops.map(bg => ({
            bg,
            spec: prepareAndApplyVegaThemeForTesting({
                $schema: 'https://vega.github.io/schema/vega/v5.json',
                width: 120,
                height: 40,
                background: bg,
                marks: [{ type: 'text', encode: { enter: { x: { value: 60 }, y: { value: 20 }, text: { value: 'Alpha' } } } }],
            }, false, true),
        }));
        const vlInputCases = darkBackdrops.map(bg => ({
            bg,
            raw: {
                $schema: 'https://vega.github.io/schema/vega-lite/v5.json',
                background: bg,
                data: { values: [{ cat: 'Alpha', val: 10 }] },
                mark: 'bar',
                encoding: { x: { field: 'cat', type: 'nominal' }, y: { field: 'val', type: 'quantitative' } },
            },
        }));
        const explicitVegaSpec = prepareAndApplyVegaThemeForTesting({
            $schema: 'https://vega.github.io/schema/vega/v5.json',
            width: 120,
            height: 40,
            background: 'color(srgb 0 0 0)',
            marks: [{ type: 'text', encode: { enter: { x: { value: 60 }, y: { value: 20 }, text: { value: 'Keep' }, fill: { value: '#ff8800' } } } }],
        }, false, true);

        // Compile Vega-Lite via real vega-lite 6.5.0 first, then apply production applyVegaThemeConfig.
        const compiledVLSpecsJson = execFileSync(process.execPath, ['--input-type=module', '-e', `
            import * as vl from './node_modules/vega-lite/build/index.js';
            const cases = ${JSON.stringify(vlInputCases)};
            const out = cases.map(c => ({ bg: c.bg, compiled: vl.compile(c.raw).spec }));
            process.stdout.write(JSON.stringify(out));
        `], { cwd: rootDir, encoding: 'utf8', timeout: 20_000 });
        const compiledVLSpecs = JSON.parse(compiledVLSpecsJson) as Array<{ bg: string; compiled: Record<string, unknown> }>;
        const themedVLSpecs = compiledVLSpecs.map(({ bg, compiled }) => ({
            bg,
            spec: prepareAndApplyVegaThemeForTesting(
                vlInputCases.find(c => c.bg === bg)!.raw,
                true,
                true,
                () => ({ spec: { ...compiled } })
            ),
        }));

        const renderScript = `
            import * as vega from './node_modules/vega/build/vega.module.js';
            const payload = JSON.parse(process.argv[1]);
            const renderOne = async (spec) => {
                const view = new vega.View(vega.parse(spec), { renderer: 'svg' });
                const svg = await view.toSVG();
                view.finalize();
                return svg;
            };
            const vegaSvgs = [];
            for (const c of payload.vegaCases) vegaSvgs.push({ bg: c.bg, svg: await renderOne(c.spec) });
            const vlSvgs = [];
            for (const c of payload.themedVLSpecs) vlSvgs.push({ bg: c.bg, svg: await renderOne(c.spec) });
            const explicitSvg = await renderOne(payload.explicitVegaSpec);
            process.stdout.write(JSON.stringify({ vegaSvgs, vlSvgs, explicitSvg }));
        `;
        const svgsJson = execFileSync(process.execPath, [
            '--input-type=module',
            '-e',
            renderScript,
            JSON.stringify({ vegaCases, themedVLSpecs, explicitVegaSpec }),
        ], { cwd: rootDir, encoding: 'utf8', timeout: 20_000 });
        const svgs = JSON.parse(svgsJson) as {
            vegaSvgs: Array<{ bg: string; svg: string }>;
            vlSvgs: Array<{ bg: string; svg: string }>;
            explicitSvg: string;
        };

        for (const { svg } of svgs.vegaSvgs) {
            expect(svg).toMatch(/fill="#e6edf3"/i);
            expect(svg).not.toMatch(/<text[^>]*fill="#000"/i);
        }
        for (const { svg } of svgs.vlSvgs) {
            expect(svg).toMatch(/fill="#e6edf3"/i);
            expect(svg).not.toMatch(/<text[^>]*fill="#000"/i);
        }
        expect(svgs.explicitSvg).toMatch(/fill="#ff8800"/i);
    });

    test('W15-06: Rejected followAppendBase preflight never overwrites an accepted in-flight render promise', async () => {
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'w15-06', showCopyButtons: true };
        await window.renderMarkdown('A\n\nB\n\n', opts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown('A\n\nB\n\n', opts);

        // Select the first paragraph so the next same-document update waits for selection release.
        const firstP = document.querySelector('#markdown-preview p')!;
        const range = document.createRange();
        range.selectNodeContents(firstP);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const acceptedUpdate = window.renderMarkdown('A\n\nB\n\nC\n\n', opts);
        const rejectedAppend = await window.renderMarkdown('D\n\n', { ...opts, followAppendBase: 1001 });
        expect(rejectedAppend).toEqual({ needsFullRender: true });

        let waitSettled = false;
        const waitPromise = window.waitForRenderComplete().then(() => { waitSettled = true; });
        await new Promise(r => setTimeout(r, 80));
        expect(waitSettled).toBe(false);

        sel.removeAllRanges();
        await acceptedUpdate;
        await waitPromise;
        expect(waitSettled).toBe(true);
        expect(document.getElementById('markdown-preview')!.textContent).toContain('C');
    });

    test('W15-07: Retained and appended block-copy controls send the new generation after a staged Follow update', async () => {
        const blockCopyModule = await import('../src/block-copy');
        const realInstallBlockCopy = blockCopyModule.installBlockCopy;
        let liveController: ReturnType<typeof blockCopyModule.installBlockCopy> | undefined;
        const installSpy = jest.spyOn(blockCopyModule, 'installBlockCopy').mockImplementation((...args) => {
            const ctrl = realInstallBlockCopy(...args);
            liveController = ctrl;
            return ctrl;
        });
        const pendingReceipts: Array<{ id: string; generation: string; text: string }> = [];
        const blockCopyPosts: Array<{ id: string; generation: string; text: string }> = [];
        let autoAck = true;
        window.webkit!.messageHandlers!.blockCopy = {
            postMessage: req => {
                blockCopyPosts.push(req);
                if (autoAck) {
                    window.blockCopyResult(req.id, req.generation, true);
                } else {
                    pendingReceipts.push(req);
                }
            },
        };
        try {
            const baseOpts = { context: 'quicklook' as const, followFile: true, documentId: 'w15-07', showCopyButtons: true };
            window.setFeedbackGeneration('g1');
            const initialText = '```txt\nfoo\n```\n\nTail\n\n';
            await window.renderMarkdown(initialText, baseOpts);
            window.setQuickLookFollow!(true);
            await window.renderMarkdown(initialText, baseOpts);

            const firstPre = document.querySelector<HTMLElement>('#markdown-preview pre')!;
            window.setFeedbackGeneration('g2', { sameDocument: true });
            await window.renderMarkdown('```txt\nbar\n```\n\n', { ...baseOpts, followAppendBase: initialText.length });

            const pres = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview pre'));
            expect(firstPre.isConnected).toBe(true);
            expect(pres.length).toBe(2);
            expect(liveController).toBeDefined();

            // Exercise the REAL production controller installed by renderMarkdown for both retained & appended blocks (W16-18).
            await liveController!.copy(pres[0]);
            await liveController!.copy(pres[1]);
            expect(blockCopyPosts.map(p => ({ generation: p.generation, text: p.text }))).toEqual([
                { generation: 'g2', text: 'foo\n' },
                { generation: 'g2', text: 'bar\n' },
            ]);

            // Verify late-receipt isolation: a receipt tagged with old generation 'g1' must NOT settle a 'g2' request!
            autoAck = false;
            let settled = false;
            const copyPromise = liveController!.copy(pres[0]).then(() => { settled = true; });
            await Promise.resolve();
            expect(pendingReceipts.length).toBe(1);
            window.blockCopyResult(pendingReceipts[0].id, 'g1', true);
            await Promise.resolve();
            expect(settled).toBe(false);
            window.blockCopyResult(pendingReceipts[0].id, 'g2', true);
            await copyPromise;
            expect(settled).toBe(true);
        } finally {
            installSpy.mockRestore();
        }
    });

    test('W15-08: Incremental Follow clears old diff highlights on unchanged blocks before applying new diffs or no-diff reloads', async () => {
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'w15-08' };
        const t1 = 'One\n\nTwo\n\n';
        await window.renderMarkdown(t1, opts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(t1, opts);

        await window.renderMarkdown('Three\n\n', { ...opts, followAppendBase: t1.length });
        const highlighted1 = Array.from(document.querySelectorAll('#markdown-preview .render-diff-block-enter, #markdown-preview .render-diff-block-modified'))
            .map(el => el.getAttribute('data-source-line'));
        expect(highlighted1).toEqual(['5']);

        const t2 = t1 + 'Three\n\n';
        await window.renderMarkdown('Four\n\n', { ...opts, followAppendBase: t2.length });
        const highlighted2 = Array.from(document.querySelectorAll('#markdown-preview .render-diff-block-enter, #markdown-preview .render-diff-block-modified'))
            .map(el => el.getAttribute('data-source-line'));
        expect(highlighted2).toEqual(['7']);

        const t3 = t2 + 'Four\n\n';
        await window.renderMarkdown(t3, opts);
        const highlighted3 = document.querySelectorAll('#markdown-preview .render-diff-block-enter, #markdown-preview .render-diff-block-modified');
        expect(highlighted3.length).toBe(0);
    });

    test('W15-09: An unrelated selection does not time out prepareExport after a completed theme change', async () => {
        const vegaSpec = JSON.stringify({
            $schema: 'https://vega.github.io/schema/vega/v5.json',
            marks: [{ type: 'text', encode: { enter: { text: { value: 'Alpha' } } } }],
        });
        await window.renderMarkdown(`Intro paragraph\n\n\`\`\`vega\n${vegaSpec}\n\`\`\``, {
            context: 'app',
            theme: 'dark',
            documentId: 'w15-09',
            documentGeneration: 'g-w15-09',
        });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input.search-input')!;
        input.value = 'Alpha';
        input.dispatchEvent(new Event('input'));
        input.blur();

        const para = document.querySelector('#markdown-preview p')!;
        const range = document.createRange();
        range.selectNodeContents(para);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        window.updateTheme('default');
        const prep = await window.prepareExport();
        expect(prep).toEqual({ status: 'ready' });
        expect(sel.isCollapsed).toBe(false);
    });

    test('W15-10: Finishing a render while Diagram Focus is open defers Find refresh until focus closes', async () => {
        let releaseTypst!: (html: string) => void;
        const typstMod = await import('../src/typst-renderer');
        jest.spyOn(typstMod, 'renderTypstBlock').mockImplementationOnce(() => new Promise<string>(resolve => {
            releaseTypst = resolve;
        }));

        await window.renderMarkdown('Alpha', { context: 'app', documentId: 'w15-10' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input.search-input')!;
        input.value = 'Alpha';
        input.dispatchEvent(new Event('input'));
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');

        const doc = '```mermaid\ngraph LR\n  A[Alpha] --> B[Beta]\n```\n\n```typst\na / b\n```';
        const renderPromise = window.renderMarkdown(doc, { context: 'app', documentId: 'w15-10' });

        // Wait until Mermaid is mounted and Typst is awaiting releaseTypst.
        for (let i = 0; i < 40 && !releaseTypst; i++) {
            await new Promise(r => setTimeout(r, 15));
        }
        const mermaidHost = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(mermaidHost).not.toBeNull();
        expect(openDiagramFocus(mermaidHost)).toBe(true);
        expect(isDiagramFocusOpen()).toBe(true);

        releaseTypst('<div class="typst-math-block"><svg><path d="M0 0"/></svg></div>');
        await renderPromise;

        // Close focus WITHOUT re-editing search input; deferred Find refresh must find Alpha!
        closeDiagramFocus({ restoreState: false });
        expect(document.getElementById('search-match-counter')?.textContent).toBe('1/1');
    });

    test('W15-11: beforeprint temporarily returns focused diagram to #markdown-preview exactly once and afterprint restores focus state', async () => {
        await window.renderMarkdown('```mermaid\ngraph LR\n  A[Alpha] --> B[Beta]\n```', {
            context: 'app',
            documentId: 'w15-11',
        });
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        expect(openDiagramFocus(host)).toBe(true);
        expect(document.querySelector('#markdown-preview .mermaid')).toBeNull();
        expect(document.body.style.overflow).toBe('hidden');

        window.dispatchEvent(new Event('beforeprint'));
        expect(document.querySelectorAll('#markdown-preview .mermaid')).toHaveLength(1);
        expect(document.querySelectorAll('.mermaid')).toHaveLength(1);
        expect(document.getElementById('reading-layout')?.getAttribute('aria-hidden')).toBeNull();

        window.dispatchEvent(new Event('afterprint'));
        expect(isDiagramFocusOpen()).toBe(true);
        expect(document.querySelector('body > section#diagram-focus .mermaid')).toBe(host);
        expect(document.querySelector('#markdown-preview .mermaid')).toBeNull();
        expect(document.body.style.overflow).toBe('hidden');
        expect(document.getElementById('reading-layout')?.getAttribute('aria-hidden')).toBe('true');
    });

    test('W15-12: Source print restores multi-row container-boundary selections (forward & reverse) and TSV <pre> selections', async () => {
        // 1) Markdown Source container-boundary selection (forward)
        window.renderSource('Alpha\tBeta\nGamma\tDelta', 'default', undefined, { context: 'app', documentId: 'w15-12-md' });
        const content = document.querySelector<HTMLElement>('#markdown-preview .source-diff-content')!;
        const range = document.createRange();
        range.selectNodeContents(content);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(sel.isCollapsed).toBe(false);
        expect(sel.toString()).toContain('Alpha\tBeta');
        expect(sel.toString()).toContain('Gamma\tDelta');

        // 2) Reverse container-boundary selection
        sel.removeAllRanges();
        if (typeof sel.setBaseAndExtent === 'function') {
            sel.setBaseAndExtent(content, content.childNodes.length, content, 0);
            window.dispatchEvent(new Event('beforeprint'));
            window.dispatchEvent(new Event('afterprint'));
            expect(sel.isCollapsed).toBe(false);
            expect(sel.toString()).toContain('Gamma\tDelta');
        }

        // 3) TSV Source <pre> selection
        window.renderSource('Alpha\tBeta\nGamma\tDelta', 'default', undefined, { context: 'app', format: 'tsv', documentId: 'w15-12-tsv' });
        const pre = document.querySelector<HTMLElement>('#markdown-preview pre')!;
        const textNode = pre.firstChild as Text;
        const tsvRange = document.createRange();
        tsvRange.setStart(textNode, 0);
        tsvRange.setEnd(textNode, 5);
        sel.removeAllRanges();
        sel.addRange(tsvRange);

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(sel.isCollapsed).toBe(false);
        expect(sel.toString()).toBe('Alpha');
    });

    test('W15-13: Diagram action failures are excluded from Find, plain-text selection, and print stylesheet', async () => {
        await window.renderMarkdown('See\n\n```mermaid\ngraph LR\n  A --> B\n```\n\n```mermaid\ngraph LR\n  C --> D\n```\n\nEnd', {
            context: 'app',
            documentId: 'w15-13',
            documentGeneration: 'g-w15-13',
        });
        const hosts = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview .mermaid'));
        expect(hosts).toHaveLength(2);
        // No diagramAction bridge -> triggers .diagram-action-error on both hosts.
        requestDiagramAction(hosts[0], 'png');
        requestDiagramAction(hosts[1], 'png');
        expect(document.querySelectorAll('#markdown-preview .diagram-action-error')).toHaveLength(2);

        const engine = new SearchEngine();
        expect(engine.search('Try Again', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(0);
        expect(engine.search('Dismiss', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(0);
        expect(engine.search('See', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);

        const root = document.getElementById('markdown-preview')!;
        const allRange = document.createRange();
        allRange.selectNodeContents(root);
        const plain = selectedContent(root, allRange, 'plain') || '';
        expect(plain).toContain('See');
        expect(plain).toContain('End');
        expect(plain).not.toContain('Try Again');
        expect(plain).not.toContain('Could not complete');

        // W31-08: Print detaches renderer-owned `.diagram-action-error` nodes via beforeprint/afterprint
        // instead of hiding authored elements sharing that class in static print CSS.
        window.dispatchEvent(new Event('beforeprint'));
        expect(document.querySelectorAll('#markdown-preview .diagram-action-error')).toHaveLength(0);
        window.dispatchEvent(new Event('afterprint'));
        expect(document.querySelectorAll('#markdown-preview .diagram-action-error')).toHaveLength(2);
    });

    test('W15-14: Distinct diagram action failures allocate distinct incident IDs with matching ranges and honor sourceLineStartUnknown', async () => {
        const events: Array<{ action: string; id: string; kind: string; lineStart?: number; lineEnd?: number }> = [];
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: ev => events.push(ev),
        };
        await window.renderMarkdown('Intro\n\n```mermaid\ngraph LR\n  A --> B\n```\n\n```mermaid\ngraph LR\n  C --> D\n```', {
            context: 'app',
            documentId: 'w15-14-abs',
            documentGeneration: 'g-w15-14-abs',
        });
        const hosts = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview .mermaid'));
        requestDiagramAction(hosts[0], 'png');
        requestDiagramAction(hosts[1], 'png');

        const records = events.filter(e => e.action === 'record' && e.kind === 'mermaid');
        expect(records).toHaveLength(2);
        expect(records[0].id).not.toBe(records[1].id);
        expect(records[0].lineStart).toBe(3);
        expect(records[0].lineEnd).toBe(6);
        expect(records[1].lineStart).toBe(8);
        expect(records[1].lineEnd).toBe(11);

        const secondReportBtn = hosts[1].querySelector<HTMLButtonElement>('.diagram-action-error-feedback [data-feedback-action="report"]')!;
        secondReportBtn.click();
        const reportEv = events.find(e => e.action === 'report');
        expect(reportEv?.id).toBe(records[1].id);
        expect(reportEv?.lineStart).toBe(8);
        expect(reportEv?.lineEnd).toBe(11);

        // With sourceLineStartUnknown: true, relative line numbers must NOT be emitted as absolute!
        events.length = 0;
        await window.renderMarkdown('Intro\n\n```mermaid\ngraph LR\n  A --> B\n```', {
            context: 'app',
            documentId: 'w15-14-rel',
            documentGeneration: 'g-w15-14-rel',
            sourceLineStartUnknown: true,
        });
        const relHost = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        requestDiagramAction(relHost, 'png');
        const relRec = events.find(e => e.action === 'record' && e.kind === 'mermaid');
        expect(relRec).toBeDefined();
        expect(relRec?.lineStart).toBeUndefined();
        expect(relRec?.lineEnd).toBeUndefined();
    });

    test('W15-15: Detached diagram action error panels stop receiving language updates after same-generation replacement', async () => {
        await window.renderMarkdown('```mermaid\ngraph LR\n  A --> B\n```', {
            context: 'app',
            documentId: 'w15-15',
            documentGeneration: 'g-w15-15',
            uiLanguage: 'en',
        });
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        requestDiagramAction(host, 'png');
        const oldReportBtn = host.querySelector<HTMLButtonElement>('.diagram-action-error-feedback [data-feedback-action="report"]')!;
        expect(oldReportBtn.textContent).toBe('Report This Problem');

        // Rerender plain text with the SAME generation, then switch language to French.
        await window.renderMarkdown('Plain text only', {
            context: 'app',
            documentId: 'w15-15',
            documentGeneration: 'g-w15-15',
            uiLanguage: 'en',
        });
        expect(oldReportBtn.isConnected).toBe(false);

        await window.renderMarkdown('Plain text only', {
            context: 'app',
            documentId: 'w15-15',
            documentGeneration: 'g-w15-15',
            uiLanguage: 'fr',
        });
        expect(oldReportBtn.textContent).toBe('Report This Problem');
    });

    test('W15-16: initialZoom applies across all four render paths while saved readingState zoom still wins', async () => {
        const rafSpy = jest.spyOn(window, 'requestAnimationFrame').mockImplementation(() => 1);
        const cancelSpy = jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});
        try {
            // 1) Markdown preview
            setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
            requestReadingZoom(1.5);
            await window.renderMarkdown('# Preview', { context: 'app', documentId: 'w15-16-md-p', initialZoom: 1.5 });
            expect(getCurrentReadingZoom()).toBe(1.5);

            // 2) Markdown source
            setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
            requestReadingZoom(1.5);
            window.renderSource('# Source', 'default', undefined, { context: 'app', documentId: 'w15-16-md-s', initialZoom: 1.5 });
            expect(getCurrentReadingZoom()).toBe(1.5);

            // 3) TSV preview
            setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
            requestReadingZoom(1.5);
            await window.renderMarkdown('a\tb\n1\t2', { context: 'app', format: 'tsv', documentId: 'w15-16-tsv-p', initialZoom: 1.5 });
            expect(getCurrentReadingZoom()).toBe(1.5);

            // 4) TSV source
            setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
            requestReadingZoom(1.5);
            window.renderSource('a\tb\n1\t2', 'default', undefined, { context: 'app', format: 'tsv', documentId: 'w15-16-tsv-s', initialZoom: 1.5 });
            expect(getCurrentReadingZoom()).toBe(1.5);

            // Saved per-document readingState zoom still takes precedence over initialZoom.
            setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
            await window.renderMarkdown('# Saved Wins', {
                context: 'app',
                documentId: 'w15-16-saved',
                initialZoom: 1.5,
                readingState: { id: '', hash: '', index: 0, top: 0, scrollY: 0, zoom: 1.25 },
            });
            expect(getCurrentReadingZoom()).toBe(1.25);
        } finally {
            rafSpy.mockRestore();
            cancelSpy.mockRestore();
        }
    });

    test('W15-17: Active and paused Follow preserve manual zoom instead of reapplying initialZoom', async () => {
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'w15-17', initialZoom: 1.2 };
        const t1 = 'Alpha\n\nBeta\n\n';
        await window.renderMarkdown(t1, opts);
        expect(getCurrentReadingZoom()).toBe(1.2);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(t1, opts);

        // User zooms to 2x during running Follow
        setReadingZoom(2, undefined, { silent: true, skipScrollAnchor: true });
        expect(getCurrentReadingZoom()).toBe(2);
        await window.renderMarkdown('Gamma\n\n', { ...opts, followAppendBase: t1.length });
        expect(getCurrentReadingZoom()).toBe(2);

        // Pause Follow via wheel event and append again
        window.dispatchEvent(new Event('wheel'));
        expect(window.quickLookFollowStatus().paused).toBe(true);
        const t2 = t1 + 'Gamma\n\n';
        await window.renderMarkdown('Delta\n\n', { ...opts, followAppendBase: t2.length });
        expect(getCurrentReadingZoom()).toBe(2);
    });

    test('W15-18: First-open initialZoom does not scroll a fresh long document away from the top', async () => {
        const scrollBySpy = jest.spyOn(window, 'scrollBy');
        const journeySaves: Array<{ action?: string; state?: { index: number; zoom: number } }> = [];
        window.webkit!.messageHandlers!.readingJourney = {
            postMessage: m => journeySaves.push(m as { action?: string; state?: { index: number; zoom: number } }),
        };
        const origRect = Element.prototype.getBoundingClientRect;
        Element.prototype.getBoundingClientRect = function (this: Element) {
            const z = getCurrentReadingZoom();
            if (this.id === 'markdown-preview') {
                return { top: 64, left: 0, right: 800, bottom: 64 + 100 * 40 * z, width: 800, height: 100 * 40 * z, x: 0, y: 64, toJSON: () => ({}) } as DOMRect;
            }
            if (this.tagName === 'P') {
                const idx = Array.from(this.parentElement?.children || []).indexOf(this);
                const top = 64 + idx * 40 * z;
                return { top, left: 0, right: 800, bottom: top + 40 * z, width: 800, height: 40 * z, x: 0, y: top, toJSON: () => ({}) } as DOMRect;
            }
            return origRect.call(this);
        };

        try {
            const doc = Array.from({ length: 100 }, (_, i) => `Paragraph ${i + 1}`).join('\n\n');
            scrollBySpy.mockClear();
            await window.renderMarkdown(doc, {
                context: 'app',
                documentId: 'w15-18-fresh',
                initialZoom: 2,
            });
            expect(getCurrentReadingZoom()).toBe(2);
            expect(scrollBySpy).not.toHaveBeenCalled();
            const save = journeySaves.find(m => m.action === 'save');
            expect(save?.state?.index).toBe(0);
            expect(save?.state?.zoom).toBe(2);
        } finally {
            Element.prototype.getBoundingClientRect = origRect;
        }
    });

    test('W15-19: Reading-state restoration on repeated lines uses O(N) indexed scan instead of quadratic indexOf comparisons', () => {
        const measureIndexOfCalls = (rowCount: number): number => {
            const rowsText = Array.from({ length: rowCount }, () => 'entry').join('\n');
            window.renderSource(rowsText, 'default', undefined, { context: 'app', documentId: `w15-19-${rowCount}` });
            const mid = Math.floor(rowCount / 2);
            const state = captureReadingState();
            state.id = '';
            state.index = mid;
            state.sourceLine = mid + 1;

            // Change the middle row so restore falls back to nearest fingerprint match across all repeated `entry` rows.
            const changed = Array.from({ length: rowCount }, (_, i) => (i === mid ? 'changed-middle' : 'entry')).join('\n');
            window.renderSource(changed, 'default', undefined, { context: 'app', documentId: `w15-19-${rowCount}-b` });

            let calls = 0;
            const origIndexOf = Array.prototype.indexOf;
            Array.prototype.indexOf = function (this: unknown[], search: unknown, fromIndex?: number): number {
                if (this.length === rowCount) calls++;
                return origIndexOf.call(this, search, fromIndex);
            };
            try {
                restoreReadingState(state);
            } finally {
                Array.prototype.indexOf = origIndexOf;
            }
            return calls;
        };

        const calls300 = measureIndexOfCalls(300);
        const calls600 = measureIndexOfCalls(600);
        const calls1200 = measureIndexOfCalls(1200);
        expect(calls300).toBeLessThanOrEqual(5);
        expect(calls600).toBeLessThanOrEqual(5);
        expect(calls1200).toBeLessThanOrEqual(5);
    });

    test('W15-20: Plain Find matches prose phrases across soft line wraps, inline markup, and extra spaces while preserving hard breaks, pre, source, and regex', async () => {
        const md = [
            'Alpha\n**beta**',
            'Alpha   beta',
            'Alpha beta',
            'Alpha  \nbeta',
            '```txt\nAlpha   beta\n```',
        ].join('\n\n');
        await window.renderMarkdown(md, { context: 'app', documentId: 'w15-20' });
        const engine = new SearchEngine();

        expect(engine.search('Alpha beta', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(3);
        // Highlight spans cover both "Alpha\n" and "beta" across the bold inline boundary.
        const highlights = document.querySelectorAll('#markdown-preview .search-highlight');
        expect(highlights.length).toBeGreaterThanOrEqual(4);

        // Preformatted block still matches exact multi-space query.
        expect(engine.search('Alpha   beta', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);

        // Regex preserves raw whitespace semantics.
        expect(engine.search('Alpha\\s+beta', { caseSensitive: false, wholeWord: false, useRegex: true }, { scroll: false })).toBe(4);
    });

    test('W15-21: Find whole-word option applies consistently when regex mode is enabled', async () => {
        await window.renderMarkdown('cat catalog cAt', { context: 'app', documentId: 'w15-21' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input.search-input')!;
        const wordCb = document.querySelector<HTMLInputElement>('#search-word')!;
        const regexCb = document.querySelector<HTMLInputElement>('#search-regex')!;
        const counter = document.getElementById('search-match-counter')!;

        input.value = 'cat';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('1/3');

        wordCb.checked = true;
        wordCb.dispatchEvent(new Event('change'));
        expect(counter.textContent).toBe('1/2');

        regexCb.checked = true;
        regexCb.dispatchEvent(new Event('change'));
        expect(counter.textContent).toBe('1/2');

        input.value = 'c[ae]t';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('1/2');

        wordCb.checked = false;
        wordCb.dispatchEvent(new Event('change'));
        expect(counter.textContent).toBe('1/3');
    });

    test('W15-22: Remounting #search-container disposes the previous Escape handler so one Escape closes the live panel', async () => {
        await window.renderMarkdown('Hello world', { context: 'app', documentId: 'w15-22' });
        window.showSearch();

        // Replace #search-container in the same document (remount path) and render again.
        const oldContainer = document.getElementById('search-container')!;
        const newContainer = document.createElement('div');
        newContainer.id = 'search-container';
        newContainer.style.display = 'none';
        oldContainer.replaceWith(newContainer);

        await window.renderMarkdown('Hello world', { context: 'app', documentId: 'w15-22' });
        window.showSearch();
        expect(newContainer.style.display).toBe('flex');

        const caseCb = newContainer.querySelector<HTMLInputElement>('#search-case')!;
        caseCb.focus();
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
        expect(newContainer.style.display).toBe('none');
    });

    test('W15-23: Switching from preview to Markdown source clears retained ReadingStatus headings', async () => {
        await window.renderMarkdown('> # Previous\n>\n> Held content', { context: 'app', documentId: 'w15-23-p' });
        expect(document.querySelector('#reading-status .reading-current')?.textContent).toBe('Previous');

        window.renderSource('# Another\n\nBody', 'default', undefined, { context: 'app', documentId: 'w15-23-s' });
        expect(document.querySelector('#reading-status .reading-current')?.textContent).toBe('');
        expect(document.getElementById('reading-status')?.hidden).toBe(true);
    });

    test('W15-24: CR-only front matter extracts YAML table identically to LF and CRLF without creating a spurious Setext heading', async () => {
        const lines = ['---', 'title: Example', '---', '', '# Main', 'content'];
        for (const sep of ['\n', '\r\n', '\r']) {
            const doc = lines.join(sep);
            const fm = extractFrontMatter(doc);
            expect(fm.yaml).toBe('title: Example');
            expect(fm.closingLine).toBe(3);
            expect(renderFrontMatterHtml(fm.yaml!)).toContain('yaml-frontmatter');

            await window.renderMarkdown(doc, { context: 'app', documentId: `w15-24-${sep.length}` });
            expect(document.querySelector('#markdown-preview table.yaml-frontmatter')).not.toBeNull();
            expect(document.querySelector('#markdown-preview h2')).toBeNull();
            expect(document.getElementById('title-example')).toBeNull();
            const headings = Array.from(document.querySelectorAll('#markdown-preview h1, #markdown-preview h2')).map(h => h.id);
            expect(headings).toEqual(['main']);

            window.renderSource(doc, 'default', undefined, { context: 'app', documentId: `w15-24-src-${sep.length}` });
            expect(document.getElementById('title-example')).toBeNull();
            expect(document.getElementById('main')).not.toBeNull();
        }
    });

    test('H15-13: prepareExport classifies failed remote, embedded, and eligible local images distinctly', async () => {
        // 1) Broken remote HTTPS image -> imageCategory: 'remote', canChooseImageFolder: false
        await window.renderMarkdown('![Remote](https://example.com/missing.png)', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentGeneration: 'gen-h15-13-remote',
        });
        const remoteImg = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        remoteImg.dispatchEvent(new Event('error'));
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'remote',
            canChooseImageFolder: false,
        });

        // 2) Broken embedded data: image -> imageCategory: 'embedded', canChooseImageFolder: false
        await window.renderMarkdown('![Embedded](data:image/png;base64,YnJva2Vu)', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentGeneration: 'gen-h15-13-embedded',
        });
        const embImg = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        embImg.dispatchEvent(new Event('error'));
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'embedded',
            canChooseImageFolder: false,
        });

        // 3) Local absolute image with folder recovery enabled -> imageCategory: 'local', canChooseImageFolder: true
        await window.renderMarkdown('![Local](/abs/outside/photo.png)', {
            context: 'app',
            baseUrl: '/docs',
            canChooseImageFolder: true,
            documentGeneration: 'gen-h15-13-local',
        });
        const localImg = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        localImg.dispatchEvent(new Event('error'));
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'local',
            canChooseImageFolder: true,
        });
    });
});
