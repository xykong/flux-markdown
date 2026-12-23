/**
 * Regression suite for Round 18 Codex Astra Max 6.3 web-renderer audit findings (W18-01 .. W18-18).
 */
import { execFileSync } from 'child_process';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });

import { canExportDiagramHost, diagramSVG } from '../src/diagram-actions';
import { prepareAndApplyVegaThemeForTesting } from '../src/diagram-engines';
import { closeDiagramFocus, openDiagramFocus } from '../src/diagram-focus';
import { exportDocumentHTMLPackage } from '../src/html-export';
import { getCurrentReadingZoom, setReadingZoom } from '../src/reading-zoom';
import { findElementByAnchor } from '../src/anchor-navigation';
import { rememberDiagramSource } from '../src/diagram-source-store';
import { selectedContent } from '../src/selection-content';
import { SearchEngine } from '../src/search';
import { renderTypstBlock, transpileTypstToLatex } from '../src/typst-renderer';
import '../src/index';

function mountShell(): HTMLElement {
    document.body.innerHTML =
        '<div id="reading-controls"><div id="reading-toolbar"></div><div id="collapse-btn-container"></div></div>' +
        '<div id="reading-status"></div>' +
        '<div id="toc-container"></div>' +
        '<div id="search-container"></div>' +
        '<div id="markdown-preview" class="markdown-body"></div>' +
        '<div id="loading-status"></div>';
    return document.getElementById('markdown-preview')!;
}

