/**
 * @jest-environment jsdom
 *
 * W15-01 real-engine verification: runs the ACTUAL pinned Mermaid 11.17.2 library (via ESM
 * `mermaid.core.mjs` with jsdom) and feeds its real SVGs directly through production
 * `renderMermaidDiagrams` and `refreshThemeDependentDiagrams` on:
 *  1) an over-50,000-character 115-node chart (initial render AND dark theme refresh),
 *  2) an over-limit chart with a comment mentioning the warning text (must still fail),
 *  3) a small comment-heavy control (must render two real nodes cleanly), and
 *  4) an intentionally authored single-node flowchart with the warning text (must NOT be flagged).
 */
import path from 'path';
import { execFileSync } from 'child_process';
import { TextEncoder, TextDecoder } from 'util';

const realMermaidOutputByKey = new Map<string, string>();
const deliveredMermaidCalls: Array<{ id: string; code: string; svg: string }> = [];
const unexpectedMermaidCalls: Array<{ id: string; code: string }> = [];

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn(async (id: string, code: string) => {
            const key = `${id}\0${code}`;
            const svg = realMermaidOutputByKey.get(key);
            if (!svg) {
                unexpectedMermaidCalls.push({ id, code });
                throw new Error(`Unexpected Mermaid call without real pinned render: ${id} (len=${code.length})`);
            }
            deliveredMermaidCalls.push({ id, code, svg });
            return { svg };
        }),
    },
}));

import { renderMermaidDiagrams, refreshThemeDependentDiagrams } from '../src/diagram-engines';

function assertMermaidFixtureDeliveries(
    expected: ReadonlyArray<{ id: string; code: string; expectedSvg: string }>
): void {
    if (unexpectedMermaidCalls.length > 0) {
        const details = unexpectedMermaidCalls.map(c => `${c.id}(len=${c.code.length})`).join(', ');
        throw new Error(`Mermaid mock received unexpected lookup misses: ${details}`);
    }
    if (deliveredMermaidCalls.length !== expected.length) {
        throw new Error(`Expected ${expected.length} delivered Mermaid fixture call(s), observed ${deliveredMermaidCalls.length}`);
    }
    for (let i = 0; i < expected.length; i++) {
        const got = deliveredMermaidCalls[i];
        const want = expected[i];
        if (got.id !== want.id || got.code !== want.code || got.svg !== want.expectedSvg) {
            throw new Error(`Delivered Mermaid call #${i} mismatch: got id=${got.id} len=${got.code.length}, expected id=${want.id} len=${want.code.length}`);
        }
    }
}

function renderWithRealMermaid11(cases: Array<{ id: string; code: string; theme: 'default' | 'dark' }>): string[] {
    const rootDir = path.resolve(__dirname, '..');
    const script = `
        import fs from 'node:fs';
        import { JSDOM } from 'jsdom';
        const dom = new JSDOM('<!doctype html><html><body><div id="markdown-preview"></div></body></html>', { url: 'http://localhost/' });
        globalThis.window = dom.window;
        globalThis.document = dom.window.document;
        globalThis.DOMParser = dom.window.DOMParser;
        globalThis.Element = dom.window.Element;
        globalThis.SVGElement = dom.window.SVGElement;
        globalThis.Node = dom.window.Node;
        globalThis.CSSStyleSheet = class { cssRules = []; insertRule(r) { this.cssRules.push({ cssText: r }); return this.cssRules.length - 1; } replaceSync() {} };
        dom.window.CSSStyleSheet = globalThis.CSSStyleSheet;
        dom.window.SVGElement.prototype.getBBox = () => ({ x: 0, y: 0, width: 120, height: 24 });
        dom.window.SVGElement.prototype.getComputedTextLength = () => 80;
        const mermaid = (await import('./node_modules/mermaid/dist/mermaid.core.mjs')).default;
        const inputs = JSON.parse(fs.readFileSync(0, 'utf8'));
        const outputs = [];
        for (const item of inputs) {
            mermaid.initialize({ startOnLoad: false, theme: item.theme, suppressErrorRendering: true, maxTextSize: 50000 });
            const { svg } = await mermaid.render(item.id, item.code);
            outputs.push(svg);
        }
        process.stdout.write(JSON.stringify(outputs));
    `;
    const stdout = execFileSync(process.execPath, ['--input-type=module', '-e', script], {
        cwd: rootDir,
        encoding: 'utf8',
        input: JSON.stringify(cases),
        timeout: 30_000,
    });
    return JSON.parse(stdout) as string[];
}

