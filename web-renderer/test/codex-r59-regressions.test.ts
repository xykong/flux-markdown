/**
 * Regression suite for all 16 web-renderer findings from the dcc3cb04 blind audit (R59 W-F01..W-F16).
 */
const mockMermaidInitialize = jest.fn();
const mockMermaidRender = jest.fn();

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: (...args: unknown[]) => mockMermaidInitialize(...args),
        render: (...args: unknown[]) => mockMermaidRender(...args),
    },
}));

import {
    setMathModuleLoaderForTesting,
    setMathStageTimeoutForTesting,
} from '../src/index';
import {
    setMermaidRenderTimeoutForTesting,
    resetGraphvizWorkerForTesting,
} from '../src/diagram-engines';
import {
    setGraphvizWorkerImporterForTesting,
    resetGraphvizWorkerFactoryForTesting,
    type GraphvizWorkerLike,
} from '../src/graphviz-worker-factory';
import { SearchEngine } from '../src/search';
import { findElementByAnchorInRoot, createUnambiguousAnchorResolver } from '../src/anchor-navigation';
import { renderTypstBlock } from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { installLinkStatusBar, hideLinkStatusBar } from '../src/link-status-bar';
import { rendererLabelsForLanguage, type SupportedLanguage } from '../src/renderer-strings';