describe('Round 18 web-renderer regressions (W18-01..W18-18)', () => {
    beforeEach(() => {
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        mountShell();
        window.webkit = { messageHandlers: {} };
        window.resetDocumentSurface();
        window.setFeedbackGeneration('r18-gen');
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
    });

    afterEach(() => {
        window.hideHelp();
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface();
        window.getSelection()?.removeAllRanges();
        document.getElementById('flux-math-styles')?.remove();
        document.head.querySelectorAll('style#flux-math-styles').forEach(el => el.remove());
        jest.restoreAllMocks();
    });

    test('W18-01: Quick Look and Finder Typst transpilation preserves norm, abs, round, floor, and ceil delimiters', async () => {
        const normTex = transpileTypstToLatex('norm(x) + norm(norm(y)) + abs(a/b) + round(z)');
        expect(normTex).toContain('\\left\\lVert');
        expect(normTex).toContain('\\right\\rVert');
        expect(normTex).toContain('\\left\\lvert');
        expect(normTex).toContain('\\right\\rvert');
        expect(normTex).toContain('\\left\\lfloor');
        expect(normTex).toContain('\\right\\rceil');
        expect(normTex).not.toContain('\\abs(');
        expect(normTex).not.toContain('\\round(');

        // String literal inside norm() and comments stay intact.
        const withComment = transpileTypstToLatex('norm("a_b" /* comment */ + x)^2');
        expect(withComment).toContain('\\left\\lVert');
        expect(withComment).toContain('a\\_b');
        expect(withComment).toContain('^2');

        // Unsupported multi-argument delimiter call fails explicitly instead of silently dropping delimiters.
        expect(() => transpileTypstToLatex('norm(x, size: 150%)')).toThrow();
        const errHtml = await renderTypstBlock('norm(x, size: 150%)', 'quicklook');
        expect(errHtml).toContain('typst-error');

        // Full Quick Look render of norm(x), abs(x), round(x) renders cleanly with MathML delimiters and ready export.
        await window.renderMarkdown(
            '```typst-math\nnorm(x) + abs(y) + round(z)\n```',
            { context: 'quicklook' }
        );
        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('.typst-error')).toBeNull();
        const mmlText = root.querySelector('mjx-assistive-mml')?.textContent || '';
        expect(mmlText).toMatch(/[‖∥]/);
        expect(mmlText).toContain('|');
        expect(mmlText).toContain('⌊');
        expect(mmlText).toContain('⌉');
        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');
    });

    test('W18-02: Inline TeX parsing does not tokenize dollar delimiters inside inline MathML or SVG text', async () => {
        await window.renderMarkdown(
            '<math><mtext>$x$</mtext></math>\n\n<svg width="70" height="20"><text x="0" y="15">$x$</text></svg>',
            { context: 'app' }
        );
        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('.math-error')).toBeNull();
        // MathML rendered cleanly with literal $x$ inside mtext.
        const mml = root.querySelector('mjx-assistive-mml mtext');
        expect(mml?.textContent).toBe('$x$');
        // SVG text remains intact inside <svg><text> with no ejected formula sibling.
        const svgText = root.querySelector('svg text');
        expect(svgText?.textContent).toBe('$x$');
        expect(svgText?.querySelector('.flux-math-source')).toBeNull();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');
    });

    test('W18-03: Copy as Markdown excludes hidden authored siblings outside the selection range', async () => {
        await window.renderMarkdown('*world*<span hidden>private</span>', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const em = root.querySelector('em')!;
        const range = document.createRange();
        range.setStart(em.firstChild!, 0);
        range.setEnd(em.firstChild!, 5);

        expect(selectedContent(root, range, 'markdown')).toBe('*world*');
        expect(selectedContent(root, range, 'plain')).toBe('world');

        // Simulated Cmd+C with default copy format = markdown must NOT write hidden sibling.
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        window.setDefaultCopyFormat('markdown');
        const clipboard = new Map<string, string>();
        const copyEvent = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
        Object.defineProperty(copyEvent, 'clipboardData', {
            value: { setData: (t: string, v: string) => clipboard.set(t, v) },
        });
        document.dispatchEvent(copyEvent);
        expect(copyEvent.defaultPrevented).toBe(true);
        expect(clipboard.get('text/plain')).toBe('*world*');
        expect(clipboard.get('text/plain')).not.toContain('private');
        window.setDefaultCopyFormat('rich-text');
    });

    test('W18-04: Exported Swift-facing navigateReadingHistory and stepReadingZoom honor modal overlays', async () => {
        const posted: unknown[] = [];
        window.webkit = {
            messageHandlers: {
                readingJourney: { postMessage: (msg: unknown) => posted.push(msg) },
            },
        };
        const svgUri = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 40" width="40" height="40"><rect width="40" height="40"/></svg>');
        await window.renderMarkdown('# Top\n\n![chart](a.svg)', {
            context: 'app',
            documentId: 'w18-04-doc',
            imageAliases: { 'a.svg': 'a.svg' },
            imageAssets: { 'a.svg': svgUri },
        });
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        posted.length = 0;

        // Help overlay blocks BOTH history navigation AND document zoom.
        expect(window.showHelp()).toBe(true);
        window.navigateReadingHistory(1);
        expect(posted.filter((m: any) => m?.action === 'navigate')).toHaveLength(0);
        expect(window.stepReadingZoom(0.1)).toBeNull();
        expect(getCurrentReadingZoom()).toBe(1);
        window.hideHelp();

        // Diagram Focus keeps zoom local (returns null) and blocks background history navigation.
        const host = document.querySelector('#markdown-preview .svg-image-diagram') as HTMLElement;
        expect(host).not.toBeNull();
        expect(openDiagramFocus(host)).toBe(true);
        posted.length = 0;
        window.navigateReadingHistory(-1);
        expect(posted.filter((m: any) => m?.action === 'navigate')).toHaveLength(0);
        expect(window.stepReadingZoom(0.1)).toBeNull();
        expect(getCurrentReadingZoom()).toBe(1);
        closeDiagramFocus({ restoreState: false });
    });

    test('W18-05: Plain-text copy retains selected visible SVG and diagram labels while excluding defs/unselected labels', () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML =
            '<p>before</p>' +
            '<div class="graphviz-diagram"><svg xmlns="http://www.w3.org/2000/svg">' +
            '<defs><title>HiddenDef</title></defs>' +
            '<g class="node"><title>NodeA</title><text>A</text></g>' +
            '<g class="node"><title>NodeB</title><text>B</text></g>' +
            '</svg></div>' +
            '<p>after</p>';
        const diagram = root.querySelector('.graphviz-diagram')!;
        rememberDiagramSource(diagram, 'dot', 'digraph { A -> B; }');

        const textNodes = root.querySelectorAll('svg text');
        const labelA = textNodes[0].firstChild!;

        // Selecting from `before` through label `A` retains `A` and omits `B` and `<title>`/`<defs>`.
        const partial = document.createRange();
        partial.setStart(root.querySelector('p')!.firstChild!, 0);
        partial.setEnd(labelA, 1);
        const plainPartial = selectedContent(root, partial, 'plain') || '';
        expect(plainPartial).toContain('before');
        expect(plainPartial).toContain('A');
        expect(plainPartial).not.toContain('B');
        expect(plainPartial).not.toContain('HiddenDef');
        expect(plainPartial).not.toContain('NodeA');

        // Selecting ONLY label `A` returns `A` (non-empty) in both plain and Markdown.
        const onlyA = document.createRange();
        onlyA.setStart(labelA, 0);
        onlyA.setEnd(labelA, 1);
        expect(selectedContent(root, onlyA, 'plain')).toBe('A');
        expect(selectedContent(root, onlyA, 'markdown')).toBe('A');

        // Selecting the whole diagram still copies its raw source.
        const whole = document.createRange();
        whole.selectNodeContents(root);
        expect(selectedContent(root, whole, 'plain')).toContain('digraph { A -> B; }');
    });

    test('W18-06: data-id attributes and DOMPurify-stripped authored IDs never break Markdown heading links', async () => {
        // Case 1: unrelated `data-id="foo"` must not reserve `id="foo"`.
        await window.renderMarkdown('<span data-id="foo">Bar</span>\n\n# Foo\n\n[Go](#foo)', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const h1 = root.querySelector('h1')!;
        expect(h1.id).toBe('foo');
        expect(findElementByAnchor('foo')).toBe(h1);
        const pkg1 = await exportDocumentHTMLPackage();
        expect(pkg1.status).toBe('ok');
        expect(pkg1.html).toContain('id="foo"');
        expect(pkg1.html).toContain('href="#foo"');

        // Case 2: `<a id="title"></a>` stripped by DOMPurify must leave `# Title` resolvable via `#title`.
        await window.renderMarkdown('<a id="title"></a>\n\n# Title\n\n[Go](#title)', { context: 'app' });
        const titleHeading = root.querySelector('h1')!;
        expect(findElementByAnchor('title')).toBe(titleHeading);
        const pkg2 = await exportDocumentHTMLPackage();
        expect(pkg2.status).toBe('ok');
        expect(pkg2.html).toContain(`href="#${titleHeading.id}"`);

        // Control: genuine surviving `<a id="custom"></a>` still keeps precedence over `# Custom`.
        await window.renderMarkdown('<a id="custom"></a>\n\n# Custom\n\n[Go](#custom)', { context: 'app' });
        const customAnchor = root.querySelector('a#custom')!;
        expect(customAnchor).not.toBeNull();
        expect(findElementByAnchor('custom')).toBe(customAnchor);
        expect(root.querySelector('h1')!.id).toBe('custom-2');
    });

    test('W18-07: Find treats styled tspan runs inside one SVG text as a single continuous word', async () => {
        await window.renderMarkdown(
            '<svg width="100" height="40">' +
            '<text><tspan font-weight="bold">key</tspan><tspan>board</tspan></text>' +
            '<text><tspan x="0" dy="16">alpha</tspan><tspan x="0" dy="16">beta</tspan></text>' +
            '</svg>',
            { context: 'app' }
        );
        const engine = new SearchEngine();
        // Continuous formatted word across tspans matches `keyboard` and rejects whole-word `key`.
        expect(engine.search('keyboard', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(engine.search('key', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(0);
        // Repositioned line-break tspans (`x`/`dy`) do NOT merge `alpha` and `beta`.
        expect(engine.search('alphabeta', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        expect(engine.search('alpha', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);
        engine.clear();
    });

    test('W18-09: Clearing a diff deletion marker during print preserves preview selection on the same paragraph', async () => {
        await window.renderMarkdown(
            'Alpha\n\nBravo\n\nCharlie',
            { context: 'app', prevContent: 'Alpha\n\nGone\n\nBravo\n\nCharlie' }
        );
        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('.render-diff-deleted-marker')).not.toBeNull();
        const bravoP = Array.from(root.querySelectorAll('p')).find(p => p.textContent === 'Bravo')!;
        const sel = window.getSelection()!;
        const range = document.createRange();
        range.setStart(bravoP.firstChild!, 0);
        range.setEnd(bravoP.firstChild!, 3);
        sel.removeAllRanges();
        sel.addRange(range);
        expect(sel.toString()).toBe('Bra');

        window.dispatchEvent(new Event('beforeprint'));
        window.clearDiffMarks();
        window.dispatchEvent(new Event('afterprint'));

        expect(root.querySelector('.render-diff-deleted-marker')).toBeNull();
        expect(window.getSelection()?.toString()).toBe('Bra');
    });

    test('W18-10: Incremental Follow ignores hidden diagram controls and generated alert titles for RTL detection', async () => {
        const svgData = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20"/></svg>'
        );
        const baseOpts = {
            context: 'quicklook' as const,
            documentId: 'w18-10-rtl',
            documentGeneration: 'g1',
            followFile: true,
            language: 'en',
            imageAliases: { 'pic.svg': 'pic.svg' },
            imageAssets: { 'pic.svg': svgData },
        };
        const initial = 'مرحبا\n\n![A](pic.svg)\n\nx\n\n';
        const tail = 'z';
        await window.renderMarkdown('warmup', baseOpts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(initial, { ...baseOpts, renderVersion: 1 });
        const root = document.getElementById('markdown-preview')!;
        expect(root.getAttribute('dir')).toBe('rtl');
        expect(root.querySelector('.diagram-tools')).not.toBeNull();

        await window.renderMarkdown(tail, { ...baseOpts, followAppendBase: initial.length, renderVersion: 2 });
        expect(root.getAttribute('dir')).toBe('rtl');
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('dir="rtl"');

        // Also check GitHub alert title does not flip RTL during Follow append.
        const alertOpts = {
            context: 'quicklook' as const,
            documentId: 'w18-10-alert',
            documentGeneration: 'g2',
            followFile: true,
            language: 'en',
        };
        const alertInitial = '> [!NOTE]\n> مرحبا\n\n';
        const alertTail = 'x';
        await window.renderMarkdown('warmup', alertOpts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(alertInitial, { ...alertOpts, renderVersion: 1 });
        expect(root.getAttribute('dir')).toBe('rtl');
        await window.renderMarkdown(alertTail, { ...alertOpts, followAppendBase: alertInitial.length, renderVersion: 2 });
        expect(root.getAttribute('dir')).toBe('rtl');
    });

    test('W18-11: Raw Vega named config.style.text.fill keeps styled label orange and unstyled label light on dark chart', () => {
        const rawSpec = {
            $schema: 'https://vega.github.io/schema/vega/v5.json',
            width: 180,
            height: 70,
            config: { style: { text: { fill: 'orange' } } },
            marks: [
                {
                    type: 'text',
                    style: 'text',
                    encode: { enter: { x: { value: 20 }, y: { value: 20 }, text: { value: 'Styled' } } },
                },
                {
                    type: 'text',
                    encode: { enter: { x: { value: 20 }, y: { value: 50 }, text: { value: 'Unstyled' } } },
                },
            ],
        };
        const themed = prepareAndApplyVegaThemeForTesting(rawSpec, false, true);
        const rootDir = resolve(__dirname, '..');
        const svg = execFileSync(process.execPath, [
            '--input-type=module',
            '-e',
            `
            import * as vega from './node_modules/vega/build/vega.module.js';
            const spec = JSON.parse(process.argv[1]);
            const view = new vega.View(vega.parse(spec), { renderer: 'svg' });
            const out = await view.toSVG();
            view.finalize();
            process.stdout.write(out);
            `,
            JSON.stringify(themed),
        ], { cwd: rootDir, encoding: 'utf8', timeout: 20_000 });
        expect(svg).toMatch(/fill="orange"[^>]*>Styled<\/text>/i);
        expect(svg).toMatch(/fill="#e6edf3"[^>]*>Unstyled<\/text>/i);
        expect(svg).not.toMatch(/fill="#000(?:000)?"[^>]*>Unstyled<\/text>/i);
    });

    test('W18-12: Inlined SVG image containing XHTML <br/> inside foreignObject stays exportable for Copy/Save actions', async () => {
        const svgXml =
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 20" width="40" height="20">' +
            '<foreignObject width="40" height="20">' +
            '<div xmlns="http://www.w3.org/1999/xhtml">X<br/>Y</div>' +
            '</foreignObject></svg>';
        const dataUri = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svgXml);
        await window.renderMarkdown('![test](a.svg)', {
            context: 'app',
            imageAliases: { 'a.svg': 'a.svg' },
            imageAssets: { 'a.svg': dataUri },
        });
        const host = document.querySelector('#markdown-preview .svg-image-diagram')!;
        expect(host).not.toBeNull();
        expect(canExportDiagramHost(host)).toBe(true);
        const serialized = diagramSVG(host);
        expect(serialized).toContain('foreignObject');
        const reparsed = new DOMParser().parseFromString(serialized, 'image/svg+xml');
        expect(reparsed.querySelector('parsererror')).toBeNull();
    });

    test('W18-13: Picture whose only <source srcset> is rejected triggers owned image error and blocks export', async () => {
        await window.renderMarkdown('<picture><source srcset="bad.png 0w"><img alt="cover"></picture>', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const img = root.querySelector('img')!;
        expect(img.classList.contains('image-load-failed')).toBe(true);
        const prep = await window.prepareExport();
        expect(prep.status).toBe('image');

        // Valid fallback `src` on <img> still succeeds when <source> is invalid.
        const tinyPng = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
        await window.renderMarkdown(`<picture><source srcset="bad.png 0w"><img src="${tinyPng}" alt="cover"></picture>`, { context: 'app' });
        const okImg = root.querySelector('img') as HTMLImageElement;
        expect(okImg.classList.contains('image-load-failed')).toBe(false);
        Object.defineProperty(okImg, 'complete', { value: true, configurable: true });
        Object.defineProperty(okImg, 'naturalWidth', { value: 1, configurable: true });
        Object.defineProperty(okImg, 'naturalHeight', { value: 1, configurable: true });
        expect((await window.prepareExport()).status).toBe('ready');

        // Intentional alt-only placeholder inside <picture> with no invalid <source> remains allowed.
        await window.renderMarkdown('<picture><img alt="cover"></picture>', { context: 'app' });
        expect((await window.prepareExport()).status).toBe('ready');
    });

    test('W18-14: Authored .math-error and .error-feedback-region wrappers do not suppress controls or get unwrapped', async () => {
        await window.renderMarkdown(
            '<div class="math-error"><img src="oops.png" alt="oops"></div>\n\n' +
            '<div class="error-feedback-region" id="author-region"><img src="oops2.png" alt="oops2"></div>',
            { context: 'app', canChooseImageFolder: true }
        );
        const root = document.getElementById('markdown-preview')!;
        const [img1, img2] = Array.from(root.querySelectorAll('img'));
        img1.dispatchEvent(new Event('error'));
        img2.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));

        // Image inside authored `.math-error` MUST still receive recovery/report controls.
        const mathWrapper = root.querySelector('.math-error')!;
        expect(mathWrapper.querySelectorAll('.error-feedback-controls')).toHaveLength(1);

        // Authored `.error-feedback-region` must NOT be adopted or unwrapped on recovery.
        const authorRegion = root.querySelector('#author-region')!;
        expect(authorRegion.querySelectorAll('.error-feedback-controls')).toHaveLength(1);
        img2.dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 0));
        expect(root.querySelector('#author-region')).toBe(authorRegion);
        expect(authorRegion.getAttribute('data-source-line')).not.toBeNull();
    });

    test('W18-15: Quoted inline math after a currency price preserves prose and parses only the inner formula', async () => {
        await window.renderMarkdown('Price $5 and “$x$” and "$y$". Also $5 + x$.', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const mathNodes = Array.from(root.querySelectorAll('.flux-math-source'));
        expect(mathNodes).toHaveLength(3);
        const text = root.textContent || '';
        expect(text).toContain('Price $5 and');
        const mmls = Array.from(root.querySelectorAll('mjx-assistive-mml')).map(el => (el.textContent || '').replace(/\s+/g, ''));
        expect(mmls).toContain('x');
        expect(mmls).toContain('y');
        expect(mmls).toContain('5+x');
        expect(mmls.some(m => m.includes('and'))).toBe(false);
    });

    test('W18-16: An authored class="image-load-failed" on a source-less img does not block export', async () => {
        await window.renderMarkdown('<img alt="cover" class="image-load-failed">', { context: 'app' });
        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');
    });

    test('W18-17: Authored #flux-math-styles element in document body never receives MathJax CSS or breaks head style', async () => {
        await window.renderMarkdown(
            '<div id="flux-math-styles">Keep me</div>\n\n```typst\nx^2\n```',
            { context: 'quicklook' }
        );
        const root = document.getElementById('markdown-preview')!;
        const authorDiv = root.querySelector('#flux-math-styles')!;
        expect(authorDiv).not.toBeNull();
        expect(authorDiv.textContent).toBe('Keep me');
        const headStyle = document.head.querySelector('style#flux-math-styles');
        expect(headStyle).toBeInstanceOf(HTMLStyleElement);
        expect(headStyle?.textContent).toContain('mjx-container');

        // Switching to a TeX document updates head style without touching document body.
        await window.renderMarkdown('$a + b$', { context: 'app' });
        const headStyleAfter = document.head.querySelector('style#flux-math-styles');
        expect(headStyleAfter).toBeInstanceOf(HTMLStyleElement);
        expect(headStyleAfter?.textContent).toContain('mjx-container');
    });

    test('W18-18: acceptance.html Navigate and Close invalidate in-flight Export promises', async () => {
        const html = readFileSync(resolve(__dirname, '../acceptance.html'), 'utf8');
        const scriptMatch = /<script type="module">([\s\S]*?)<\/script>/.exec(html);
        expect(scriptMatch).not.toBeNull();
        const bodyMatch = /<body>([\s\S]*?)<script/.exec(html);
        expect(bodyMatch).not.toBeNull();
        document.body.innerHTML = bodyMatch![1];

        let gen = 0;
        let resolvePrep!: (val: { status: string }) => void;
        const prepPromise = new Promise<{ status: string }>(res => { resolvePrep = res; });
        const stubWindow = {
            lastRenderStatus: () => ({ status: 'completed', generation: gen }),
            renderMarkdown: jest.fn(async () => { gen++; }),
            navigateDocumentPosition: jest.fn(() => true),
            prepareExport: jest.fn(() => prepPromise),
            exportHTMLPackage: jest.fn(async () => ({ status: 'ok', html: '<p>exported</p>', slots: [] })),
        };
        const runnable = scriptMatch![1].replace(/import\s+['"][^'"]+['"];?/, '');
        const fn = new Function('window', 'document', runnable);
        fn(stubWindow, document);
        await new Promise(r => setTimeout(r, 0));

        // Start Export, hold preparation, then click Navigate before preparation resolves.
        const exportBtn = document.getElementById('export') as HTMLButtonElement;
        const navBtn = document.getElementById('navigate') as HTMLButtonElement;
        const statusEl = document.getElementById('status')!;
        const exportPromise = (exportBtn.onclick as unknown as () => Promise<void>)();
        (navBtn.onclick as unknown as () => void)();
        expect(statusEl.textContent).toBe('Navigated');
        expect(document.getElementById('export-preview')).toBeNull();

        resolvePrep({ status: 'ready' });
        await exportPromise;
        await new Promise(r => setTimeout(r, 0));

        expect(document.getElementById('export-preview')).toBeNull();
        expect(statusEl.textContent).toBe('Navigated');
        expect(stubWindow.exportHTMLPackage).not.toHaveBeenCalled();
    });
});
