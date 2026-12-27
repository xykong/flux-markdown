/**
 * @jest-environment jsdom
 */
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { renderTypstViaTranspilation, transpileTypstToLatex } from '../src/typst-renderer';
import { copySelectionWithFormat } from '../src/selection-content';
import { extractCodeElementText } from '../src/diagram-engines';
import { openDiagramFocus, closeDiagramFocus, isDiagramFocusOpen } from '../src/diagram-focus';
import { SearchEngine } from '../src/search';
import { expandCollapsedQuote } from '../src/blockquote-collapse';

const mermaidRenderMock = jest.fn();
const mermaidInitializeMock = jest.fn();
jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mermaidInitializeMock(...args),
        render: (...args: unknown[]) => mermaidRenderMock(...args),
    },
}));

const graphvizDotMock = jest.fn();
jest.mock('@hpcc-js/wasm-graphviz', () => ({
    __esModule: true,
    Graphviz: {
        load: async () => ({
            dot: (src: string) => graphvizDotMock(src),
        }),
    },
}));

const vegaParseMock = jest.fn((spec: unknown) => spec);
const vegaToSvgMock = jest.fn(async () => '<svg viewBox="0 0 80 40" width="80" height="40"><rect width="80" height="40"/></svg>');
jest.mock('vega', () => ({
    __esModule: true,
    parse: (spec: unknown) => vegaParseMock(spec),
    View: class MockVegaView {
        constructor(_runtime: unknown, _opts?: unknown) {}
        renderer() { return this; }
        toSVG() { return vegaToSvgMock(); }
        finalize() {}
    },
}));

function buildShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar">
                <div id="reading-status" hidden></div>
                <div id="collapse-btn-container" hidden></div>
                <div id="toc-button-container"></div>
            </div>
            <div id="reading-directory" hidden></div>
        </div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <main id="markdown-preview"></main>
            <aside id="toc-container"></aside>
        </div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-view-mode');
    document.documentElement.removeAttribute('data-document-format');
    document.documentElement.style.cssText = '';
    Object.defineProperty(window, 'scrollY', { value: 0, writable: true, configurable: true });
    Object.defineProperty(window, 'scrollX', { value: 0, writable: true, configurable: true });
}

function restoreDescriptor(target: object, prop: PropertyKey, desc: PropertyDescriptor | undefined): void {
    if (desc) {
        Object.defineProperty(target, prop, desc);
    } else {
        delete (target as Record<PropertyKey, unknown>)[prop];
    }
}

function copyMarkdownFromSelection(root: HTMLElement): string {
    const store = new Map<string, string>();
    const ev = {
        clipboardData: {
            setData: (type: string, val: string) => { store.set(type, val); },
            getData: (type: string) => store.get(type) ?? '',
        },
        preventDefault: jest.fn(),
    } as unknown as ClipboardEvent;
    expect(copySelectionWithFormat(ev, root, 'markdown')).toBe(true);
    return store.get('text/plain') ?? '';
}

