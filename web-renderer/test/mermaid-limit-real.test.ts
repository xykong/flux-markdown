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

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn(async (id: string, code: string) => {
            const key = `${id}::${code.length}::${code.slice(0, 64)}`;
            const svg = realMermaidOutputByKey.get(key);
            if (!svg) {
                throw new Error(`Unexpected Mermaid call without real pinned render: ${key}`);
            }
            return { svg };
        }),
    },
}));

import { renderMermaidDiagrams, refreshThemeDependentDiagrams } from '../src/diagram-engines';

function renderWithRealMermaid11(cases: Array<{ id: string; code: string; theme: 'default' | 'dark' }>): string[] {
    const rootDir = path.resolve(__dirname, '..');
    const script = `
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
        const inputs = JSON.parse(process.argv[1]);
        const outputs = [];
        for (const item of inputs) {
            mermaid.initialize({ startOnLoad: false, theme: item.theme, suppressErrorRendering: true, maxTextSize: 50000 });
            const { svg } = await mermaid.render(item.id, item.code);
            outputs.push(svg);
        }
        process.stdout.write(JSON.stringify(outputs));
    `;
    const stdout = execFileSync(process.execPath, ['--input-type=module', '-e', script, JSON.stringify(cases)], {
        cwd: rootDir,
        encoding: 'utf8',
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
            realMermaidOutputByKey.set(`${c.id}::${c.code.length}::${c.code.slice(0, 64)}`, realSvgs[idx]);
        });

        // Verify pinned Mermaid 11 actually emitted prefixed fallback IDs (`<svgId>-flowchart-a-0`).
        expect(realSvgs[0]).toContain('mermaid-1-0-svg-flowchart-a-0');
        expect(realSvgs[5]).toContain('mermaid-theme-2-flowchart-a-0');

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
    }, 30_000);
});