describe('W15-01: Pinned Mermaid 11.17.2 real-engine size-limit detection', () => {
    beforeAll(() => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
    });

    beforeEach(() => {
        realMermaidOutputByKey.clear();
        deliveredMermaidCalls.length = 0;
        unexpectedMermaidCalls.length = 0;
    });

    test('detects pinned Mermaid 11 fallback on over-limit chart, commented over-limit chart, and theme refresh while preserving controls', async () => {
        const weatherLines = ['flowchart TB'];
        for (let i = 0; i < 115; i++) {
            weatherLines.push(`  S${i}["Weather station sensor telemetry stream ${i} ${'data_'.repeat(85)}"] --> S${i + 1}`);
        }
        const overLimitCode = weatherLines.join('\n');
        expect(overLimitCode.length).toBeGreaterThan(50000);
        const commentOverLimit = `%% Maximum text size in diagram exceeded\n${overLimitCode}`;
        const smallCommentControl = `flowchart TB\n%% ${'comment '.repeat(500)}\n  Alpha[First] --> Beta[Second]`;
        const authoredControl = 'graph TB\na[Maximum text size in diagram exceeded]\nstyle a fill:#faa';
        const overLimitWithPhrase = `graph TB\n  A["Maximum text size in diagram exceeded"]-->B\n  B[${'d'.repeat(50030)}]`;

        const realCases: Array<{ id: string; code: string; theme: 'default' | 'dark' }> = [
            { id: 'mermaid-1-0-svg', code: overLimitCode, theme: 'default' },
            { id: 'mermaid-2-0-svg', code: commentOverLimit, theme: 'default' },
            { id: 'mermaid-3-0-svg', code: smallCommentControl, theme: 'default' },
            { id: 'mermaid-theme-1', code: smallCommentControl, theme: 'dark' },
            { id: 'mermaid-4-0-svg', code: authoredControl, theme: 'default' },
            { id: 'mermaid-theme-2', code: overLimitCode, theme: 'dark' },
            { id: 'mermaid-5-0-svg', code: overLimitWithPhrase, theme: 'default' },
            { id: 'mermaid-theme-3', code: overLimitWithPhrase, theme: 'dark' },
        ];
        const realSvgs = renderWithRealMermaid11(realCases);
        realCases.forEach((c, idx) => {
            realMermaidOutputByKey.set(`${c.id}\0${c.code}`, realSvgs[idx]);
        });

        // Verify pinned Mermaid 11 actually emitted prefixed fallback IDs (`<svgId>-flowchart-a-0`).
        expect(realSvgs[0]).toContain('mermaid-1-0-svg-flowchart-a-0');
        expect(realSvgs[5]).toContain('mermaid-theme-2-flowchart-a-0');
        expect(realSvgs[7]).toContain('mermaid-theme-3-flowchart-a-0');

        const makeHost = (id: string, code: string) => {
            const root = document.createElement('div');
            root.id = 'markdown-preview';
            const div = document.createElement('div');
            div.id = id;
            div.className = 'mermaid';
            div.textContent = code;
            root.appendChild(div);
            document.body.replaceChildren(root);
            return { root, div };
        };

        // 1) Initial over-limit chart caught as .mermaid-size-limit-error
        const h1 = makeHost('mermaid-1-0', overLimitCode);
        await renderMermaidDiagrams([h1.root], h1.root, 'default', false, () => true, () => {});
        expect(h1.div.querySelector('.mermaid-size-limit-error')).not.toBeNull();
        expect(h1.div.querySelector('svg')).toBeNull();

        // 2) Commented over-limit chart STILL caught
        const h2 = makeHost('mermaid-2-0', commentOverLimit);
        await renderMermaidDiagrams([h2.root], h2.root, 'default', false, () => true, () => {});
        expect(h2.div.querySelector('.mermaid-size-limit-error')).not.toBeNull();

        // 3) Small comment-heavy control renders 2 real nodes and succeeds dark theme refresh
        const h3 = makeHost('mermaid-3-0', smallCommentControl);
        await renderMermaidDiagrams([h3.root], h3.root, 'default', false, () => true, () => {});
        expect(h3.div.querySelector('.mermaid-size-limit-error')).toBeNull();
        expect(h3.div.querySelectorAll('svg .node').length).toBe(2);
        const themeOk = await refreshThemeDependentDiagrams(h3.root, 'dark', () => true, () => {});
        expect(themeOk).toBe('committed');
        expect(h3.div.querySelectorAll('svg .node').length).toBe(2);

        // 4) Intentionally authored single-node flowchart with warning text is NOT misclassified
        const h4 = makeHost('mermaid-4-0', authoredControl);
        await renderMermaidDiagrams([h4.root], h4.root, 'default', false, () => true, () => {});
        expect(h4.div.querySelector('.mermaid-size-limit-error')).toBeNull();
        expect(h4.div.querySelector('svg .node')?.textContent).toContain('Maximum text size in diagram exceeded');

        // 5) Dark theme refresh on an over-limit stored source returns 'failed' (never commits fallback)
        document.body.replaceChildren(h3.root);
        const { rememberDiagramSource } = await import('../src/diagram-source-store');
        rememberDiagramSource(h3.div, 'mermaid', overLimitCode);
        const themeFail = await refreshThemeDependentDiagrams(h3.root, 'dark', () => true, () => {});
        expect(themeFail).toBe('failed');
        expect(h3.div.querySelector('.diagram-theme-error')).not.toBeNull();

        // 6) W18-08: Over-limit chart whose real node label contains the sentinel phrase STILL
        // fails as a size-limit error on BOTH initial render AND dark-theme refresh.
        const h5 = makeHost('mermaid-5-0', overLimitWithPhrase);
        await renderMermaidDiagrams([h5.root], h5.root, 'default', false, () => true, () => {});
        expect(h5.div.querySelector('.mermaid-size-limit-error')).not.toBeNull();
        expect(h5.div.querySelector('svg')).toBeNull();

        const h6 = makeHost('mermaid-3-0', smallCommentControl);
        await renderMermaidDiagrams([h6.root], h6.root, 'default', false, () => true, () => {});
        rememberDiagramSource(h6.div, 'mermaid', overLimitWithPhrase);
        const themeFailPhrase = await refreshThemeDependentDiagrams(h6.root, 'dark', () => true, () => {});
        expect(themeFailPhrase).toBe('failed');
        expect(h6.div.querySelector('.diagram-theme-error')).not.toBeNull();

        // W28-16: Verify outside production catches that every exact ID, full source, and pinned
        // SVG — including both oversized theme refreshes — was actually delivered with zero misses.
        assertMermaidFixtureDeliveries([
            { id: 'mermaid-1-0-svg', code: overLimitCode, expectedSvg: realSvgs[0] },
            { id: 'mermaid-2-0-svg', code: commentOverLimit, expectedSvg: realSvgs[1] },
            { id: 'mermaid-3-0-svg', code: smallCommentControl, expectedSvg: realSvgs[2] },
            { id: 'mermaid-theme-1', code: smallCommentControl, expectedSvg: realSvgs[3] },
            { id: 'mermaid-4-0-svg', code: authoredControl, expectedSvg: realSvgs[4] },
            { id: 'mermaid-theme-2', code: overLimitCode, expectedSvg: realSvgs[5] },
            { id: 'mermaid-5-0-svg', code: overLimitWithPhrase, expectedSvg: realSvgs[6] },
            { id: 'mermaid-3-0-svg', code: smallCommentControl, expectedSvg: realSvgs[2] },
            { id: 'mermaid-theme-3', code: overLimitWithPhrase, expectedSvg: realSvgs[7] },
        ]);

        // Negative control (W28-16): deliberately omitting a theme entry MUST cause delivery
        // verification to fail even though refreshThemeDependentDiagrams still returns 'failed'.
        deliveredMermaidCalls.length = 0;
        unexpectedMermaidCalls.length = 0;
        const hMissing = makeHost('mermaid-3-0', smallCommentControl);
        await renderMermaidDiagrams([hMissing.root], hMissing.root, 'default', false, () => true, () => {});
        rememberDiagramSource(hMissing.div, 'mermaid', overLimitCode);
        const missingKey = `mermaid-theme-4\0${overLimitCode}`;
        expect(realMermaidOutputByKey.has(missingKey)).toBe(false);
        const themeMissResult = await refreshThemeDependentDiagrams(hMissing.root, 'dark', () => true, () => {});
        expect(themeMissResult).toBe('failed');
        expect(() => assertMermaidFixtureDeliveries([
            { id: 'mermaid-3-0-svg', code: smallCommentControl, expectedSvg: realSvgs[2] },
            { id: 'mermaid-theme-4', code: overLimitCode, expectedSvg: realSvgs[5] },
        ])).toThrow(/unexpected lookup misses: mermaid-theme-4/i);

        // Positive restoration control (W28-16): supplying the theme entry makes delivery succeed.
        deliveredMermaidCalls.length = 0;
        unexpectedMermaidCalls.length = 0;
        realMermaidOutputByKey.set(`mermaid-theme-5\0${overLimitCode}`, realSvgs[5]);
        const hRestored = makeHost('mermaid-3-0', smallCommentControl);
        await renderMermaidDiagrams([hRestored.root], hRestored.root, 'default', false, () => true, () => {});
        rememberDiagramSource(hRestored.div, 'mermaid', overLimitCode);
        const themeRestoredResult = await refreshThemeDependentDiagrams(hRestored.root, 'dark', () => true, () => {});
        expect(themeRestoredResult).toBe('failed');
        expect(() => assertMermaidFixtureDeliveries([
            { id: 'mermaid-3-0-svg', code: smallCommentControl, expectedSvg: realSvgs[2] },
            { id: 'mermaid-theme-5', code: overLimitCode, expectedSvg: realSvgs[5] },
        ])).not.toThrow();
    }, 30_000);
});
