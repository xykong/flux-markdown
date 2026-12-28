/**
 * Comprehensive regression tests for all 13 Web Renderer findings at 15463e5b (F-01..F-13).
 */

import { TextEncoder, TextDecoder } from 'util';

const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="40" viewBox="0 0 120 40"><text>M</text></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: (...args: [string]) => mermaidRenderMock(...args),
    },
}));

// Use the REAL Vega 6 and Vega-Lite 6 engines in this suite so F-02 verifies actual emitted
// SVG background and text fill colors rather than Jest module mocks.
jest.mock('vega', () => jest.requireActual('../node_modules/vega/build/vega.js'));
jest.mock('vega-lite', () => jest.requireActual('../node_modules/vega-lite/build/vega-lite.min.js'));

import { transpileTypstToLatex } from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { installErrorFeedback, setFeedbackGeneration } from '../src/error-feedback';
import { markRendererOwned } from '../src/renderer-owned';

function setupShellDOM(): void {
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
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-view-mode');
}

describe('Round 45 Web Renderer Regressions (F-01..F-13)', () => {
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
        if (typeof Element.prototype.scrollIntoView !== 'function') {
            Element.prototype.scrollIntoView = jest.fn();
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        setupShellDOM();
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
        jest.useRealTimers();
        window.resetDocumentSurface?.();
        setupShellDOM();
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
        try { localStorage.clear(); } catch { /* ignore */ }
    });

    test('F-01: dollar sign after qualified prices ($20（含税）, $20(USD)) preserves links and passes prepareExport while keeping valid math', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const doc of [
            '总价$20（含税），[详情](https://example.org/a_$id)',
            'Ticket $20(USD), see [tickets](https://example.org/$name).',
        ]) {
            await window.renderMarkdown(doc, { context: 'app', documentId: 'f01', documentGeneration: 'g1' });
            const links = preview.querySelectorAll('a[href]');
            expect(links).toHaveLength(1);
            expect(links[0].getAttribute('href')).toContain('$');
            expect(preview.querySelector('.math-error')).toBeNull();
            expect(preview.querySelector('.flux-math-source')).toBeNull();
            const readiness = await window.prepareExport!();
            expect(readiness.status).toBe('ready');
        }

        // Control: genuine numeric math expressions remain math.
        await window.renderMarkdown('Inline $5k+x$ and $20(x+1)$ remain math.', {
            context: 'app',
            documentId: 'f01-ctrl',
            documentGeneration: 'g2',
        });
        expect(preview.querySelectorAll('.flux-math-source').length).toBe(2);
        expect(preview.querySelector('.math-error')).toBeNull();
    });

    test('F-02: expression-backed dark Vega and Vega-Lite backgrounds emit readable light text in preview and export', async () => {
        const vlSpec = JSON.stringify({
            params: [{ name: 'panel', value: '#000000' }],
            background: { expr: 'panel' },
            data: { values: [{ label: 'hello' }] },
            mark: 'text',
            encoding: { text: { field: 'label', type: 'nominal' } },
        });
        const vgSpec = JSON.stringify({
            width: 130,
            height: 60,
            signals: [{ name: 'dark', value: true }],
            background: { signal: "dark ? 'black' : 'white'" },
            marks: [{
                type: 'text',
                encode: { enter: { text: { value: 'hello' }, x: { value: 10 }, y: { value: 20 } } },
            }],
        });

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            `\`\`\`vega-lite\n${vlSpec}\n\`\`\`\n\n\`\`\`vega\n${vgSpec}\n\`\`\``,
            { context: 'app', theme: 'light', documentId: 'f02', documentGeneration: 'g1' }
        );
        const assertReadableTextContrast = (root: ParentNode) => {
            const svgs = Array.from(root.querySelectorAll('.vega-diagram svg'));
            expect(svgs).toHaveLength(2);
            for (const svg of svgs) {
                const textNode = Array.from(svg.querySelectorAll('text')).find(t => (t.textContent || '').includes('hello'));
                expect(textNode).toBeDefined();
                const fill = (textNode!.getAttribute('fill') || '').toLowerCase();
                expect(fill).not.toBe('black');
                expect(fill).not.toBe('#000');
                expect(fill).not.toBe('#000000');
                expect(fill).toBe('#e6edf3');
            }
        };
        assertReadableTextContrast(preview);

        await window.updateTheme('dark');
        expect((await window.prepareExport!()).status).toBe('ready');
        assertReadableTextContrast(preview);

        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');
        const exportedDoc = new DOMParser().parseFromString(pkg.html, 'text/html');
        assertReadableTextContrast(exportedDoc);
    });

    test('F-03: Quick Look Typst transpilation accepts |x|^2, x\'_1, astral math letters (𝑥_1), and symbol script operands (x^+)', async () => {
        for (const expr of ['|x|^2', '||v||_2', "x'_1", '𝑥_1', 'x^+', 'x^-', 'x^*']) {
            const latex = transpileTypstToLatex(expr);
            expect(latex.length).toBeGreaterThan(0);
            expect(latex).not.toContain('\uFFFD');
        }
        expect(transpileTypstToLatex('𝑥_1')).toContain('𝑥');

        const preview = document.getElementById('markdown-preview')!;
        for (const expr of ['|x|^2', "x'_1", '𝑥_1', 'x^+']) {
            await window.renderMarkdown(`\`\`\`typst\n${expr}\n\`\`\``, {
                context: 'quicklook',
                enableTypst: true,
                documentId: 'f03',
                documentGeneration: 'g1',
            });
            expect(preview.querySelector('.typst-error')).toBeNull();
            expect(preview.querySelector('.typst-transpiled')).not.toBeNull();
            const readiness = await window.prepareExport!();
            expect(readiness.status).toBe('ready');
        }

        // Control: genuinely incomplete scripts still fail cleanly.
        expect(() => transpileTypstToLatex('x^')).toThrow(/Typst syntax error/i);
        expect(() => transpileTypstToLatex('a__b')).toThrow(/Typst syntax error/i);
    });

    test('F-04: progressive rendering keeps active Find result visible for SVG matches and after Find programmatic scroll', async () => {
        const checkCase = async (body: string, fireSimulatedScroll: boolean) => {
            window.resetDocumentSurface!();
            setupShellDOM();
            const preview = document.getElementById('markdown-preview')!;
            let scrollY = 0;
            Object.defineProperty(window, 'scrollY', { get: () => scrollY, configurable: true });
            const renderPromise = window.renderMarkdown(body, {
                context: 'app',
                documentId: 'find-f04',
                documentGeneration: 'g1',
                collapseBlockquotes: true,
                progressive: true,
            });
            // Wait until the first batch mounts the blockquote while final paragraph is not yet mounted.
            for (let i = 0; i < 40 && !preview.querySelector('blockquote'); i++) {
                await new Promise(r => setTimeout(r, 0));
            }
            expect(preview.querySelector('blockquote')).not.toBeNull();

            window.showSearch!();
            const input = document.querySelector<HTMLInputElement>('#search-container input')!;
            expect(input).not.toBeNull();
            input.value = 'needle';
            input.dispatchEvent(new Event('input', { bubbles: true }));
            if (fireSimulatedScroll) {
                scrollY = 250;
                window.dispatchEvent(new Event('scroll'));
            }

            await renderPromise;
            const quote = preview.querySelector<HTMLElement>('blockquote')!;
            expect(quote).not.toBeNull();
            expect(quote.style.display).not.toBe('none');
            expect(quote.getAttribute('data-flux-collapsed')).not.toBe('true');
        };

        const filler = Array.from({ length: 6 }, () => 'X'.repeat(24500)).join('\n\n');
        const svgDoc = `# top\n\n> <svg><text>needle</text></svg>\n\n${filler}\n\n# end\n\nEnd`;
        const textDoc = `# top\n\n> needle\n\n${filler}\n\n# end\n\nEnd`;
        await checkCase(svgDoc, false);
        await checkCase(textDoc, true);
    });

    test('F-05: imported data-source-line attributes in raw HTML never hijack single-block or whole-document Copy as Markdown', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = 'Alpha\n\n## Gamma\n\n<div data-source-line="1" data-source-line-end="3">Beta</div>';
        await window.renderMarkdown(md, { context: 'app', documentId: 'f05', documentGeneration: 'g1' });

        const betaDiv = Array.from(preview.children).find(el => el.tagName === 'DIV' && el.textContent?.includes('Beta')) as HTMLElement;
        expect(betaDiv).toBeDefined();
        expect(betaDiv.getAttribute('data-source-line')).toBe('5');
        expect(betaDiv.getAttribute('data-source-line-end')).toBe('5');

        const singleRange = document.createRange();
        singleRange.selectNodeContents(betaDiv);
        const copiedSingle = selectedContent(preview, singleRange, 'markdown')!;
        expect(copiedSingle).toContain('Beta');
        expect(copiedSingle).not.toContain('Alpha');
        expect(copiedSingle).not.toContain('Gamma');

        const allRange = document.createRange();
        allRange.selectNodeContents(preview);
        const copiedAll = selectedContent(preview, allRange, 'markdown')!;
        expect(copiedAll).toContain('Alpha');
        expect(copiedAll).toContain('## Gamma');
        expect(copiedAll).toContain('Beta');
        expect(copiedAll.match(/Alpha/g)).toHaveLength(1);
        expect(copiedAll.match(/Gamma/g)).toHaveLength(1);
    });

    test('F-06: partial ordered-list copies preserve reversed counters and mid-list value jumps on round-trip', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // Reversed list: items numbered 3, 2, 1; select first two (3, 2).
        await window.renderMarkdown('<ol reversed><li>one</li><li>two</li><li>three</li></ol>', {
            context: 'app',
            documentId: 'f06-rev',
            documentGeneration: 'g1',
        });
        const revOl = preview.querySelector('ol')!;
        const revLis = revOl.querySelectorAll('li');
        const revRange = document.createRange();
        revRange.setStartBefore(revLis[0]);
        revRange.setEndAfter(revLis[1]);
        const copiedRev = selectedContent(preview, revRange, 'markdown')!;
        expect(copiedRev).toContain('reversed');
        expect(copiedRev).toContain('start="3"');
        await window.renderMarkdown(copiedRev, { context: 'app', documentId: 'f06-rev-rt', documentGeneration: 'g2' });
        const rtRevOl = preview.querySelector('ol')!;
        expect(rtRevOl.hasAttribute('reversed')).toBe(true);
        expect(rtRevOl.getAttribute('start')).toBe('3');
        expect(Array.from(rtRevOl.querySelectorAll('li')).map(li => li.textContent)).toEqual(['one', 'two']);

        // Mid-list jump: items numbered 1, 6, 7; select first two (1, 6).
        await window.renderMarkdown('<ol><li>one</li><li value="6">two</li><li>three</li></ol>', {
            context: 'app',
            documentId: 'f06-jmp',
            documentGeneration: 'g3',
        });
        const jmpOl = preview.querySelector('ol')!;
        const jmpLis = jmpOl.querySelectorAll('li');
        const jmpRange = document.createRange();
        jmpRange.setStartBefore(jmpLis[0]);
        jmpRange.setEndAfter(jmpLis[1]);
        const copiedJmp = selectedContent(preview, jmpRange, 'markdown')!;
        expect(copiedJmp).toContain('value="6"');
        await window.renderMarkdown(copiedJmp, { context: 'app', documentId: 'f06-jmp-rt', documentGeneration: 'g4' });
        const rtJmpLis = preview.querySelectorAll('ol > li');
        expect(rtJmpLis).toHaveLength(2);
        expect(rtJmpLis[0].textContent).toBe('one');
        expect(rtJmpLis[1].getAttribute('value')).toBe('6');
        expect(rtJmpLis[1].textContent).toBe('two');
    });

    test('F-07: partial Copy as Markdown protects literal emoticons (:), :D) and straight quotes on round-trip', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const roundTripPartial = async (source: string, selectSub: string): Promise<string> => {
            await window.renderMarkdown(source, { context: 'app', documentId: 'f07', documentGeneration: 'g1' });
            const textNode = preview.querySelector('p')!.firstChild as Text;
            const full = textNode.data;
            const idx = full.indexOf(selectSub);
            expect(idx).toBeGreaterThanOrEqual(0);
            const range = document.createRange();
            range.setStart(textNode, idx);
            range.setEnd(textNode, idx + selectSub.length);
            const copied = selectedContent(preview, range, 'markdown')!;
            await window.renderMarkdown(copied, { context: 'app', documentId: 'f07-rt', documentGeneration: 'g2' });
            return (preview.querySelector('p')?.textContent || '').trim();
        };

        expect(await roundTripPartial('hello &#58;) world', ':)')).toBe(':)');
        expect(await roundTripPartial('hello &#58;D world', ':D')).toBe(':D');
        expect(await roundTripPartial('hello &quot;quoted&quot; world', '"quoted"')).toBe('"quoted"');
        expect(await roundTripPartial('hello &#39;single&#39; world', "'single'")).toBe("'single'");
    });

    test('F-08: MathML alttext with quoted >, named entities (&ge;), and lookalike data-alttext preserves accessible image alt', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '![Equation <math alttext="x > 0"><mi>fallback</mi></math>](https://example.org/plot.png)\n\n'
            + '![Bound <math data-alttext="wrong" alttext="x &ge; 0"><mi>fb2</mi></math>](https://example.org/plot2.png)\n\n'
            + '![Aria <math aria-label="a > b"><mi>fb3</mi></math>](https://example.org/plot3.png)',
            { context: 'app', documentId: 'f08', documentGeneration: 'g1' }
        );
        const imgs = Array.from(preview.querySelectorAll<HTMLImageElement>('img'));
        expect(imgs).toHaveLength(3);
        expect(imgs[0].alt).toBe('Equation x > 0');
        expect(imgs[1].alt).toBe('Bound x ≥ 0');
        expect(imgs[2].alt).toBe('Aria a > b');

        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');
        const exported = new DOMParser().parseFromString(pkg.html, 'text/html');
        const expImgs = Array.from(exported.querySelectorAll<HTMLImageElement>('img'));
        expect(expImgs.map(i => i.alt)).toEqual(['Equation x > 0', 'Bound x ≥ 0', 'Aria a > b']);
    });

    test('F-09: mixed-script headings resolve Unicode fragments (#café, #глава-1) in live navigation and export while keeping legacy IDs and author ID precedence', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '[go](#café) [ru](#глава-1) [legacy](#caf) [author](#owned)\n\n'
            + '# Café\n\n# Глава 1\n\n<div id="owned">Author</div>\n\n# Owned',
            { context: 'app', documentId: 'f09', documentGeneration: 'g1' }
        );
        const headings = preview.querySelectorAll('h1');
        expect(headings[0].id).toBe('caf');
        expect(headings[1].id).toBe('1');
        expect(window.navigateDocumentPosition!({ anchor: 'café' })).toBe(true);
        expect(window.navigateDocumentPosition!({ anchor: 'глава-1' })).toBe(true);
        expect(window.navigateDocumentPosition!({ anchor: 'caf' })).toBe(true);

        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');
        const exported = new DOMParser().parseFromString(pkg.html, 'text/html');
        const links = Array.from(exported.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links[0].getAttribute('href')).toBe('#caf');
        expect(links[1].getAttribute('href')).toBe('#1');
        expect(links[2].getAttribute('href')).toBe('#caf');
        expect(links[3].getAttribute('href')).toBe('#owned');
        expect(exported.querySelector('[data-heading-unicode-slug]')).toBeNull();
    });

    test('F-10: opening and closing Help preserves expanded math diagnostic disclosure and keyboard focus on its summary', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const stop = installErrorFeedback(document.body, { requireOwned: true });
        try {
            await window.renderMarkdown('# Math\n\n$\\badcommand$', {
                context: 'app',
                documentId: 'f10',
                documentGeneration: 'gen-f10',
            });
            setFeedbackGeneration('gen-f10');
            // Wait for MutationObserver to attach the real MathJax diagnostic disclosure (no synthetic fallback!).
            let details: HTMLDetailsElement | null = null;
            for (let i = 0; i < 20 && !details; i++) {
                await new Promise(r => setTimeout(r, 0));
                details = preview.querySelector<HTMLDetailsElement>('details.error-feedback-details');
            }
            expect(details).not.toBeNull();
            expect(preview.querySelector('.math-error')).not.toBeNull();
            details!.open = true;
            const summary = details!.querySelector<HTMLElement>('summary')!;
            summary.focus();
            expect(document.activeElement).toBe(summary);

            // Require Help to actually open, show its visible dialog, and move focus inside it!
            expect(window.showHelp!()).toBe(true);
            const helpOverlay = document.querySelector<HTMLElement>('#help-overlay.help-overlay-visible');
            expect(helpOverlay).not.toBeNull();
            expect(helpOverlay!.contains(document.activeElement)).toBe(true);

            window.hideHelp!();
            expect(document.querySelector('#help-overlay.help-overlay-visible')).toBeNull();
            expect(summary.isConnected).toBe(true);
            expect(details!.open).toBe(true);
            expect(document.activeElement).toBe(summary);
        } finally {
            stop();
        }
    });

    test('F-11: Mermaid syntax error preserves inner authored code anchor for fragment navigation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        mermaidRenderMock.mockRejectedValueOnce(new Error('Syntax error in text'));
        await window.renderMarkdown(
            '[diagram](#diagram-code)\n\n<pre id="diagram-pre"><code id="diagram-code" class="language-mermaid">not a diagram</code></pre>',
            { context: 'app', documentId: 'f11', documentGeneration: 'g1' }
        );
        expect(preview.querySelector('.mermaid-error')).not.toBeNull();
        expect(preview.querySelector('#diagram-pre')).not.toBeNull();
        expect(preview.querySelector('#diagram-code')).not.toBeNull();
        expect(window.navigateDocumentPosition!({ anchor: 'diagram-code' })).toBe(true);
        expect(window.navigateDocumentPosition!({ anchor: 'diagram-pre' })).toBe(true);
    });

    test('F-12: resetDocumentSurface cancels pending first-run help toast and preserves its shown flag until a new document commits', async () => {
        jest.useFakeTimers();
        try {
            const p1 = window.renderMarkdown('intro', {
                context: 'quicklook',
                documentId: 'f12-1',
                documentGeneration: 'g1',
            });
            await jest.advanceTimersByTimeAsync(100);
            await p1;
            window.resetDocumentSurface!();
            await jest.advanceTimersByTimeAsync(2000);
            expect(window.lastRenderStatus!().status).toBe('invalidated');
            expect(document.getElementById('help-toast')).toBeNull();
            expect(localStorage.getItem('fluxmd-help-shown-v1')).toBeNull();

            // Once a fresh document commits, first-run toast becomes eligible again.
            const p2 = window.renderMarkdown('fresh doc', {
                context: 'quicklook',
                documentId: 'f12-2',
                documentGeneration: 'g2',
            });
            await jest.advanceTimersByTimeAsync(2000);
            await p2;
            expect(localStorage.getItem('fluxmd-help-shown-v1')).toBe('1');
            expect(document.getElementById('help-toast')).not.toBeNull();
        } finally {
            jest.useRealTimers();
        }
    });
});
