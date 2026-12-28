/**
 * @jest-environment jsdom
 */
import { TextEncoder, TextDecoder } from 'util';

jest.mock('vega', () => jest.requireActual('../node_modules/vega/build/vega.js'));
jest.mock('vega-lite', () => jest.requireActual('../node_modules/vega-lite/build/vega-lite.min.js'));
jest.mock('@hpcc-js/wasm-graphviz', () => {
    const fs = jest.requireActual('fs') as typeof import('fs');
    const nodePath = jest.requireActual('path') as typeof import('path');
    const bundlePath = nodePath.resolve(__dirname, '../node_modules/@hpcc-js/wasm-graphviz/dist/index.js');
    const raw = fs.readFileSync(bundlePath, 'utf8');
    const body = raw.replace(
        /export\s*\{([^}]+)\}\s*;?\s*(?:\/\/#[^\n]*)?\s*$/,
        (_match, exportsList: string) => {
            const entries = exportsList.split(',').map(part => {
                const m = part.trim().match(/^(\S+)\s+as\s+(\S+)$/);
                return m ? `${JSON.stringify(m[2])}: ${m[1]}` : `${JSON.stringify(part.trim())}: ${part.trim()}`;
            });
            return `return { ${entries.join(', ')} };`;
        }
    );
    const mod = (new Function(body) as () => { Graphviz: { load: () => Promise<unknown> } })();
    return { Graphviz: mod.Graphviz };
});

import '../src/index';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { findElementByAnchorInRoot } from '../src/anchor-navigation';
import { installErrorFeedback, setFeedbackGeneration } from '../src/error-feedback';
import { headingUnicodeSlug } from '../src/outline';

