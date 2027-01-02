/**
 * @jest-environment jsdom
 */
import { TextEncoder, TextDecoder } from 'util';

let vegaLoaderHook: ((actualFactory: (opts?: unknown) => unknown, opts?: unknown) => unknown) | null = null;

jest.mock('vega', () => {
    const actual = jest.requireActual('../node_modules/vega/build/vega.js') as Record<string, unknown> & {
        loader: (opts?: unknown) => unknown;
    };
    return {
        ...actual,
        loader: (opts?: unknown) => (vegaLoaderHook ? vegaLoaderHook(actual.loader, opts) : actual.loader(opts)),
    };
});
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
import {
    renderVegaDiagrams,
    refreshThemeDependentDiagrams,
    setVegaRenderTimeoutForTesting,
} from '../src/diagram-engines';
import {
    parseSVGLengthPx,
    resolveSVGExportDimensions,
    svgImageMetrics,
} from '../src/svg-image-layout';
import { BlockquoteCollapse, isAuthorHiddenQuoteElement } from '../src/blockquote-collapse';

function setupShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="blockquote-collapse-container"></div>
        </div>
        <div id="toc-sidebar"><ul id="toc-list"></ul></div>
        <div id="markdown-preview"></div>
        <div id="search-container" style="display:none"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
}

