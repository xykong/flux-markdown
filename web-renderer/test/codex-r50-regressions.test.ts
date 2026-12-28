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

import '../src/index';
import {
    renderVegaDiagrams,
    refreshThemeDependentDiagrams,
    setVegaRenderTimeoutForTesting,
} from '../src/diagram-engines';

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

describe('Web renderer audit regressions (17e049c1)', () => {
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

    test('F-01: Rejected Vega background-probe load is evicted so final render and theme refresh retry cleanly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const spec = JSON.stringify({
            $schema: 'https://vega.github.io/schema/vega/v5.json',
            width: 140,
            height: 60,
            signals: [{ name: 'bg', value: 'white', update: "true ? '#111111' : '#ffffff'" }],
            background: { signal: 'bg' },
            data: [{ name: 'table', url: 'https://example.test/transient-probe-data.json' }],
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

        let loadAttempts = 0;
        vegaLoaderHook = (actualFactory, opts) => {
            const base = actualFactory(opts) as {
                load: (uri: string, loadOpts?: unknown) => Promise<unknown>;
            };
            const stub = Object.create(base) as typeof base;
            stub.load = (uri: string): Promise<unknown> => {
                expect(uri).toBe('https://example.test/transient-probe-data.json');
                loadAttempts += 1;
                // Odd attempts are speculative background probes that transiently fail;
                // even attempts are the final SVG render that must NOT receive the cached rejection.
                if (loadAttempts % 2 === 1) {
                    return Promise.reject(new Error(`transient probe failure #${loadAttempts}`));
                }
                return Promise.resolve(JSON.stringify([{ label: `recovered-attempt-${loadAttempts}` }]));
            };
            return stub;
        };

        await renderVegaDiagrams([preview], 'dark', () => true, () => {}, preview, false);
        expect(preview.querySelector('.vega-error')).toBeNull();
        expect(preview.querySelector('.vega-diagram svg text')?.textContent).toContain('recovered-attempt-2');
        expect(loadAttempts).toBe(2);

        const refreshStatus = await refreshThemeDependentDiagrams(preview, 'light', () => true, () => {});
        expect(refreshStatus).toBe('committed');
        expect(preview.querySelector('.vega-error')).toBeNull();
        expect(preview.querySelector('.vega-diagram svg text')?.textContent).toContain('recovered-attempt-4');
        expect(loadAttempts).toBe(4);
    });
});