function setupShellDOM(): void {
    document.body.innerHTML = `
        <div id="reading-controls"></div>
        <div id="toc-sidebar"><ul id="toc-list"></ul></div>
        <div id="markdown-preview"></div>
        <div id="search-container" style="display:none"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
}

// 1x1 valid PNG (base64)
const VALID_PNG_1X1 = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

describe('Web renderer audit regressions (81ffcfed)', () => {
    beforeAll(() => {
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
    });
    beforeEach(() => {
        jest.useRealTimers();
        setupShellDOM();
        window.resetDocumentSurface?.();
        setupShellDOM();
    });

    afterEach(() => {
        jest.useRealTimers();
        window.resetDocumentSurface?.();
    });

    test('F-01: Typst transpilation binds adjacent factorials inside superscripts/subscripts while keeping spaced bangs outside', async () => {
        expect(transpileTypstToLatex('x^n!')).toBe('x^{n!}');
        expect(transpileTypstToLatex('x_n!')).toBe('x_{n!}');
        expect(transpileTypstToLatex('x^n!!')).toBe('x^{n!!}');
        expect(transpileTypstToLatex('x^(n!)')).toBe('x^{n!}');
        expect(transpileTypstToLatex('x^n !')).toBe('x^n !');
        expect(transpileTypstToLatex('x^n!/2')).toBe('\\frac{x^{n!}}{2}');

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```typst\nx^n!\n```\n\n```typst\nx_n!\n```\n\n```typst\nx^n !\n```', {
            context: 'quicklook',
            documentId: 'r46-f01',
            documentGeneration: 'g1',
        });
        const blocks = preview.querySelectorAll('.typst-transpiled');
        expect(blocks.length).toBe(3);
        // First block: `n!` is inside <msup>, NOT outside </msup>
        const mmlSup = blocks[0].querySelector('mjx-assistive-mml msup');
        expect(mmlSup).not.toBeNull();
        expect(mmlSup!.textContent).toContain('!');
        // Second block: `n!` is inside <msub>
        const mmlSub = blocks[1].querySelector('mjx-assistive-mml msub');
        expect(mmlSub).not.toBeNull();
        expect(mmlSub!.textContent).toContain('!');
        // Third block (spaced): `!` sits AFTER </msup>
        const mmlSpacedSup = blocks[2].querySelector('mjx-assistive-mml msup');
        expect(mmlSpacedSup).not.toBeNull();
        expect(mmlSpacedSup!.textContent).not.toContain('!');
    });

    test('F-02: Vega computed signal background with conflicting initial value gets readable light text in both themes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const spec = JSON.stringify({
            width: 130,
            height: 60,
            signals: [
                { name: 'dark', value: true },
                { name: 'panel', value: 'white', update: "dark ? 'black' : 'white'" },
            ],
            background: { signal: 'panel' },
            marks: [{ type: 'text', encode: { enter: { text: { value: 'hello' }, x: { value: 10 }, y: { value: 20 } } } }],
        });
        await window.renderMarkdown(`\`\`\`vega\n${spec}\n\`\`\``, {
            context: 'app',
            theme: 'light',
            documentId: 'r46-f02',
            documentGeneration: 'g1',
        });
        const checkLightFg = () => {
            const svg = preview.querySelector('.vega-diagram svg');
            expect(svg).not.toBeNull();
            const bgRect = svg!.querySelector('rect');
            expect(bgRect?.getAttribute('fill')).toBe('black');
            const textEl = svg!.querySelector('text');
            expect(textEl?.textContent).toContain('hello');
            expect(textEl?.getAttribute('fill')).toBe('#e6edf3');
        };
        checkLightFg();

        await window.updateTheme!('dark');
        checkLightFg();
    });

    test('F-03: Graphviz image-only nodes emit resolved <image> elements and report explicit failure for unsupported image refs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const validMd = '```dot\ndigraph { A [image="logo.png",label="",shape=none]; A -> B; }\n```';
        await window.renderMarkdown(validMd, {
            context: 'app',
            baseUrl: '/tmp/docs',
            imageData: { 'logo.png': VALID_PNG_1X1 },
            documentId: 'r46-f03-ok',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const imgEl = preview.querySelector('.graphviz-diagram svg image');
        expect(imgEl).not.toBeNull();
        const href = imgEl!.getAttribute('href') || imgEl!.getAttributeNS('http://www.w3.org/1999/xlink', 'href') || '';
        expect(href).toBe(VALID_PNG_1X1);

        // Unsupported scheme in Graphviz image ref MUST fail visibly (not silently drop the node!)
        const badMd = '```dot\ndigraph { A [image="javascript:alert(1)",label="",shape=none]; A -> B; }\n```';
        await window.renderMarkdown(badMd, {
            context: 'app',
            documentId: 'r46-f03-bad',
            documentGeneration: 'g2',
        });
        expect(preview.querySelector('.graphviz-error')).not.toBeNull();
        expect(preview.querySelector('pre code.language-dot')).not.toBeNull();
    });

    test('F-04: Author-hidden <math> preserves display:none without emitting errors, Find matches, or export blockers', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<math style="display:none"><mglyph src="icon.png"/></math>\n\n<math style="display:none"><mfrac><mi>x</mi></mfrac></math>\n\n<math style="display:none"><mi>secret</mi></math>\n\nBody',
            {
                context: 'app',
                documentId: 'r46-f04',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.math-error')).toBeNull();
        const hiddenMaths = preview.querySelectorAll('math');
        expect(hiddenMaths.length).toBe(3);
        hiddenMaths.forEach(m => expect((m.getAttribute('style') || '').replace(/\s+/g, '')).toContain('display:none'));

        const readiness = await window.prepareExport!();
        expect(readiness.status).toBe('ready');

        // Hidden MathML is NOT matched by Find
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'secret';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(preview.querySelectorAll('.math-search-highlight, .search-highlight').length).toBe(0);

        // Revealable <details> MathML remains rendered and searchable
        await window.renderMarkdown('<details><summary>Show</summary><math><mi>visibleAlpha</mi></math></details>', {
            context: 'app',
            documentId: 'r46-f04-details',
            documentGeneration: 'g2',
        });
        expect(preview.querySelector('.flux-math')).not.toBeNull();
    });

    test('F-05: Vega dynamic dataset-driven background fetches once per render and keeps backdrop and text consistent', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origFetch = globalThis.fetch;
        let fetchCount = 0;
        const responses = [[{ col: 'black' }], [{ col: 'white' }]];
        globalThis.fetch = (async () => {
            const payload = responses[Math.min(fetchCount, responses.length - 1)];
            fetchCount++;
            return {
                ok: true,
                status: 200,
                text: async () => JSON.stringify(payload),
                json: async () => payload,
            } as unknown as Response;
        }) as typeof fetch;

        try {
            const spec = JSON.stringify({
                width: 130,
                height: 60,
                data: [{ name: 'stats', url: 'https://reader.invalid/chartdata.json', format: { type: 'json' } }],
                background: { signal: "length(data('stats')) ? data('stats')[0].col : 'white'" },
                marks: [{ type: 'text', encode: { enter: { text: { value: 'hello' }, x: { value: 10 }, y: { value: 20 } } } }],
            });
            await window.renderMarkdown(`\`\`\`vega\n${spec}\n\`\`\``, {
                context: 'app',
                theme: 'light',
                documentId: 'r46-f05',
                documentGeneration: 'g1',
            });
            expect(fetchCount).toBe(1);
            const svg = preview.querySelector('.vega-diagram svg');
            expect(svg?.querySelector('rect')?.getAttribute('fill')).toBe('black');
            expect(svg?.querySelector('text')?.getAttribute('fill')).toBe('#e6edf3');
        } finally {
            globalThis.fetch = origFetch;
        }
    });

    test('F-06: Prices with trailing + or attached currency codes do not absorb Markdown links containing $ while keeping numeric math', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            'Save $100+ [details](https://example.org/$value)\n\nCost $5.00USD [more](https://e.org/?q=$calc)\n\nMath $100+x$',
            { context: 'app', documentId: 'r46-f06', documentGeneration: 'g1' }
        );
        const links = Array.from(preview.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links.map(a => a.getAttribute('href'))).toEqual([
            'https://example.org/$value',
            'https://e.org/?q=$calc',
        ]);
        expect(preview.querySelector('.flux-math')).not.toBeNull();
    });

    test('F-07: Incremental Follow allocates unique Unicode heading aliases across appended duplicate headings', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const base = '# Résumé\n\nEntry\n';
        await window.renderMarkdown(base, {
            context: 'quicklook',
            followFile: true,
            documentId: 'r46-f07',
            documentGeneration: 'g1',
        });
        window.setQuickLookFollow?.(true);
        await window.renderMarkdown(base, {
            context: 'quicklook',
            followFile: true,
            followSessionRender: true,
            documentId: 'r46-f07',
            documentGeneration: 'g1',
        });
        const firstH1 = preview.querySelector('h1');
        expect(firstH1?.getAttribute('data-heading-unicode-slug')).toBe('résumé');

        await window.renderMarkdown('\n# Résumé\n\n[next](#résumé-1)\n', {
            context: 'quicklook',
            followFile: true,
            followSessionRender: true,
            followAutomaticUpdate: true,
            followAppendBase: base.length,
            documentId: 'r46-f07',
            documentGeneration: 'g1',
        });
        const headings = Array.from(preview.querySelectorAll('h1'));
        expect(headings.length).toBe(2);
        expect(headings[0]).toBe(firstH1);
        expect(headings[0].getAttribute('data-heading-unicode-slug')).toBe('résumé');
        expect(headings[1].getAttribute('data-heading-unicode-slug')).toBe('résumé-1');
        expect(findElementByAnchorInRoot('résumé-1', preview)).toBe(headings[1]);
    });

    test('F-08: Multiple Find scroll frames during progressive commit keep active Find result visible while manual input supersedes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        let scrollY = 0;
        Object.defineProperty(window, 'scrollY', { get: () => scrollY, configurable: true });
        const body = [
            'Long'.repeat(3600),
            '> needle',
            'A'.repeat(24600),
            ...Array(9).fill('B'.repeat(26000)),
            '# Done',
        ].join('\n\n');

        const renderPromise = window.renderMarkdown(body, {
            context: 'app',
            documentId: 'r46-f08',
            documentGeneration: 'g1',
            collapseBlockquotes: true,
            progressive: true,
        });
        for (let i = 0; i < 60 && !preview.querySelector('blockquote'); i++) {
            await new Promise(r => setTimeout(r, 0));
        }
        expect(preview.querySelector('blockquote')).not.toBeNull();
        expect(preview.querySelector('h1')).toBeNull();

        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'needle';
        input.dispatchEvent(new Event('input', { bubbles: true }));

        // Simulate two successive scroll frames from Find scrollIntoView before progressive render finishes.
        scrollY = 100;
        window.dispatchEvent(new Event('scroll'));
        scrollY = 220;
        window.dispatchEvent(new Event('scroll'));

        await renderPromise;
        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        expect(quote.style.display).not.toBe('none');
        expect(quote.getAttribute('data-flux-collapsed')).not.toBe('true');
    });

    test('F-09: Graphviz authored hyperlinks to existing document headings are not redirected to generated node IDs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '# Node1\n\n```dot\ndigraph { A [URL="#node1", label="jump"]; A -> B; }\n```',
            { context: 'app', documentId: 'r46-f09', documentGeneration: 'g1' }
        );
        const gvLink = preview.querySelector('.graphviz-diagram svg a');
        expect(gvLink).not.toBeNull();
        const href = gvLink!.getAttribute('href') || gvLink!.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
        expect(href).toBe('#node1');
        // Generated node group id itself is still namespaced so it does not collide with <h1 id="node1">
        expect(preview.querySelector('.graphviz-diagram svg g[id="node1"]')).toBeNull();
        expect(preview.querySelector('h1#node1')).not.toBeNull();
    });

    test('F-10 & F-17: Preserved ordered-list copies emit working HTML formatting and handle negative start values', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<ol reversed><li><strong>Plan</strong></li><li><a href="https://example.org">Review</a></li><li>Ship</li></ol>',
            { context: 'app', documentId: 'r46-f10', documentGeneration: 'g1' }
        );
        const lis = preview.querySelectorAll('ol > li');
        const range = document.createRange();
        range.setStartBefore(lis[0]);
        range.setEndAfter(lis[1]);
        const copied = selectedContent(preview, range, 'markdown')!;
        expect(copied).toContain('<strong>Plan</strong>');
        expect(copied).toContain('<a href="https://example.org">Review</a>');
        expect(copied).not.toContain('**Plan**');
        expect(copied).not.toContain('[Review](');

        // Re-render copied text and verify live bold + hyperlink survive!
        await window.renderMarkdown(copied, { context: 'app', documentId: 'r46-f10-re', documentGeneration: 'g2' });
        expect(preview.querySelector('ol[reversed]')?.getAttribute('start')).toBe('3');
        expect(preview.querySelector('strong')?.textContent).toBe('Plan');
        expect(preview.querySelector<HTMLAnchorElement>('a')?.getAttribute('href')).toBe('https://example.org');

        // F-17: Negative starting number preserves <ol start="-1"> instead of turning into a paragraph
        await window.renderMarkdown(
            '<ol start="-1"><li>Plan</li><li>Review</li><li>Ship</li></ol>',
            { context: 'app', documentId: 'r46-f17', documentGeneration: 'g3' }
        );
        const negLis = preview.querySelectorAll('ol > li');
        const negRange = document.createRange();
        negRange.setStartBefore(negLis[0]);
        negRange.setEndAfter(negLis[1]);
        const copiedNeg = selectedContent(preview, negRange, 'markdown')!;
        expect(copiedNeg).toContain('<ol start="-1">');
        await window.renderMarkdown(copiedNeg, { context: 'app', documentId: 'r46-f17-re', documentGeneration: 'g4' });
        expect(preview.querySelector('ol[start="-1"]')).not.toBeNull();
        expect(preview.querySelectorAll('ol > li').length).toBe(2);
    });

    test('F-11: Typst lr() does not emit stray visible periods for short expressions and handles explicit/one-sided delimiters', () => {
        expect(transpileTypstToLatex('lr(x)')).toBe('{\\left. x \\right.}');
        expect(transpileTypstToLatex('lr(1,2)')).toBe('{\\left. 1, 2 \\right.}');
        expect(transpileTypstToLatex('lr(a + b)')).toBe('{\\left. a + b \\right.}');
        expect(transpileTypstToLatex('lr((x))')).toBe('{\\left( x \\right)}');
        expect(transpileTypstToLatex('lr([a, b))')).toBe('{\\left[ a, b \\right)}');
        expect(transpileTypstToLatex('lr((a, b])')).toBe('{\\left( a, b \\right]}');
        expect(transpileTypstToLatex('lr(]a, b[)')).toBe('{\\left] a, b \\right[}');
        expect(transpileTypstToLatex('lr(a/b |)')).toBe('{\\left. \\frac{a}{b} \\right|}');
    });

    test('F-12: Unicode heading aliases retain combining marks and match NFC/NFD equivalents in preview and HTML export', async () => {
        expect(headingUnicodeSlug('अध्याय 1')).toBe('अध्याय-1');
        expect(headingUnicodeSlug('Cafe\u0301')).toBe('café');

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '# अध्याय 1\n\n# Cafe\u0301\n\n[go](#अध्याय-1)\n\n[coffee](#café)\n\n[nfd](#cafe\u0301)',
            { context: 'app', documentId: 'r46-f12', documentGeneration: 'g1' }
        );
        const h1s = preview.querySelectorAll('h1');
        expect(h1s[0].getAttribute('data-heading-unicode-slug')).toBe('अध्याय-1');
        expect(h1s[1].getAttribute('data-heading-unicode-slug')).toBe('café');
        expect(findElementByAnchorInRoot('अध्याय-1', preview)).toBe(h1s[0]);
        expect(findElementByAnchorInRoot('café', preview)).toBe(h1s[1]);
        expect(findElementByAnchorInRoot('cafe\u0301', preview)).toBe(h1s[1]);

        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');
        const exportedDoc = new DOMParser().parseFromString(pkg.html!, 'text/html');
        const links = Array.from(exportedDoc.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links[0].getAttribute('href')).toBe(`#${h1s[0].id}`);
        expect(links[1].getAttribute('href')).toBe(`#${h1s[1].id}`);
        expect(links[2].getAttribute('href')).toBe(`#${h1s[1].id}`);
        expect(window.exportHTML!()).toContain(`href="#${h1s[0].id}"`);
    });

    test('F-13: Whole-word Find matches Latin words next to CJK characters while still rejecting substrings', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('使用Markdown预览\n\n使用**Markdown**预览\n\n使用MarkdownEditor预览', {
            context: 'app',
            documentId: 'r46-f13',
            documentGeneration: 'g1',
        });
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container input:not([type="checkbox"])')!;
        const wholeWordCheckbox = document.querySelector<HTMLInputElement>('#search-container input[type="checkbox"][aria-label*="whole" i]');
        expect(wholeWordCheckbox).not.toBeNull();
        wholeWordCheckbox!.checked = true;
        wholeWordCheckbox!.dispatchEvent(new Event('change', { bubbles: true }));
        input.value = 'Markdown';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        // Matches `使用Markdown预览` and `使用**Markdown**预览`, excludes `MarkdownEditor`!
        const matches = preview.querySelectorAll('.search-highlight');
        expect(matches.length).toBe(2);
    });

    test('F-14 & F-15: Find normalizes collapsible SVG whitespace and indexes visible SVG <use> labels', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<svg width="300" height="80"><text x="8" y="40" style="white-space:normal">New   York</text><text x="8" y="65" xml:space="preserve">Keep   Spaces</text></svg>',
            { context: 'app', documentId: 'r46-f14', documentGeneration: 'g1' }
        );
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'New York';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(preview.querySelectorAll('.svg-search-highlight').length).toBe(1);

        input.value = 'Keep Spaces';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(preview.querySelectorAll('.svg-search-highlight').length).toBe(0);

        // F-15: Visible <use href="#ref"> instances match once per visible instance; unused <defs> stays 0
        await window.renderMarkdown(
            '<svg width="160" height="70"><defs><text id="ref" x="8" y="30">Berlin</text><text id="unused" x="8" y="50">Munich</text></defs><use href="#ref"/><use href="#ref"/></svg>',
            { context: 'app', documentId: 'r46-f15', documentGeneration: 'g2' }
        );
        window.showSearch!();
        const input2 = document.querySelector<HTMLInputElement>('#search-container input')!;
        input2.value = 'Berlin';
        input2.dispatchEvent(new Event('input', { bubbles: true }));
        expect(preview.querySelectorAll('use.svg-search-highlight').length).toBe(2);

        input2.value = 'Munich';
        input2.dispatchEvent(new Event('input', { bubbles: true }));
        expect(preview.querySelectorAll('.svg-search-highlight').length).toBe(0);
    });

    test('F-16: Reading restoration preserves authored ?v= query parameters on remote images while stripping local cache-bust ?v=', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '# Report\n\n![Report](https://example.org/chart.png?v=1)\n\n![Report](https://example.org/chart.png?v=2)\n\nEnd',
            { context: 'app', documentId: 'r46-f16', documentGeneration: 'g1' }
        );
        const blocks = Array.from(preview.children) as HTMLElement[];
        blocks.forEach((el, idx) => {
            el.getBoundingClientRect = () => ({
                top: idx * 100,
                bottom: (idx + 1) * 100,
                left: 0,
                right: 400,
                width: 400,
                height: 100,
                x: 0,
                y: idx * 100,
                toJSON: () => {},
            });
        });
        // Capture state focused on the second remote image (`?v=2`, index 2, top=200)
        const origElFromPoint = document.elementFromPoint;
        document.elementFromPoint = () => blocks[2];
        const captured = captureReadingState();
        document.elementFromPoint = origElFromPoint;

        // Re-render with a new `?v=0` image inserted above both
        await window.renderMarkdown(
            '# Report\n\n![Report](https://example.org/chart.png?v=0)\n\n![Report](https://example.org/chart.png?v=1)\n\n![Report](https://example.org/chart.png?v=2)\n\nEnd',
            { context: 'app', documentId: 'r46-f16', documentGeneration: 'g2' }
        );
        const newBlocks = Array.from(preview.children) as HTMLElement[];
        newBlocks.forEach((el, idx) => {
            el.getBoundingClientRect = () => ({
                top: idx * 100,
                bottom: (idx + 1) * 100,
                left: 0,
                right: 400,
                width: 400,
                height: 100,
                x: 0,
                y: idx * 100,
                toJSON: () => {},
            });
        });
        const scrollCalls: number[] = [];
        const origScrollBy = window.scrollBy;
        const origScrollTo = window.scrollTo;
        window.scrollBy = ((arg1: unknown, arg2?: unknown) => {
            if (typeof arg1 === 'object' && arg1 !== null && 'top' in arg1) {
                scrollCalls.push(Number((arg1 as { top: number }).top));
            } else if (typeof arg2 === 'number') {
                scrollCalls.push(arg2);
            }
        }) as typeof window.scrollBy;
        window.scrollTo = ((arg1: unknown, arg2?: unknown) => {
            if (typeof arg1 === 'object' && arg1 !== null && 'top' in arg1) {
                scrollCalls.push(Number((arg1 as { top: number }).top));
            } else if (typeof arg2 === 'number') {
                scrollCalls.push(arg2);
            }
        }) as typeof window.scrollTo;
        try {
            restoreReadingState(captured);
            // Must scroll +100px to land on `?v=2` (now at index 3, top=300), NOT 0px on `?v=1`!
            expect(scrollCalls).toContain(100);
        } finally {
            window.scrollBy = origScrollBy;
            window.scrollTo = origScrollTo;
        }
    });

    test('F-18: resetDocumentSurface clears pending zoom workflow status HUD and timer immediately', async () => {
        jest.useFakeTimers();
        await window.renderMarkdown('# Doc A', { context: 'quicklook', documentId: 'r46-f18-a', documentGeneration: 'g1' });
        window.setZoomLevel!(2);
        const hud = document.getElementById('zoom-feedback');
        expect(hud).not.toBeNull();
        expect(hud!.hidden).toBe(false);
        expect(hud!.textContent).toContain('200%');

        window.resetDocumentSurface!();
        expect(hud!.hidden).toBe(true);
        expect(hud!.textContent).toBe('');
    });

    test('F-19: real Help diagnostic test fails cleanly if showHelp is disabled (positive verification)', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const stop = installErrorFeedback(document.body, { requireOwned: true });
        try {
            await window.renderMarkdown('# Math\n\n$\\badcommand$', {
                context: 'app',
                documentId: 'r46-f19',
                documentGeneration: 'g1',
            });
            setFeedbackGeneration('g1');
            let details: HTMLDetailsElement | null = null;
            for (let i = 0; i < 20 && !details; i++) {
                await new Promise(r => setTimeout(r, 0));
                details = preview.querySelector<HTMLDetailsElement>('details.error-feedback-details');
            }
            expect(details).not.toBeNull();
            expect(window.showHelp!()).toBe(true);
            const overlay = document.querySelector<HTMLElement>('#help-overlay.help-overlay-visible');
            expect(overlay).not.toBeNull();
            expect(overlay!.contains(document.activeElement)).toBe(true);
            window.hideHelp!();
            expect(document.querySelector('#help-overlay.help-overlay-visible')).toBeNull();
        } finally {
            stop();
        }
    });
});