describe('Web renderer audit regressions (b0fdad59)', () => {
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
        vegaLoaderHook = null;
        setVegaRenderTimeoutForTesting(15000);
        setupShellDOM();
        window.resetDocumentSurface?.();
        setupShellDOM();
    });

    afterEach(() => {
        vegaLoaderHook = null;
        jest.restoreAllMocks();
        jest.useRealTimers();
        setVegaRenderTimeoutForTesting(15000);
        window.resetDocumentSurface?.();
    });

    test('F-01: Timed-out Vega background probe aborts its loader session and uses a fresh loader for initial render and theme refresh', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const spec = JSON.stringify({
            $schema: 'https://vega.github.io/schema/vega/v5.json',
            width: 120,
            height: 60,
            signals: [{ name: 'bg', value: 'white', update: "true ? '#111111' : '#ffffff'" }],
            background: { signal: 'bg' },
            data: [{ name: 'table', url: 'https://example.test/slow-probe-data.json' }],
            marks: [{
                type: 'text',
                from: { data: 'table' },
                encode: {
                    enter: {
                        text: { field: 'label' },
                        x: { value: 12 },
                        y: { value: 24 },
                    },
                },
            }],
        });

        const pre = document.createElement('pre');
        pre.className = 'hljs';
        const code = document.createElement('code');
        code.className = 'language-vega';
        code.textContent = spec;
        pre.appendChild(code);
        preview.appendChild(pre);

        let sessionCount = 0;
        let loadCallCount = 0;
        const probeSignals: Array<AbortSignal | undefined> = [];
        vegaLoaderHook = (actualFactory, opts) => {
            sessionCount += 1;
            const currentSession = sessionCount;
            const httpSignal = ((opts as { http?: { signal?: AbortSignal } } | undefined)?.http)?.signal;
            const base = actualFactory(opts) as {
                load: (uri: string, loadOpts?: unknown) => Promise<unknown>;
            };
            const stub = Object.create(base) as typeof base;
            stub.load = (uri: string): Promise<unknown> => {
                loadCallCount += 1;
                if (currentSession % 2 === 1) {
                    // Odd sessions are background probes that stall past the probe deadline.
                    probeSignals.push(httpSignal);
                    return new Promise<never>(() => {
                        // Intentionally never settles without abort.
                    });
                }
                // Even sessions are fresh post-timeout render sessions that settle immediately.
                expect(uri).toBe('https://example.test/slow-probe-data.json');
                return Promise.resolve(JSON.stringify([{ label: `rendered-session-${currentSession}` }]));
            };
            return stub;
        };

        // Pre-warm lazy jest.mock('vega') factory so cold 1.5MB VM evaluation is not billed to the tight test budget.
        await import('vega');

        // Initial render: probe stalls past its half-budget (~400ms), must abort probe loader and succeed on fresh session #2.
        await renderVegaDiagrams([preview], 'dark', () => true, () => {}, preview, false, undefined, {
            timeoutMs: 800,
        });
        expect(preview.querySelector('.vega-error')).toBeNull();
        expect(preview.querySelector('.vega-diagram svg text')?.textContent).toContain('rendered-session-2');
        expect(sessionCount).toBe(2);
        expect(loadCallCount).toBe(2);
        expect(probeSignals.length).toBe(1);
        expect(probeSignals[0]?.aborted).toBe(true);

        // Theme refresh: probe stalls past its half-budget (~400ms) on session #3, must abort and succeed on fresh session #4.
        setVegaRenderTimeoutForTesting(800);
        const refreshStatus = await refreshThemeDependentDiagrams(preview, 'light', () => true, () => {});
        expect(refreshStatus).toBe('committed');
        expect(preview.querySelector('.vega-error')).toBeNull();
        expect(preview.querySelector('.vega-diagram svg text')?.textContent).toContain('rendered-session-4');
        expect(sessionCount).toBe(4);
        expect(loadCallCount).toBe(4);
        expect(probeSignals.length).toBe(2);
        expect(probeSignals[1]?.aborted).toBe(true);
    });

    test('F-02: CSS q lengths convert accurately across SVG export sizing, SVG image metrics, and Graphviz data-URI images', async () => {
        // Exact CSS Values & Units: 1q = 1/40 cm = 96 / 101.6 px
        expect(parseSVGLengthPx('1q')).toBeCloseTo(96 / 101.6, 6);
        expect(parseSVGLengthPx('4q')).toBeCloseTo(96 / 25.4, 6);
        expect(parseSVGLengthPx('40q')).toBeCloseTo(96 / 2.54, 6);
        expect(parseSVGLengthPx('101.6q')).toBeCloseTo(96, 6);
        expect(parseSVGLengthPx('2.032e2q')).toBeCloseTo(192, 6);
        expect(parseSVGLengthPx('0q')).toBeUndefined();
        expect(parseSVGLengthPx('-10q')).toBeUndefined();

        const styledSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        styledSvg.setAttribute('viewBox', '0 0 10 10');
        styledSvg.setAttribute('style', 'width: 203.2q; height: 101.6q');
        const styledDims = resolveSVGExportDimensions(styledSvg);
        expect(styledDims).not.toBeNull();
        expect(styledDims!.width).toBeCloseTo(192, 3);
        expect(styledDims!.height).toBeCloseTo(96, 3);

        const attrSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        attrSvg.setAttribute('viewBox', '0 0 10 10');
        attrSvg.setAttribute('width', '101.6q');
        attrSvg.setAttribute('height', '50.8q');
        const attrDims = resolveSVGExportDimensions(attrSvg);
        expect(attrDims).not.toBeNull();
        expect(attrDims!.width).toBeCloseTo(96, 3);
        expect(attrDims!.height).toBeCloseTo(48, 3);

        const qSvgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" width="203.2q" height="101.6q"><rect width="100%" height="100%" fill="#2563eb"/></svg>';
        const inSvgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" width="2in" height="1in"><rect width="100%" height="100%" fill="#2563eb"/></svg>';
        const qSvgDataUri = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(qSvgMarkup)}`;
        const inSvgDataUri = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(inSvgMarkup)}`;
        const metrics = svgImageMetrics(qSvgDataUri);
        expect(metrics).toBeDefined();
        expect(metrics!.width).toBeCloseTo(192, 3);

        // Graphviz data-URI SVG image using q units must match equivalent 2in x 1in geometry, NOT fall back to 48x48px.
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '```dot',
            'digraph { Q [image="badge-q.svg", label="", shape=none]; I [image="badge-in.svg", label="", shape=none]; Q -> I; }',
            '```',
        ].join('\n');
        await window.renderMarkdown(md, {
            context: 'app',
            baseUrl: '/tmp/docs',
            imageData: {
                'badge-q.svg': qSvgDataUri,
                'badge-in.svg': inSvgDataUri,
            },
            documentId: 'r49-f02-gv',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const imgs = Array.from(preview.querySelectorAll('.graphviz-diagram svg image'));
        expect(imgs.length).toBe(2);
        const qImg = imgs.find(el => (el.getAttribute('href') || el.getAttributeNS('http://www.w3.org/1999/xlink', 'href')) === qSvgDataUri);
        const inImg = imgs.find(el => (el.getAttribute('href') || el.getAttributeNS('http://www.w3.org/1999/xlink', 'href')) === inSvgDataUri);
        expect(qImg).toBeDefined();
        expect(inImg).toBeDefined();
        expect(qImg!.getAttribute('width')).toBe(inImg!.getAttribute('width'));
        expect(qImg!.getAttribute('height')).toBe(inImg!.getAttribute('height'));
        const wPx = parseSVGLengthPx(qImg!.getAttribute('width'));
        const hPx = parseSVGLengthPx(qImg!.getAttribute('height'));
        expect(wPx).toBeDefined();
        expect(hPx).toBeDefined();
        expect(wPx!).toBeGreaterThan(hPx! * 1.8);
    });

    test('F-03: Blockquote collapse honors stylesheet-computed display and visibility rules and visibility:visible overrides', () => {
        const style = document.createElement('style');
        style.textContent = `
            .sheet-display-none { display: none; }
            .sheet-vis-hidden { visibility: hidden; }
            .sheet-vis-visible { visibility: visible; }
        `;
        document.head.appendChild(style);

        const controls = document.getElementById('blockquote-collapse-container')!;
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `
            <blockquote id="q-display-none" class="sheet-display-none"><p>Hidden by stylesheet display</p></blockquote>
            <div class="sheet-display-none">
                <blockquote id="q-ancestor-display-none"><p>Hidden by stylesheet ancestor display</p></blockquote>
            </div>
            <div class="sheet-vis-hidden">
                <blockquote id="q-vis-hidden"><p>Hidden by inherited visibility</p></blockquote>
                <blockquote id="q-vis-override" class="sheet-vis-visible"><p>Explicitly visible override</p></blockquote>
            </div>
        `;

        const qDisplayNone = document.getElementById('q-display-none')!;
        const qAncestorDisplayNone = document.getElementById('q-ancestor-display-none')!;
        const qVisHidden = document.getElementById('q-vis-hidden')!;
        const qVisOverride = document.getElementById('q-vis-override')!;

        expect(isAuthorHiddenQuoteElement(qDisplayNone, preview)).toBe(true);
        expect(isAuthorHiddenQuoteElement(qAncestorDisplayNone, preview)).toBe(true);
        expect(isAuthorHiddenQuoteElement(qVisHidden, preview)).toBe(true);
        expect(isAuthorHiddenQuoteElement(qVisOverride, preview)).toBe(false);

        const controller = new BlockquoteCollapse('blockquote-collapse-container', 'markdown-preview');
        try {
            controller.setInitialState(true);
            // Only the visible override quote should be collapsed with a placeholder.
            expect(controls.hidden).toBe(false);
            expect(qDisplayNone.hasAttribute('data-flux-collapsed')).toBe(false);
            expect(qAncestorDisplayNone.hasAttribute('data-flux-collapsed')).toBe(false);
            expect(qVisHidden.hasAttribute('data-flux-collapsed')).toBe(false);
            expect(qVisOverride.getAttribute('data-flux-collapsed')).toBe('true');
            expect(preview.querySelectorAll('.blockquote-placeholder').length).toBe(1);

            // Incremental Follow-style addition of another stylesheet-hidden quote must NOT collapse it.
            const appendedHidden = document.createElement('blockquote');
            appendedHidden.className = 'sheet-display-none';
            appendedHidden.innerHTML = '<p>Appended stylesheet hidden</p>';
            preview.appendChild(appendedHidden);
            controller.syncIncremental(true);
            expect(appendedHidden.hasAttribute('data-flux-collapsed')).toBe(false);
            expect(preview.querySelectorAll('.blockquote-placeholder').length).toBe(1);

            // When all quotes are stylesheet-hidden, the toggle container stays hidden and no placeholder exists.
            qVisOverride.remove();
            controller.setInitialState(true);
            expect(controls.hidden).toBe(true);
            expect(preview.querySelectorAll('.blockquote-placeholder').length).toBe(0);
        } finally {
            controller.dispose();
        }
    });
});
