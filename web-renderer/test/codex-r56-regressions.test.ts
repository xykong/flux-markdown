/**
 * @jest-environment jsdom
 */
const mockMermaidInitialize = jest.fn();
const mockMermaidRender = jest.fn();

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: mockMermaidInitialize,
        render: mockMermaidRender,
    },
}));

import {
    setMathModuleLoaderForTesting,
    setMathStageTimeoutForTesting,
} from '../src/index';
import {
    renderMermaidDiagrams,
    refreshThemeDependentDiagrams,
    renderTypstDiagrams,
    setMermaidFontPreloaderForTesting,
    setMermaidKatexLoaderForTesting,
    setMermaidRenderTimeoutForTesting,
    setTypstRendererLoaderForTesting,
    setTypstStageTimeoutForTesting,
} from '../src/diagram-engines';
import { rememberDiagramSource } from '../src/diagram-source-store';
import {
    renderTypstBlock,
    renderTypstViaNative,
    renderTypstViaTranspilation,
    setTypstMathEngineLoaderForTesting,
    setTypstNativeLoaderForTesting,
} from '../src/typst-renderer';
import {
    renderTypstViaNative as renderTypstNativeDirect,
    resetTypstNativeWorkerForTesting,
    setTypstNativeTimeoutForTesting,
} from '../src/typst-native';
import type { TypstNativeWorkerLike } from '../src/typst-native-worker-factory';