describe('Web Renderer R43 regressions (F-01..F-20)', () => {
    let origScrollIntoViewDesc: PropertyDescriptor | undefined;
    let origScrollToDesc: PropertyDescriptor | undefined;
    let origWebkitDesc: PropertyDescriptor | undefined;

    beforeAll(async () => {
        if (typeof DOMRect === 'undefined') {
            (globalThis as unknown as { DOMRect: unknown }).DOMRect = class {
                x: number; y: number; width: number; height: number;
                top: number; left: number; right: number; bottom: number;
                constructor(x = 0, y = 0, width = 0, height = 0) {
                    this.x = x; this.y = y; this.width = width; this.height = height;
                    this.left = x; this.top = y; this.right = x + width; this.bottom = y + height;
                }
            };
        }
        buildShellDOM();
        await import('../src/index');
    });

    beforeEach(() => {
        origScrollIntoViewDesc = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollIntoView');
        origScrollToDesc = Object.getOwnPropertyDescriptor(window, 'scrollTo');
        origWebkitDesc = Object.getOwnPropertyDescriptor(window, 'webkit');
        mermaidRenderMock.mockReset();
        mermaidInitializeMock.mockReset();
        graphvizDotMock.mockReset();
        vegaParseMock.mockClear();
        vegaToSvgMock.mockClear();
        mermaidRenderMock.mockImplementation(async (id: string, code: string) => ({
            svg: `<svg id="${id}" data-code="${code.replace(/"/g, '&quot;')}" viewBox="0 0 120 60" width="120" height="60"><text>${code.replace(/</g, '&lt;')}</text></svg>`,
        }));
        graphvizDotMock.mockImplementation((src: string) =>
            `<svg data-dot="${src.replace(/"/g, '&quot;')}" viewBox="0 0 100 50" width="100" height="50"><text>${src.replace(/</g, '&lt;')}</text></svg>`
        );
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface?.();
        buildShellDOM();
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface?.();
        jest.restoreAllMocks();
        restoreDescriptor(Element.prototype, 'scrollIntoView', origScrollIntoViewDesc);
        restoreDescriptor(window, 'scrollTo', origScrollToDesc);
        restoreDescriptor(window, 'webkit', origWebkitDesc);
    });

    test('F-01: Quick Look Follow preserves tables across split </table> and split <tr> appends', async () => {
        const prefix = '<table>\n<tr><td>Account 123</td></tr>\n\n<';
        expect(prefix.length).toBe(40);

        for (const [label, delta1, delta2, expectedCells] of [
            ['split-close-table', '/table>\n\nAfter', '\n\nMore', ['Account 123']],
            ['split-new-tr', 'tr><td>Row 2</td></tr>\n</table>\n\nAfter', '\n\nMore', ['Account 123', 'Row 2']],
        ] as const) {
            window.resetDocumentSurface?.();
            buildShellDOM();
            const preview = document.getElementById('markdown-preview')!;
            const opts = {
                context: 'quicklook' as const,
                followFile: true,
                documentId: `f01-${label}`,
                documentGeneration: `gen-f01-${label}`,
            };
            await window.renderMarkdown(prefix, opts);
            window.setQuickLookFollow(true);
            await window.renderMarkdown(prefix, opts);

            const res1 = await window.renderMarkdown(delta1, { ...opts, followAppendBase: prefix.length });
            expect(res1).toBeUndefined();
            const cellsAfter1 = Array.from(preview.querySelectorAll('table td')).map(td => td.textContent?.trim());
            expect(cellsAfter1).toEqual([...expectedCells]);
            expect(preview.textContent).toContain('After');

            const res2 = await window.renderMarkdown(delta2, { ...opts, followAppendBase: prefix.length + delta1.length });
            expect(res2).toBeUndefined();
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
            const pkgFollow = await window.exportHTMLPackage();
            expect(pkgFollow.status).toBe('ok');
            const followCells = Array.from(preview.querySelectorAll('table td')).map(td => td.textContent?.trim());
            expect(followCells).toEqual([...expectedCells]);

            // Compare against a fresh single-pass render of the identical complete source.
            const fullSource = prefix + delta1 + delta2;
            window.resetDocumentSurface?.();
            buildShellDOM();
            const freshPreview = document.getElementById('markdown-preview')!;
            await window.renderMarkdown(fullSource, { context: 'quicklook', documentId: `f01-fresh-${label}` });
            const freshCells = Array.from(freshPreview.querySelectorAll('table td')).map(td => td.textContent?.trim());
            expect(followCells).toEqual(freshCells);
            for (const cell of expectedCells) {
                expect(pkgFollow.html).toContain(cell);
            }
            expect(pkgFollow.html).toContain('After');
            expect(pkgFollow.html).toContain('More');
        }
    });

    test('F-02: diagram conversion respects CSS hiding, hidden descendants, visible overrides, and dark theme switch', async () => {
        const probe = document.createElement('code');
        probe.innerHTML = 'digraph G { A <span hidden>-&gt; X</span><span style="display:none">-&gt; Y</span><span style="visibility:hidden">-&gt; Z<span style="visibility:visible">-&gt; V</span></span> -&gt; B }';
        expect(extractCodeElementText(probe)).toBe('digraph G { A -> V -> B }');

        const doc = [
            '<pre id="hide-display" class="hljs" style="display:none"><code class="language-dot">digraph G { H1 -&gt; H2 }</code></pre>',
            '',
            '<pre id="hide-vis" class="hljs"><code class="language-dot" style="visibility:hidden">digraph G { H3 -&gt; H4 }</code></pre>',
            '',
            '<div style="visibility:hidden"><pre id="vis-override" class="hljs" style="visibility:visible"><code class="language-dot">digraph G { A <span hidden>-&gt; X</span> -&gt; B }</code></pre></div>',
            '',
            '<pre id="hide-mm" style="display:none"><code class="language-mermaid">graph TD\nHidden --&gt; Node</code></pre>',
            '',
            '<pre id="hide-vg" class="hljs" style="visibility:hidden"><code class="language-vega">{"width":50}</code></pre>',
            '',
            '<div style="visibility:hidden"><pre id="vis-mm" style="visibility:visible"><code class="language-mermaid">graph TD\nM1 --&gt; M2</code></pre></div>',
        ].join('\n');

        await window.renderMarkdown(doc, { context: 'app', theme: 'default' });
        const preview = document.getElementById('markdown-preview')!;

        // Hidden blocks must remain unconverted `<pre>` elements.
        for (const id of ['hide-display', 'hide-vis', 'hide-mm', 'hide-vg']) {
            expect(preview.querySelector(`#${id}`)?.tagName).toBe('PRE');
        }
        // Visible override blocks convert with hidden descendants excluded and visibility preserved.
        expect(graphvizDotMock).toHaveBeenCalledTimes(1);
        expect(graphvizDotMock.mock.calls[0][0]).not.toContain('X');
        expect(graphvizDotMock.mock.calls[0][0]).toContain('A');
        expect(graphvizDotMock.mock.calls[0][0]).toContain('B');
        const visDot = preview.querySelector<HTMLElement>('#vis-override')!;
        expect(visDot.classList.contains('graphviz-diagram')).toBe(true);
        expect(visDot.style.visibility).toBe('visible');

        expect(mermaidRenderMock).toHaveBeenCalledTimes(1);
        expect(vegaToSvgMock).not.toHaveBeenCalled();

        // Dark theme refresh keeps hidden blocks hidden and visible override visible in exported HTML.
        window.updateTheme('dark');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(preview.querySelector('#hide-mm')?.tagName).toBe('PRE');
        expect(preview.querySelector<HTMLElement>('#vis-mm')?.style.visibility).toBe('visible');
        const exported = window.exportHTML();
        expect(exported).toContain('id="hide-display"');
        expect(exported).toContain('display:none');
        expect(exported).not.toContain('H1 -&gt; H2</text>');
    });

    test('F-03: permanently hidden failures do not block export or mount unreachable controls, while visible siblings and revealable containers do', async () => {
        const posted: Array<Record<string, unknown>> = [];
        window.webkit = {
            messageHandlers: {
                errorFeedback: { postMessage: (msg: unknown) => posted.push(msg as Record<string, unknown>) },
            },
        };
        const preview = document.getElementById('markdown-preview')!;

        // 1. Hidden math, hidden invalid DOT, and hidden failing image -> ready with zero hidden controls.
        const hiddenOnly = [
            'Before <span hidden>$\\badcmd$</span> after.',
            '',
            '<div hidden><pre class="hljs"><code class="language-dot">digraph { broken</code></pre></div>',
            '',
            '<div style="display:none"><img id="hidden-img" src="missing.png" alt="hidden"></div>',
        ].join('\n');
        graphvizDotMock.mockImplementationOnce(() => { throw new Error('syntax error'); });
        await window.renderMarkdown(hiddenOnly, {
            context: 'app',
            documentGeneration: 'gen-f03-hidden',
            baseUrl: '/tmp/docs',
            canChooseImageFolder: true,
        });
        const hiddenImg = preview.querySelector<HTMLImageElement>('#hidden-img')!;
        hiddenImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(posted.filter(m => m.action === 'record')).toHaveLength(0);
        expect(preview.querySelector('.error-feedback-controls')).toBeNull();

        // 2. Hidden sibling + visible sibling -> visible failure blocks export with reachable controls.
        posted.length = 0;
        await window.renderMarkdown('Before <span hidden>$\\badcmd$</span> and visible $\\badcmd$ after.', {
            context: 'app',
            documentGeneration: 'gen-f03-mixed',
        });
        await new Promise(r => setTimeout(r, 20));
        expect(await window.prepareExport()).toEqual({ status: 'mathematics' });
        const controls = Array.from(preview.querySelectorAll<HTMLElement>('.error-feedback-controls'));
        expect(controls).toHaveLength(1);
        expect(controls[0].closest('[hidden]')).toBeNull();

        // 3. Revealable closed <details> and renderer-collapsed blockquote remain eligible!
        posted.length = 0;
        await window.renderMarkdown('> $\\badcmd$\n\n<details><summary>Open</summary>\n\n$x$\n\n</details>', {
            context: 'app',
            collapseBlockquotes: true,
            documentGeneration: 'gen-f03-quote',
        });
        await new Promise(r => setTimeout(r, 20));
        expect(await window.prepareExport()).toEqual({ status: 'mathematics' });
    });

    test('F-04: provably inactive <picture><source> sharing fallback URL cannot make fallback optional or join its group', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // 1. Inactive source with shared URL + unreachable remote candidate.
        await window.renderMarkdown(
            '<picture><source media="not all" srcset="cover.png 1x, https://example.org/never.png 2x"><img src="cover.png" alt="Cover"></picture>',
            { context: 'app', baseUrl: '/tmp/docs', renderVersion: 7 }
        );
        const img1 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img1, 'complete', { value: true, configurable: true });
        Object.defineProperty(img1, 'naturalWidth', { value: 100, configurable: true });
        Object.defineProperty(img1, 'currentSrc', { value: img1.src, configurable: true });

        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        expect(() => window.exportHTML()).toThrow(/exportHTMLPackage/);
        const pkg1 = await window.exportHTMLPackage();
        expect(pkg1.status).toBe('ok');
        const srcSlot1 = pkg1.slots.find(s => s.attribute === 'src');
        const srcsetSlot1 = pkg1.slots.find(s => s.attribute === 'srcset');
        expect(srcSlot1?.groupId).toBe('pic-0');
        expect(srcSlot1?.candidates[0]?.selected).toBe(true);
        expect(srcsetSlot1?.groupId).toBeUndefined();
        expect(srcsetSlot1?.candidates.every(c => !c.selected)).toBe(true);

        // 2. Inactive source with shared URL + second local candidate must NOT share groupId with fallback!
        await window.renderMarkdown(
            '<picture><source media="not all" srcset="cover.png 1x, other.png 2x"><img src="cover.png" alt="Cover"></picture>',
            { context: 'app', baseUrl: '/tmp/docs', renderVersion: 7 }
        );
        const img2 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img2, 'complete', { value: true, configurable: true });
        Object.defineProperty(img2, 'naturalWidth', { value: 100, configurable: true });
        Object.defineProperty(img2, 'currentSrc', { value: img2.src, configurable: true });

        const pkg2 = await window.exportHTMLPackage();
        expect(pkg2.status).toBe('ok');
        const srcSlot2 = pkg2.slots.find(s => s.attribute === 'src');
        const srcsetSlot2 = pkg2.slots.find(s => s.attribute === 'srcset');
        expect(srcSlot2?.groupId).toBe('pic-0');
        expect(srcsetSlot2?.groupId).toBeUndefined();
    });

    test('F-05: parenthesized and surcharge prices do not consume following link destinations containing $', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const doc of [
            'Regular ($5). See [docs](rates/$USD.md).',
            'Regular $5+tax. See [docs](rates/$USD.md).',
            'Regular **$5**. See [docs](rates/$USD.md).',
            'Regular $.50. See [docs](rates/$USD.md).',
        ]) {
            await window.renderMarkdown(doc, { context: 'app' });
            const links = Array.from(preview.querySelectorAll<HTMLAnchorElement>('a'));
            expect(links).toHaveLength(1);
            expect(links[0].getAttribute('href')).toBe('rates/$USD.md');
            expect(links[0].textContent).toBe('docs');
            expect(preview.querySelector('.flux-math')).toBeNull();
        }
        // Control: genuine `$5+x$` stays math.
        const md = new MarkdownIt({ html: true, linkify: true });
        const sources = installMathSyntax(md, 'f05-ctrl');
        md.render('Value $5+x$ here.');
        expect(sources.map(s => s.raw)).toEqual(['$5+x$']);
    });

    test('F-06: formatted (**$5**) and leading-decimal ($.50) prices preserve following independent formulas', () => {
        const parse = (input: string) => {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md, 'f06');
            const html = md.render(input);
            return { html, raws: sources.map(s => s.raw) };
        };
        const bold = parse('Price **$5**. Total=$x$.');
        expect(bold.raws).toEqual(['$x$']);
        expect(bold.html).toContain('<strong>$5</strong>');

        const frac = parse('Price $.50, total=$x$.');
        expect(frac.raws).toEqual(['$x$']);

        // Controls: genuine `$.5+x$` and `($5+x$)` remain math!
        expect(parse('Formula $.5+x$ stays math.').raws).toEqual(['$.5+x$']);
        expect(parse('Formula ($5+x$) stays math.').raws).toEqual(['$5+x$']);
    });

    test('F-07: Copy as Markdown preserves repeated spaces, tabs, and adjacent inline <code> runs', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // 1. Repeated spaces inside partial paragraph selection of inline code.
        await window.renderMarkdown('Before `printf("a  b")` after.', { context: 'app' });
        const code1 = preview.querySelector('code')!;
        const r1 = document.createRange();
        r1.selectNode(code1);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r1);
        const copied1 = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copied1, { context: 'app' });
        expect(preview.querySelector('code')?.textContent).toBe('printf("a  b")');

        // 2. Tab inside inline code in a paragraph with a reference link (bypasses blockSource).
        await window.renderMarkdown('Use `a\tb` per [ref][r].\n\n[r]: https://example.org', { context: 'app' });
        const p2 = preview.querySelector('p')!;
        const r2 = document.createRange();
        r2.selectNodeContents(p2);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r2);
        const copied2 = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copied2, { context: 'app' });
        expect(preview.querySelector('code')?.textContent).toBe('a\tb');

        // 3. Adjacent inline <code>x</code><code>y</code> never collide backticks.
        await window.renderMarkdown('Before <code>x</code><code>y</code> after.', { context: 'app' });
        const codes = preview.querySelectorAll('code');
        const r3 = document.createRange();
        r3.setStartBefore(codes[0]);
        r3.setEndAfter(codes[1]);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r3);
        const copied3 = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copied3, { context: 'app' });
        const roundTripped = Array.from(preview.querySelectorAll('code')).map(el => el.textContent);
        expect(roundTripped).toEqual(['x', 'y']);
        expect(preview.textContent).not.toContain('`');
    });

    test('F-08: Markdown image alt preserves decoded entities and escaped punctuation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '![A &lt; B](pic1.png)\n\n![A \\$5 &amp; \\#1](pic2.png)\n\n![A &#60; &#x3E; *em* `code` $x$](pic3.png)',
            { context: 'app' }
        );
        const imgs = Array.from(preview.querySelectorAll<HTMLImageElement>('img'));
        expect(imgs.map(i => i.alt)).toEqual([
            'A < B',
            'A $5 & #1',
            'A < > em code $x$',
        ]);
        const pkg = await window.exportHTMLPackage();
        const parsed = new DOMParser().parseFromString(pkg.html, 'text/html');
        expect(Array.from(parsed.querySelectorAll('img')).map(i => i.getAttribute('alt'))).toEqual([
            'A < B',
            'A $5 & #1',
            'A < > em code $x$',
        ]);
    });

    test('F-09: copying an exclamation mark before a link escapes ! so paste keeps a link and zero images', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // 1. Partial selection of `!` + link.
        await window.renderMarkdown('prefix \\![docs](manual.md) suffix', { context: 'app' });
        const p1 = preview.querySelector('p')!;
        const textNode = p1.firstChild as Text;
        const a1 = p1.querySelector('a')!;
        const r1 = document.createRange();
        r1.setStart(textNode, textNode.data.indexOf('!'));
        r1.setEndAfter(a1);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r1);
        const copied1 = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copied1, { context: 'app' });
        expect(preview.querySelectorAll('img')).toHaveLength(0);
        const roundLinks1 = preview.querySelectorAll<HTMLAnchorElement>('a');
        expect(roundLinks1).toHaveLength(1);
        expect(roundLinks1[0].getAttribute('href')).toBe('manual.md');
        expect(preview.textContent).toContain('!docs');

        // 2. Whole paragraph with reference link.
        await window.renderMarkdown('prefix \\![docs][r] suffix\n\n[r]: manual.md', { context: 'app' });
        const p2 = preview.querySelector('p')!;
        const r2 = document.createRange();
        r2.selectNodeContents(p2);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r2);
        const copied2 = copyMarkdownFromSelection(preview);
        await window.renderMarkdown(copied2, { context: 'app' });
        expect(preview.querySelectorAll('img')).toHaveLength(0);
        expect(preview.querySelectorAll('a')).toHaveLength(1);
        expect(preview.querySelector('a')?.getAttribute('href')).toBe('manual.md');
        expect(preview.textContent).toContain('!docs');
    });

    test('F-10: authored data-selection-* attributes never replace selected clipboard text while genuine math/footnotes work', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const [attr, val] of [
            ['data-selection-raw', 'else'],
            ['data-selection-math', 'X'],
            ['data-selection-source', 'Y'],
        ] as const) {
            await window.renderMarkdown(
                `prefix <span ${attr}="${val}">these words</span> and $a+b$[^1] suffix.\n\n[^1]: note`,
                { context: 'app' }
            );
            const span = preview.querySelector('span')!;
            const r = document.createRange();
            r.selectNodeContents(span);
            window.getSelection()!.removeAllRanges();
            window.getSelection()!.addRange(r);
            expect(copyMarkdownFromSelection(preview)).toBe('these words');
        }
        // Genuine math + footnote substitution still works in the same paragraph!
        await window.renderMarkdown(
            'See <span data-selection-raw="spoof">real</span> $a+b$[^fn] [link][r].\n\n[^fn]: footnote\n\n[r]: https://example.org',
            { context: 'app' }
        );
        const p = preview.querySelector('p')!;
        const rFull = document.createRange();
        rFull.selectNodeContents(p);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(rFull);
        const copiedFull = copyMarkdownFromSelection(preview);
        expect(copiedFull).toContain('real');
        expect(copiedFull).not.toContain('spoof');
        expect(copiedFull).toContain('$a+b$');
        expect(copiedFull).toContain('[^fn]');
    });

    test('F-11: ineligible trailing or media="not all" <source> elements keep alt-only <picture><img> ready', async () => {
        for (const doc of [
            '<picture><img alt="ALT"></picture>',
            '<picture><img alt="ALT"><source srcset="ignored.png 1x"></picture>',
            '<picture><img alt="ALT"><source srcset="ignored.png 0q"></picture>',
            '<picture><source media="not all" srcset="ignored.png"><img alt="ALT"></picture>',
            '<picture><source media="not all" srcset="ignored.png 0q"><img alt="ALT"></picture>',
        ]) {
            await window.renderMarkdown(doc, { context: 'app', baseUrl: '/tmp/docs' });
            const preview = document.getElementById('markdown-preview')!;
            const img = preview.querySelector<HTMLImageElement>('img')!;
            expect(img.classList.contains('image-load-failed')).toBe(false);
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
        }
        // Control: genuinely participating preceding invalid-only source still errors.
        await window.renderMarkdown('<picture><source srcset="bad.png 0q"><img alt="ALT"></picture>', { context: 'app' });
        expect((await window.prepareExport()).status).toBe('image');
    });

    test('F-12: empty Markdown image destination ![empty]() never resolves to document directory or requests folder recovery', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('![empty]()', {
            context: 'app',
            baseUrl: '/tmp/docs',
            renderVersion: 7,
            canChooseImageFolder: true,
        });
        const img = preview.querySelector<HTMLImageElement>('img')!;
        expect(img.alt).toBe('empty');
        expect(img.getAttribute('src')).toBeNull();
        expect(img.dataset.chooseImageFolder).toBeUndefined();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots).toHaveLength(0);
        expect(pkg.html).not.toContain('/tmp/docs');
    });

    test('F-13 & F-14: Typst transpiler supports |=> and escaped punctuation (\\~, \\*, \\%, \\\\) while keeping line breaks distinct', async () => {
        // F-13: |=> in Quick Look fence + assistive text + quoted control
        const arrowHtml = await renderTypstViaTranspilation('x |=> y');
        expect(arrowHtml).not.toContain('merror');
        const arrowTpl = document.createElement('template');
        arrowTpl.innerHTML = arrowHtml;
        expect(arrowTpl.content.querySelector('mjx-assistive-mml')?.textContent).toContain('⤇');
        expect(transpileTypstToLatex('"|=>"')).toContain('|=>');

        await window.renderMarkdown('```typst\nx |=> y\n```', { context: 'quicklook' });
        expect(document.querySelector('.typst-error')).toBeNull();
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        // F-14: escaped punctuation renders cleanly via MathJax without errors
        for (const [src, expectedAssist] of [
            ['a \\~ b', '~'],
            ['a \\* b', '*'],
            ['a \\% b', '%'],
            ['a \\\\ b', '\\'],
        ] as const) {
            const html = await renderTypstViaTranspilation(src);
            expect(html).not.toContain('merror');
            const tpl = document.createElement('template');
            tpl.innerHTML = html;
            expect(tpl.content.querySelector('mjx-assistive-mml')?.textContent).toContain(expectedAssist);
        }
        // Controls: bare `a ~ b` maps to similarity `∼`, `a \ b` stays a line break `\\`, quoted `"\~"` stays literal.
        expect(transpileTypstToLatex('a ~ b')).toContain('∼');
        expect(transpileTypstToLatex('a \\ b')).toContain('\\\\');
        expect(transpileTypstToLatex('a \\\\ b')).toContain('\\textbackslash{}');
        expect(transpileTypstToLatex('a "\\~" b')).toContain('\\textbackslash{}\\textasciitilde{}');
    });

    test('F-15: code line numbers keep hidden descendants intact without exposing hidden newlines or <br> splits', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const htmlCode of [
            '<pre class="hljs"><code>co<span hidden>X\nY</span>de</code></pre>',
            '<pre class="hljs"><code>co<span style="display:none">X<br>Y</span>de</code></pre>',
            '<pre class="hljs"><code>co<span hidden><br></span>de</code></pre>',
        ]) {
            for (const showLineNumbers of [false, true]) {
                await window.renderMarkdown(htmlCode, { context: 'app', showLineNumbers });
                if (showLineNumbers) {
                    expect(preview.querySelectorAll('.code-line')).toHaveLength(1);
                }
                const engine = new SearchEngine();
                const matchCount = engine.search('code', { caseSensitive: false, wholeWord: false, useRegex: false });
                expect(matchCount).toBe(1);
                engine.clear();
            }
        }
        // Control: visible <br> still splits into two numbered lines.
        await window.renderMarkdown('<pre class="hljs"><code>co<br>de</code></pre>', { context: 'app', showLineNumbers: true });
        expect(preview.querySelectorAll('.code-line')).toHaveLength(2);
    });

    test('F-16: same-line jump chooses revealable sibling over hidden first sibling and rejects all-hidden line', async () => {
        const scrollSpy = jest.fn();
        Element.prototype.scrollIntoView = scrollSpy;

        for (const doc of [
            '<div hidden>none</div><p id="visible">Visible</p>',
            '<div style="display:none">none</div><p id="visible">Visible</p>',
            '<p id="visible">Visible</p><div hidden>none</div>',
        ]) {
            scrollSpy.mockClear();
            await window.renderMarkdown(doc, { context: 'app' });
            expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
            expect(scrollSpy).toHaveBeenCalledTimes(1);
        }

        // All-hidden line still returns false.
        scrollSpy.mockClear();
        await window.renderMarkdown('<div hidden>none</div>\n\n<p>Later</p>', { context: 'app' });
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(false);
        expect(scrollSpy).not.toHaveBeenCalled();

        // Collapsed quote remains revealable on line jump.
        scrollSpy.mockClear();
        await window.renderMarkdown('> Quoted line', { context: 'app', collapseBlockquotes: true });
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
        expect(scrollSpy).toHaveBeenCalledTimes(1);
    });

    test('F-17: hidden SVG images get no zoom/focus controls; Focus gates on readiness and works after delayed load or quote expansion', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // 1. Author-hidden SVG images (`display:none`, `hidden`, hidden link) get ZERO zoom wrapper or Focus button.
        for (const hiddenSvg of [
            '<p><img style="display:none" src="icon.svg" alt="Hidden chart"></p>',
            '<p><img hidden src="icon.svg" alt="Hidden chart"></p>',
            '<p><a style="display:none" href="https://example.org"><img src="icon.svg" alt="Hidden chart"></a></p>',
        ]) {
            await window.renderMarkdown(hiddenSvg, { context: 'app' });
            expect(preview.querySelector('.svg-image-diagram')).toBeNull();
            expect(preview.querySelector('.svg-image-viewport')).toBeNull();
            expect(preview.querySelector('[data-diagram-action="focus"]')).toBeNull();
        }

        // 2. Visible SVG image: Focus disabled while unloaded, enabled after delayed load!
        await window.renderMarkdown('<p><img src="icon.svg" alt="Chart"></p>', { context: 'app' });
        const host = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
        expect(host).not.toBeNull();
        const img = host.querySelector<HTMLImageElement>('img')!;
        const focusBtn = host.querySelector<HTMLButtonElement>('[data-diagram-action="focus"]')!;
        expect(focusBtn.disabled).toBe(true);
        focusBtn.click();
        expect(isDiagramFocusOpen()).toBe(false);

        Object.defineProperty(img, 'naturalWidth', { value: 120, configurable: true });
        Object.defineProperty(img, 'naturalHeight', { value: 60, configurable: true });
        img.getBoundingClientRect = () => new DOMRect(0, 0, 120, 60);
        img.dispatchEvent(new Event('load'));
        expect(focusBtn.disabled).toBe(false);
        focusBtn.click();
        expect(isDiagramFocusOpen()).toBe(true);
        closeDiagramFocus({ restoreState: false });

        // 3. Standalone SVG inside a collapsed blockquote stays wrappable and becomes focusable when reopened!
        await window.renderMarkdown('> ![Chart](icon.svg)', { context: 'app', collapseBlockquotes: true });
        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        const quoteHost = quote.querySelector<HTMLElement>('.svg-image-diagram')!;
        expect(quoteHost).not.toBeNull();
        const quoteImg = quoteHost.querySelector<HTMLImageElement>('img')!;
        const quoteFocusBtn = quoteHost.querySelector<HTMLButtonElement>('[data-diagram-action="focus"]')!;
        Object.defineProperty(quoteImg, 'naturalWidth', { value: 120, configurable: true });
        Object.defineProperty(quoteImg, 'naturalHeight', { value: 60, configurable: true });
        quoteImg.getBoundingClientRect = () => (quote.style.display === 'none' ? new DOMRect(0, 0, 0, 0) : new DOMRect(0, 0, 120, 60));
        expect(expandCollapsedQuote(quote, { focus: false })).toBe(true);
        expect(quoteFocusBtn.disabled).toBe(false);
        quoteFocusBtn.click();
        expect(isDiagramFocusOpen()).toBe(true);
        closeDiagramFocus({ restoreState: false });
    });
});