describe('Round 59 web-renderer regressions (W-F01..W-F16)', () => {
    beforeEach(() => {
        jest.clearAllMocks();
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-theme');
        window.__fluxLang = 'en';
        document.body.innerHTML = '<div id="markdown-preview"></div><div id="link-status-bar"></div>';
        setMathModuleLoaderForTesting(null);
        setMathStageTimeoutForTesting(null);
        setMermaidRenderTimeoutForTesting(15000);
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        mockMermaidRender.mockResolvedValue({ svg: '<svg viewBox="0 0 10 10"><text>ok</text></svg>' });
        window.resetDocumentSurface?.();
    });

    afterEach(() => {
        setMathModuleLoaderForTesting(null);
        setMathStageTimeoutForTesting(null);
        setMermaidRenderTimeoutForTesting(15000);
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        hideLinkStatusBar();
        window.getSelection()?.removeAllRanges();
        window.resetDocumentSurface?.();
    });

    test('W-F01: repeated ASCII and Unicode headings allocate Unicode aliases in O(n) lookups', async () => {
        const count = 400;
        const markdown = '## Notes\n\n'.repeat(count) + '## Café\n\n'.repeat(count);
        const origHas = Set.prototype.has;
        let unicodeProbeCount = 0;
        Set.prototype.has = function (this: Set<unknown>, value: unknown) {
            if (typeof value === 'string' && (value.startsWith('notes') || value.startsWith('café'))) {
                unicodeProbeCount++;
            }
            return origHas.call(this, value);
        };
        try {
            await window.renderMarkdown(markdown, { theme: 'light', progressive: false });
        } finally {
            Set.prototype.has = origHas;
        }
        // Quadratic probing on 400+400 duplicates would exceed 160,000 lookups; O(n) stays well under 8,000.
        expect(unicodeProbeCount).toBeLessThan(8000);
        const preview = document.getElementById('markdown-preview')!;
        const headings = Array.from(preview.querySelectorAll('h2'));
        expect(headings).toHaveLength(count * 2);
        expect(headings[0].id).toBe('notes');
        expect(headings[1].id).toBe('notes-1');
        expect(headings[count].getAttribute('data-heading-unicode-slug')).toBe('café');
        expect(headings[count + 1].getAttribute('data-heading-unicode-slug')).toBe('café-1');
    });

    test('W-F02: prepareExport scans failed images once in O(n) instead of O(n^2)', async () => {
        const n = 48;
        const md = Array.from({ length: n }, (_, i) => `![Photo ${i}](not-found-${i}.png)`).join('\n\n');
        await window.renderMarkdown(md, { theme: 'light', baseUrl: '/tmp/docs', progressive: false });
        const preview = document.getElementById('markdown-preview')!;
        const imgs = Array.from(preview.querySelectorAll('img'));
        expect(imgs).toHaveLength(n);
        for (const img of imgs) {
            img.dispatchEvent(new Event('error'));
        }

        let failedSelectorQueries = 0;
        const origQSA = preview.querySelectorAll.bind(preview);
        const spy = jest.spyOn(preview, 'querySelectorAll').mockImplementation(((selector: string) => {
            if (selector.includes('image-load-failed')) failedSelectorQueries++;
            return origQSA(selector);
        }) as typeof preview.querySelectorAll);
        try {
            const res = await window.prepareExport!();
            expect(res.status).toBe('image');
            if (res.status === 'image') {
                expect(res.imageCategory).toBe('local');
            }
        } finally {
            spy.mockRestore();
        }
        // Single pass instead of 48 repeated full-DOM scans.
        expect(failedSelectorQueries).toBeLessThanOrEqual(2);
    });

    test('W-F03, W-F11, W-F12, W-F13: SVG <use> search uses O(1) outer-SVG map, respects nested viewports, hidden defs, and reused groups', () => {
        const preview = document.getElementById('markdown-preview')!;

        // W-F03: 512 defs + 512 <use> enumerates `[id]` ONCE per outer SVG instead of 512 times.
        const defs = Array.from({ length: 512 }, (_, i) => `<path id="g${i}" d="M0,0h2v1Z"/>`).join('');
        const uses = Array.from({ length: 512 }, (_, i) => `<use href="#g${i}" x="${i * 2}"/>`).join('');
        preview.innerHTML = `<svg id="glyph-svg"><defs>${defs}</defs>${uses}</svg>`;
        const glyphSvg = preview.querySelector('#glyph-svg')!;
        const origSvgQSA = glyphSvg.querySelectorAll.bind(glyphSvg);
        let idQueryCount = 0;
        const qsaSpy = jest.spyOn(glyphSvg, 'querySelectorAll').mockImplementation(((sel: string) => {
            if (sel === '[id]') idQueryCount++;
            return origSvgQSA(sel);
        }) as typeof glyphSvg.querySelectorAll);
        const engine = new SearchEngine();
        try {
            expect(engine.search('x', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        } finally {
            qsaSpy.mockRestore();
        }
        expect(idQueryCount).toBe(1);

        // W-F11: Nested <svg> <use> resolves definitions in outer SVG, without leaking across separate SVGs.
        preview.innerHTML = `
            <svg><defs><text id="label">Berlin</text></defs><svg x="2"><use y="20" href="#label"/></svg></svg>
            <svg><use y="20" href="#label"/></svg>
        `;
        expect(engine.search('Berlin', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);

        // W-F12: Hidden referenced <text> / <g> in <defs> is NOT counted, while visibility:visible child override IS counted.
        preview.innerHTML = `
            <svg>
                <defs>
                    <text id="hidden-text" style="display:none">Berlin</text>
                    <g id="hidden-group" style="display:none"><text>Berlin</text></g>
                    <g id="vis-hidden-group" style="visibility:hidden"><text>Berlin</text></g>
                    <g id="vis-override-group" style="visibility:hidden"><text style="visibility:visible">Munich</text></g>
                </defs>
                <use href="#hidden-text" y="20"/>
                <use href="#hidden-group" y="40"/>
                <use href="#vis-hidden-group" y="60"/>
                <use href="#vis-override-group" y="80"/>
            </svg>
        `;
        expect(engine.search('Berlin', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        expect(engine.search('Munich', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);

        // W-F13: Reused <g id="pair"> counts BOTH sibling <use> instances AND handles cycles safely.
        preview.innerHTML = `
            <svg>
                <defs>
                    <g id="pair"><use href="#lbl" y="20"/><use href="#lbl" y="60"/></g>
                    <text id="lbl">Vienna</text>
                    <g id="cycA"><use href="#cycB"/></g>
                    <g id="cycB"><use href="#cycA"/></g>
                </defs>
                <use href="#pair"/>
                <use href="#cycA"/>
            </svg>
        `;
        expect(engine.search('Vienna', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(2);
    });

    test('W-F04: theme failure does not survive resetDocumentSurface or contaminate subsequent renderSource', async () => {
        let resolveFirst!: (val: { svg: string }) => void;
        mockMermaidRender
            .mockImplementationOnce(() => new Promise(res => { resolveFirst = res; }))
            .mockRejectedValueOnce(new Error('Theme refresh failed'));

        const firstRender = window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            theme: 'light',
            documentGeneration: 'doc-A',
            renderVersion: 23,
            progressive: false,
        });
        await new Promise(r => setTimeout(r, 20));
        window.updateTheme!('dark');
        resolveFirst({ svg: '<svg viewBox="0 0 10 10"><text>first</text></svg>' });
        await firstRender;

        expect(window.lastRenderStatus!().status).toBe('failed');
        expect(window.lastRenderStatus!().themeError).toBe(true);

        // Case 1: resetDocumentSurface + updateTheme must NOT promote an empty reset surface to completed!
        window.resetDocumentSurface!();
        window.updateTheme!('light');
        const statusAfterReset = window.lastRenderStatus!();
        expect(statusAfterReset.status).toBe('invalidated');
        expect(statusAfterReset.themeError).toBe(false);
        expect(statusAfterReset.documentGeneration).toBeUndefined();
        await expect(window.waitForRenderComplete!()).rejects.toThrow();

        // Case 2: Failing theme render A -> direct switch to Source B must clear themeError and pass waitForRenderComplete.
        mockMermaidRender
            .mockImplementationOnce(() => new Promise(res => { resolveFirst = res; }))
            .mockRejectedValueOnce(new Error('Theme refresh failed again'));
        const secondRender = window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            theme: 'light',
            documentGeneration: 'doc-A2',
            renderVersion: 24,
            progressive: false,
        });
        await new Promise(r => setTimeout(r, 20));
        window.updateTheme!('dark');
        resolveFirst({ svg: '<svg viewBox="0 0 10 10"><text>second</text></svg>' });
        await secondRender;
        expect(window.lastRenderStatus!().themeError).toBe(true);

        await window.renderSource!('# Source B\n', 'dark', undefined, { documentGeneration: 'doc-B', renderVersion: 25 });
        expect(window.lastRenderStatus!().status).toBe('completed');
        expect(window.lastRenderStatus!().themeError).toBe(false);
        await expect(window.waitForRenderComplete!()).resolves.toBeUndefined();
    });

    test('W-F05: time spent holding a Quick Look selection does not consume the next Mermaid diagram budget', async () => {
        setMermaidRenderTimeoutForTesting(120);
        let callCount = 0;
        mockMermaidRender.mockImplementation(async () => {
            callCount++;
            if (callCount === 1) {
                const host = document.querySelector('#markdown-preview .mermaid');
                if (host && host.firstChild) {
                    const range = document.createRange();
                    range.selectNodeContents(host);
                    const sel = window.getSelection()!;
                    sel.removeAllRanges();
                    sel.addRange(range);
                    setTimeout(() => {
                        window.getSelection()?.removeAllRanges();
                        document.dispatchEvent(new Event('selectionchange'));
                    }, 200);
                }
            }
            return { svg: `<svg viewBox="0 0 10 10"><text>chart-${callCount}</text></svg>` };
        });

        await window.renderMarkdown(
            '```mermaid\ngraph TD\nA-->B\n```\n\n```mermaid\ngraph TD\nC-->D\n```',
            { theme: 'light', context: 'quicklook', progressive: false }
        );
        expect(callCount).toBe(2);
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.mermaid-error')).toBeNull();
        expect(preview.querySelectorAll('.mermaid svg')).toHaveLength(2);
        const exp = await window.prepareExport!();
        expect(exp.status).toBe('ready');
    });

    test('W-F06: Mermaid timeout shows timeout title and Retry recovery instead of Mermaid Syntax Error', async () => {
        setMermaidRenderTimeoutForTesting(60);
        mockMermaidRender.mockImplementation(() => new Promise(() => {}));
        const posted: Array<Record<string, unknown>> = [];
        const prevWebkit = (window as unknown as { webkit?: unknown }).webkit;
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                errorFeedback: { postMessage: (msg: Record<string, unknown>) => posted.push(msg) },
            },
        };
        const preview = document.getElementById('markdown-preview')!;
        try {
            await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
                theme: 'light',
                documentGeneration: 'gen-w06',
                progressive: false,
            });
            await new Promise(r => setTimeout(r, 30));
            const errNode = preview.querySelector('.mermaid-error');
            expect(errNode).not.toBeNull();
            expect(errNode?.classList.contains('mermaid-timeout-error')).toBe(true);
            expect(errNode?.getAttribute('data-mermaid-failure')).toBe('timeout');
            expect(errNode?.textContent).toContain('Mermaid Rendering Timed Out');
            expect(errNode?.textContent).not.toContain('Mermaid Syntax Error');
            const retryBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-recover');
            expect(retryBtn?.textContent).toBe('Try Again');

            // Neutral non-syntax failure uses Mermaid Render Error, while parse error keeps Mermaid Syntax Error.
            setMermaidRenderTimeoutForTesting(5000);
            mockMermaidRender.mockRejectedValueOnce(new Error('Unexpected DOM failure'));
            await window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', { theme: 'light', progressive: false });
            expect(preview.querySelector('.mermaid-error')?.textContent).toContain('Mermaid Render Error');
            expect(preview.querySelector('.mermaid-error')?.textContent).not.toContain('Mermaid Syntax Error');
        } finally {
            (window as unknown as { webkit?: unknown }).webkit = prevWebkit;
        }
    });

    test('W-F07: running MathJax job timeout reports timeout with Retry and operationFailed instead of moduleUnavailable', async () => {
        setMathStageTimeoutForTesting(80);
        let renderSourcesEntered = false;
        setMathModuleLoaderForTesting(async () => ({
            getMathRenderTimeoutMs: () => 50,
            renderMathSources: async () => {
                renderSourcesEntered = true;
                const err = new Error('MathJax render timed out');
                err.name = 'MathTimeoutError';
                throw err;
            },
        } as unknown as typeof import('../src/math-engine')));

        const posted: Array<Record<string, unknown>> = [];
        const prevWebkit = (window as unknown as { webkit?: unknown }).webkit;
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                errorFeedback: { postMessage: (msg: Record<string, unknown>) => posted.push(msg) },
            },
        };
        const preview = document.getElementById('markdown-preview')!;
        try {
            await window.renderMarkdown('$x^2$', {
                theme: 'light',
                documentGeneration: 'gen-w07',
                progressive: false,
            });
            expect(renderSourcesEntered).toBe(true);
            await new Promise(r => setTimeout(r, 30));

            const errEl = preview.querySelector('.math-error');
            expect(errEl).not.toBeNull();
            expect(errEl?.getAttribute('data-math-failure')).toBe('timeout');
            expect(errEl?.classList.contains('module-load-error')).toBe(false);
            expect(preview.textContent).toContain('Math rendering timed out');
            expect(preview.textContent).not.toContain('Could not initialize the math renderer');
            expect(posted.some(m => m.kind === 'math' && m.reason === 'operationFailed')).toBe(true);
            expect(posted.some(m => m.kind === 'math' && m.reason === 'moduleUnavailable')).toBe(false);
            const retryBtn = preview.querySelector<HTMLButtonElement>('.error-feedback-recover');
            expect(retryBtn?.textContent).toBe('Try Again');

            // Verify all 6 languages have localized math & mermaid timeout labels.
            for (const lang of ['en', 'zh', 'de', 'fr', 'es', 'ar'] as SupportedLanguage[]) {
                const lbl = rendererLabelsForLanguage(lang);
                expect(lbl.mathTimeoutError.length).toBeGreaterThan(0);
                expect(lbl.mathTimeoutGuidance.length).toBeGreaterThan(0);
                expect(lbl.mermaidTimeoutError.length).toBeGreaterThan(0);
                expect(lbl.mermaidTimeoutGuidance.length).toBeGreaterThan(0);
            }
        } finally {
            (window as unknown as { webkit?: unknown }).webkit = prevWebkit;
        }
    });

    test('W-F08: Graphviz Follow append enforces the exact same 32-diagram document budget as a fresh open', async () => {
        class FakeGraphvizWorker implements GraphvizWorkerLike {
            private readonly listeners: Record<string, Set<EventListener>> = { message: new Set(), error: new Set() };
            addEventListener(type: 'message' | 'error', listener: EventListener): void { this.listeners[type]?.add(listener); }
            removeEventListener(type: 'message' | 'error', listener: EventListener): void { this.listeners[type]?.delete(listener); }
            postMessage(msg: unknown): void {
                const { id } = msg as { id: number };
                setTimeout(() => {
                    for (const fn of Array.from(this.listeners.message)) {
                        fn({ data: { id, ok: true, svg: '<svg viewBox="0 0 10 10"><rect width="10" height="10"/></svg>' } } as unknown as Event);
                    }
                }, 0);
            }
            terminate(): void {}
        }
        setGraphvizWorkerImporterForTesting(async () => ({ default: FakeGraphvizWorker }));

        const fence = '```dot\ndigraph { a -> b }\n```';
        const base = Array.from({ length: 32 }, () => fence).join('\n\n') + '\n\nEnd\n\n';
        const suffix = fence + '\n';
        const appended = base + suffix;
        const followOpts = {
            theme: 'light',
            context: 'quicklook' as const,
            documentId: 'doc-gv-follow',
            followFile: true,
            progressive: false,
        };

        // 1. Follow base (32 diagrams) -> enable Quick Look Follow -> append 33rd diagram via followAppendBase.
        await window.renderMarkdown(base, followOpts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(base, followOpts);
        const appendResult = await window.renderMarkdown(suffix, {
            ...followOpts,
            followAppendBase: base.length,
        });
        expect(appendResult).toBeUndefined();
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelectorAll('.graphviz-diagram')).toHaveLength(32);
        expect(preview.querySelectorAll('.graphviz-error')).toHaveLength(1);
        expect(preview.querySelector('.graphviz-error')?.textContent).toContain('32 diagrams per document budget');
        const followExport = await window.prepareExport!();
        expect(followExport.status).toBe('diagram');

        // 2. Fresh open of the exact same 33-diagram content matches Follow.
        window.resetDocumentSurface!();
        await window.renderMarkdown(appended, {
            theme: 'light',
            context: 'quicklook',
            documentId: 'doc-gv-fresh',
            progressive: false,
        });
        expect(preview.querySelectorAll('.graphviz-diagram')).toHaveLength(32);
        expect(preview.querySelectorAll('.graphviz-error')).toHaveLength(1);
        const freshExport = await window.prepareExport!();
        expect(freshExport.status).toBe('diagram');
    });

    test('W-F09: alternating Typst scripts T^i_j^k and T_i^j_k transpile cleanly in Quick Look', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const html1 = await renderTypstBlock('T^i_j^k', 'quicklook', preview, () => true);
        const html1Grouped = await renderTypstBlock('T^i_(j^k)', 'quicklook', preview, () => true);
        expect(html1).not.toContain('typst-error');
        expect(html1).toContain('<mjx-container');
        expect(html1).toBe(html1Grouped);

        const html2 = await renderTypstBlock('T_i^j_k', 'quicklook', preview, () => true);
        const html2Grouped = await renderTypstBlock('T_i^(j_k)', 'quicklook', preview, () => true);
        expect(html2).not.toContain('typst-error');
        expect(html2).toContain('<mjx-container');
        expect(html2).toBe(html2Grouped);
    });

    test('W-F10: canonical-equivalent Unicode fragments resolve and rewrite even when heading ID has no separate Unicode alias', async () => {
        await window.renderMarkdown('# \u00e9\n\n[go](#e%CC%81)', { theme: 'light', progressive: false });
        const preview = document.getElementById('markdown-preview')!;
        const h1 = preview.querySelector('h1')!;
        expect(h1.id).toBe('\u00e9');
        expect(h1.hasAttribute('data-heading-unicode-slug')).toBe(false);

        const found = findElementByAnchorInRoot('e\u0301', preview);
        expect(found).toBe(h1);
        const resolver = createUnambiguousAnchorResolver(preview);
        expect(resolver('e\u0301')).toBe('\u00e9');

        const exported = window.exportHTML!();
        expect(exported).toContain('href="#\u00e9"');
    });

    test('W-F14: Copy as Markdown does not double-escape leading multi-hyphen CLI options like --verbose', async () => {
        await window.renderMarkdown('Try --verbose and --no-verify here.', { theme: 'light', progressive: false });
        const preview = document.getElementById('markdown-preview')!;
        const p = preview.querySelector('p')!;
        const textNode = p.firstChild as Text;
        const range = document.createRange();
        range.setStart(textNode, 4);
        range.setEnd(textNode, 13); // "--verbose"

        const copied = selectedContent(preview, range, 'markdown');
        expect(copied).toBe('\\-\\-verbose');

        // Round-trip through the renderer must produce literal `--verbose` with ZERO visible backslashes.
        await window.renderMarkdown(copied!, { theme: 'light', progressive: false });
        expect(preview.querySelector('p')?.textContent).toBe('--verbose');
    });

    test('W-F16: hover status bar preserves encoded URL delimiters like %23 and %3F while keeping UTF-8 readable', () => {
        const dispose = installLinkStatusBar();
        const preview = document.getElementById('markdown-preview')!;
        const bar = document.getElementById('link-status-bar')!;
        try {
            preview.innerHTML = `
                <a id="a-hash" href="https://example.invalid/r%23a">read</a>
                <a id="a-spoof" href="https://example.invalid/r%23a">https://example.invalid/r#a</a>
                <a id="a-query" href="https://example.invalid/r%3Fa">query</a>
                <a id="a-utf8" href="https://example.invalid/%E4%B8%AD%E6%96%87/r%23a">docs</a>
            `;

            preview.querySelector('#a-hash')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
            expect(bar.classList.contains('visible')).toBe(true);
            expect(bar.textContent).toContain('https://example.invalid/r%23a');

            preview.querySelector('#a-spoof')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
            expect(bar.classList.contains('visible')).toBe(true);
            expect(bar.textContent).toContain('https://example.invalid/r%23a');

            preview.querySelector('#a-query')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
            expect(bar.classList.contains('visible')).toBe(true);
            expect(bar.textContent).toContain('https://example.invalid/r%3Fa');

            preview.querySelector('#a-utf8')!.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
            expect(bar.classList.contains('visible')).toBe(true);
            expect(bar.textContent).toContain('https://example.invalid/中文/r%23a');
        } finally {
            dispose();
        }
    });
});