function setupPreviewShell(): HTMLElement {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="reading-controls"><div id="blockquote-collapse-container"></div></div>
        <div id="toc-sidebar"><ul id="toc-list"></ul></div>
        <div id="markdown-preview"></div>
        <div id="search-container" style="display:none"></div>
    `;
    return document.getElementById('markdown-preview')!;
}

describe('Codex R56 Web Renderer Regressions (1777c4f0)', () => {
    beforeEach(() => {
        jest.useRealTimers();
        setupPreviewShell();
        window.resetDocumentSurface?.();
        setupPreviewShell();
        setMathModuleLoaderForTesting(null);
        setMathStageTimeoutForTesting(null);
        setMermaidRenderTimeoutForTesting(15000);
        setMermaidKatexLoaderForTesting(null);
        setMermaidFontPreloaderForTesting(null);
        setTypstStageTimeoutForTesting(null);
        setTypstRendererLoaderForTesting(null);
        setTypstMathEngineLoaderForTesting(null);
        setTypstNativeLoaderForTesting(null);
        setTypstNativeTimeoutForTesting(15000);
        resetTypstNativeWorkerForTesting();
    });

    afterEach(() => {
        setMathModuleLoaderForTesting(null);
        setMathStageTimeoutForTesting(null);
        setMermaidRenderTimeoutForTesting(15000);
        setMermaidKatexLoaderForTesting(null);
        setMermaidFontPreloaderForTesting(null);
        setTypstStageTimeoutForTesting(null);
        setTypstRendererLoaderForTesting(null);
        setTypstMathEngineLoaderForTesting(null);
        setTypstNativeLoaderForTesting(null);
        setTypstNativeTimeoutForTesting(15000);
        resetTypstNativeWorkerForTesting();
        window.resetDocumentSurface?.();
    });

    test('F-01a: Stalled lazy math-engine import settles on timeout and cancels promptly on superseding render', async () => {
        setMathStageTimeoutForTesting(60);
        setMathModuleLoaderForTesting(() => new Promise(() => {}));

        const t0 = Date.now();
        await window.renderMarkdown('$E = mc^2$', { theme: 'light' });
        await window.waitForRenderComplete?.();
        expect(Date.now() - t0).toBeLessThan(800);

        const preview = document.getElementById('markdown-preview')!;
        const errEl = preview.querySelector('.math-error.module-load-error');
        expect(errEl).not.toBeNull();
        expect(errEl?.getAttribute('data-math-failure')).toBe('timeout');

        // Superseding render aborts the stalled import immediately even under a long timeout.
        setMathStageTimeoutForTesting(10000);
        const stalledPromise = window.renderMarkdown('$a + b$', { theme: 'light' });
        await new Promise(r => setTimeout(r, 20));
        setMathModuleLoaderForTesting(null);
        const t1 = Date.now();
        await window.renderMarkdown('Plain replacement text', { theme: 'light' });
        await stalledPromise;
        expect(Date.now() - t1).toBeLessThan(800);
        expect(preview.textContent).toContain('Plain replacement text');
        expect(preview.querySelector('.math-error')).toBeNull();
    });

    test('F-01b: Mermaid KaTeX CSS import and font preload obey deadline and AbortSignal across initial render and theme refresh', async () => {
        mockMermaidInitialize.mockReset();
        mockMermaidRender.mockReset().mockResolvedValue({ svg: '<svg><text>rendered-ok</text></svg>' });

        const preview = document.getElementById('markdown-preview')!;
        const div = document.createElement('div');
        div.className = 'mermaid';
        div.textContent = 'graph LR; A["$$x^2$$"] --> B;';
        rememberDiagramSource(div, 'mermaid', 'graph LR; A["$$x^2$$"] --> B;');
        preview.appendChild(div);

        // 1. Stalled KaTeX CSS import times out boundedly and marks module-load-error.
        let katexCalls = 0;
        setMermaidKatexLoaderForTesting(() => {
            katexCalls += 1;
            return new Promise(() => {});
        });
        const t0 = Date.now();
        await renderMermaidDiagrams([preview], preview, 'default', false, () => true, () => {}, undefined, {
            timeoutMs: 60,
        });
        expect(Date.now() - t0).toBeLessThan(800);
        expect(katexCalls).toBe(1);
        expect(div.classList.contains('mermaid-error')).toBe(true);
        expect(div.classList.contains('module-load-error')).toBe(true);

        // 2. AbortSignal cancels stalled KaTeX CSS import promptly without mutating host.
        div.className = 'mermaid';
        const ac = new AbortController();
        setTimeout(() => ac.abort(), 20);
        const t1 = Date.now();
        await renderMermaidDiagrams([preview], preview, 'default', false, () => true, () => {}, undefined, {
            timeoutMs: 5000,
            signal: ac.signal,
        });
        expect(Date.now() - t1).toBeLessThan(800);
        expect(katexCalls).toBe(2);
        expect(div.classList.contains('mermaid-error')).toBe(false);

        // 3. Theme refresh with stalled KaTeX CSS import times out cleanly and returns failed/stale.
        div.className = 'mermaid';
        div.innerHTML = '<svg><text>prev</text></svg>';
        setMermaidRenderTimeoutForTesting(60);
        const t2 = Date.now();
        const refreshTimeoutStatus = await refreshThemeDependentDiagrams(preview, 'dark', () => true, () => {});
        expect(Date.now() - t2).toBeLessThan(800);
        expect(katexCalls).toBe(3);
        expect(refreshTimeoutStatus).toBe('failed');
        expect(div.innerHTML).toContain('prev');

        setMermaidRenderTimeoutForTesting(5000);
        const acRefresh = new AbortController();
        setTimeout(() => acRefresh.abort(), 20);
        const t3 = Date.now();
        const refreshAbortStatus = await refreshThemeDependentDiagrams(
            preview,
            'light',
            () => true,
            () => {},
            undefined,
            { signal: acRefresh.signal }
        );
        expect(Date.now() - t3).toBeLessThan(800);
        expect(katexCalls).toBe(4);
        expect(refreshAbortStatus).toBe('stale');

        // 4. Stalled best-effort font preload honors AbortSignal promptly AND caps sub-budget so SVG still renders on timeout.
        let fontCalls = 0;
        setMermaidKatexLoaderForTesting(async () => ({}));
        setMermaidFontPreloaderForTesting(() => {
            fontCalls += 1;
            return new Promise(() => {});
        });
        const acFonts = new AbortController();
        setTimeout(() => acFonts.abort(), 20);
        const t4 = Date.now();
        const fontAbortStatus = await refreshThemeDependentDiagrams(
            preview,
            'dark',
            () => true,
            () => {},
            undefined,
            { signal: acFonts.signal }
        );
        expect(Date.now() - t4).toBeLessThan(800);
        expect(fontCalls).toBe(1);
        expect(fontAbortStatus).toBe('stale');

        setMermaidRenderTimeoutForTesting(120);
        const t5 = Date.now();
        const fontBudgetStatus = await refreshThemeDependentDiagrams(preview, 'dark', () => true, () => {});
        expect(Date.now() - t5).toBeLessThan(800);
        expect(fontCalls).toBe(2);
        expect(fontBudgetStatus).toBe('committed');
        expect(div.innerHTML).toContain('rendered-ok');
    });

    test('F-01c: Typst lazy imports (typst-renderer, math-engine, typst-native) obey deadline and AbortSignal', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const makeTypstPlaceholder = (id: string) => {
            const pre = document.createElement('pre');
            const ph = document.createElement('div');
            ph.className = 'typst-placeholder';
            ph.setAttribute('data-typst-id', id);
            pre.appendChild(ph);
            preview.appendChild(pre);
            return ph;
        };

        // 1. Stalled typst-renderer chunk times out cleanly and renders module-load-error.
        makeTypstPlaceholder('t1');
        setTypstRendererLoaderForTesting(() => new Promise(() => {}));
        const t0 = Date.now();
        await renderTypstDiagrams([preview], preview, 'quicklook', false, () => true, () => {}, undefined, {
            typstSources: new Map([['t1', 'x^2 + y^2']]),
            timeoutMs: 60,
        });
        expect(Date.now() - t0).toBeLessThan(800);
        expect(preview.querySelector('.typst-error.module-load-error')).not.toBeNull();

        // 2. AbortSignal cancels stalled typst-renderer import without replacing placeholder.
        preview.innerHTML = '';
        makeTypstPlaceholder('t2');
        const ac1 = new AbortController();
        setTimeout(() => ac1.abort(), 20);
        const t1 = Date.now();
        await renderTypstDiagrams([preview], preview, 'quicklook', false, () => true, () => {}, undefined, {
            typstSources: new Map([['t2', 'x^2 + y^2']]),
            timeoutMs: 5000,
            signal: ac1.signal,
        });
        expect(Date.now() - t1).toBeLessThan(800);
        expect(preview.querySelector('.typst-placeholder')).not.toBeNull();
        expect(preview.querySelector('.typst-error')).toBeNull();

        // 3. Stalled math-engine import inside Typst transpilation obeys timeout & AbortSignal.
        setTypstMathEngineLoaderForTesting(() => new Promise(() => {}));
        const t2 = Date.now();
        await expect(renderTypstViaTranspilation('x^2', preview, () => true, undefined, 60)).rejects.toThrow(/timed out/i);
        expect(Date.now() - t2).toBeLessThan(800);

        const ac2 = new AbortController();
        setTimeout(() => ac2.abort(), 20);
        const t3 = Date.now();
        expect(await renderTypstViaTranspilation('x^2', preview, () => true, ac2.signal, 5000)).toBe('');
        expect(Date.now() - t3).toBeLessThan(800);

        // 4. Stalled typst-native import inside Typst native path obeys timeout & AbortSignal.
        setTypstNativeLoaderForTesting(() => new Promise(() => {}));
        const t4 = Date.now();
        await expect(renderTypstViaNative('x^2', () => true, undefined, 60)).rejects.toThrow(/timed out/i);
        expect(Date.now() - t4).toBeLessThan(800);

        const ac3 = new AbortController();
        setTimeout(() => ac3.abort(), 20);
        const t5 = Date.now();
        expect(await renderTypstViaNative('x^2', () => true, ac3.signal, 5000)).toBe('');
        expect(Date.now() - t5).toBeLessThan(800);

        // 5. renderTypstBlock in app context with exhausted budget returns bounded error without hanging on fallback.
        const t6 = Date.now();
        const html = await renderTypstBlock('x^2', 'app', preview, () => true, undefined, 60);
        expect(Date.now() - t6).toBeLessThan(800);
        expect(html).toContain('typst-error');
    });

    test('F-01d: Late-arriving Typst native custom worker after timeout is terminated cleanly', async () => {
        let resolveLateWorker!: (w: TypstNativeWorkerLike) => void;
        let terminated = false;
        const lateWorker: TypstNativeWorkerLike = {
            postMessage: () => {},
            terminate: () => { terminated = true; },
            addEventListener: () => {},
            removeEventListener: () => {},
        };

        const t0 = Date.now();
        await expect(
            renderTypstNativeDirect('x^2', () => true, undefined, {
                timeoutMs: 50,
                workerFactory: () => new Promise<TypstNativeWorkerLike>(resolve => { resolveLateWorker = resolve; }),
            })
        ).rejects.toThrow(/timed out/i);
        expect(Date.now() - t0).toBeLessThan(800);

        resolveLateWorker(lateWorker);
        await new Promise(r => setTimeout(r, 15));
        expect(terminated).toBe(true);
    });
});
