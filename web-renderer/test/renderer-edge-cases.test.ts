jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn().mockResolvedValue({ svg: '<svg xmlns="http://www.w3.org/2000/svg"><text>ok</text></svg>' }),
    },
    initialize: jest.fn(),
    render: jest.fn().mockResolvedValue({ svg: '<svg xmlns="http://www.w3.org/2000/svg"><text>ok</text></svg>' }),
}));

import '../src/index';
import { captureReadingState } from '../src/reading-state';
import { selectedContent } from '../src/selection-content';
import { transpileTypstToLatex } from '../src/typst-renderer';
import {
    analyzeGraphvizImageRefs,
    parseDataUriImageDimensions,
    refreshThemeDependentDiagrams,
    renderGraphvizDiagrams,
    resetGraphvizWorkerForTesting,
    setMermaidKatexLoaderForTesting,
} from '../src/diagram-engines';
import {
    createDefaultGraphvizWorkerWithResult,
    resetGraphvizWorkerFactoryForTesting,
    setGraphvizWorkerImporterForTesting,
    type GraphvizWorkerLike,
} from '../src/graphviz-worker-factory';
import {
    createDefaultTypstNativeWorker,
    resetTypstNativeWorkerFactoryForTesting,
    setTypstNativeWorkerImporterForTesting,
    type TypstNativeWorkerLike,
} from '../src/typst-native-worker-factory';
import { renderTypstViaNative, resetTypstNativeWorkerForTesting } from '../src/typst-native';
import { renderMathSources } from '../src/math-engine';
import { svgImageMetrics } from '../src/svg-image-layout';
import { SearchEngine } from '../src/search';
import { originalMathSourceRange } from '../src/math-source-store';

function createDeferred<T>() {
    let resolve!: (value: T) => void;
    let reject!: (reason?: unknown) => void;
    const promise = new Promise<T>((res, rej) => {
        resolve = res;
        reject = rej;
    });
    return { promise, resolve, reject };
}

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="loading-status"></div>';
    document.documentElement.setAttribute('data-theme', 'default');
    document.documentElement.setAttribute('data-context', 'app');
    return document.getElementById('markdown-preview')!;
}

describe('Web Renderer Edge-Case Regressions (TSV, export, selection, diagrams, math, SVG)', () => {
    beforeEach(() => {
        setupShellDOM();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setMermaidKatexLoaderForTesting(null);
    });

    afterEach(() => {
        window.setQuickLookFollow?.(false);
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setMermaidKatexLoaderForTesting(null);
    });

    test('W-F01: switching a long TSV between Preview and Source preserves the active row and vertical offset', async () => {
        const root = document.getElementById('markdown-preview')!;
        const tsv = Array.from({ length: 200 }, (_, i) => `Row ${i + 1}\tVal ${i + 1}`).join('\n');
        const opts = { format: 'tsv' as const, documentId: 'doc-tsv-r63', context: 'app' as const };
        const base = 110;
        let simScrollY = 0;

        Object.defineProperty(window, 'scrollY', { configurable: true, get: () => simScrollY });
        Object.defineProperty(window, 'scrollX', { configurable: true, get: () => 0 });
        const scrollBySpy = jest.spyOn(window, 'scrollBy').mockImplementation((arg: unknown) => {
            const top = typeof arg === 'object' && arg !== null && 'top' in arg ? Number((arg as { top: number }).top) : 0;
            simScrollY = Math.max(0, simScrollY + top);
        });
        const scrollToSpy = jest.spyOn(window, 'scrollTo').mockImplementation((arg: unknown, y?: number) => {
            if (typeof arg === 'object' && arg !== null && 'top' in arg) {
                simScrollY = Math.max(0, Number((arg as { top: number }).top));
            } else if (typeof y === 'number') {
                simScrollY = Math.max(0, y);
            }
        });

        const origElemRect = Element.prototype.getBoundingClientRect;
        const origClientRects = Element.prototype.getClientRects;
        const origRangeRect = Range.prototype.getBoundingClientRect;
        Element.prototype.getBoundingClientRect = function () {
            if (this.matches('tr[data-source-line]')) {
                const ln = Number((this as HTMLElement).dataset.sourceLine);
                return new DOMRect(0, base + 36 * (ln - 1) - simScrollY, 700, 36);
            }
            if (this === root || this.matches('.tsv-preview, pre[data-tsv-source]')) {
                const height = root.classList.contains('source-mode') ? 200 * 20 : 200 * 36;
                return new DOMRect(0, base - simScrollY, 700, height);
            }
            return origElemRect.call(this);
        };
        Element.prototype.getClientRects = function () {
            const rect = this.getBoundingClientRect();
            return (rect.width > 0 || rect.height > 0 ? [rect] : []) as unknown as DOMRectList;
        };
        Range.prototype.getBoundingClientRect = function () {
            const text = (this.startContainer.textContent || '');
            const before = text.slice(0, this.startOffset);
            const lineIdx = before.split('\n').length - 1;
            return new DOMRect(0, base + 20 * lineIdx - simScrollY, 600, 20);
        };
        const origElemFromPoint = document.elementFromPoint;
        document.elementFromPoint = () => {
            const row100 = root.querySelector('tr[data-source-line="100"] td');
            return row100 ?? root.querySelector('pre[data-tsv-source]');
        };

        try {
            await window.renderMarkdown(tsv, opts);
            simScrollY = base + 36 * 99 - 88;
            const previewState = captureReadingState();
            expect(previewState.sourceLine).toBe(100);
            expect(previewState.top).toBe(88);

            // Preview -> Source: line 100 lands at y = 88, NOT line 1.
            await window.renderSource(tsv, 'default', undefined, opts);
            expect(simScrollY).toBe(base + 20 * 99 - 88);
            const sourceStateAfterSwitch = captureReadingState();
            expect(sourceStateAfterSwitch.mode).toBe('source');
            expect(sourceStateAfterSwitch.sourceLine).toBe(100);
            expect(sourceStateAfterSwitch.top).toBe(88);

            // Move in Source to line 140 at y = 84 (crossing readingLineTop = 88), then switch back to Preview.
            simScrollY = base + 20 * 139 - 84;
            const movedSource = captureReadingState();
            expect(movedSource.sourceLine).toBe(140);
            expect(movedSource.top).toBe(84);

            await window.renderMarkdown(tsv, opts);
            const row140 = root.querySelector<HTMLElement>('tr[data-source-line="140"]')!;
            expect(row140.getBoundingClientRect().top).toBe(84);
        } finally {
            scrollBySpy.mockRestore();
            scrollToSpy.mockRestore();
            Element.prototype.getBoundingClientRect = origElemRect;
            Element.prototype.getClientRects = origClientRects;
            Range.prototype.getBoundingClientRect = origRangeRect;
            document.elementFromPoint = origElemFromPoint;
        }
    });

    test('W-F02: waitForExportReady waits when a second document.fonts load begins while an image is pending', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<img id="slow-img" src="https://example.com/slow.png" alt="slow">';
        const img = root.querySelector<HTMLImageElement>('#slow-img')!;
        let imgComplete = false;
        Object.defineProperty(img, 'complete', { configurable: true, get: () => imgComplete });
        Object.defineProperty(img, 'naturalWidth', { configurable: true, get: () => (imgComplete ? 100 : 0) });
        Object.defineProperty(img, 'naturalHeight', { configurable: true, get: () => (imgComplete ? 80 : 0) });
        img.decode = jest.fn().mockResolvedValue(undefined);

        const firstFonts = createDeferred<void>();
        const secondFonts = createDeferred<void>();
        let fontStatus: 'loaded' | 'loading' = 'loaded';
        let activeReadyPromise: Promise<void> = firstFonts.promise;
        const origFonts = Object.getOwnPropertyDescriptor(document, 'fonts');
        Object.defineProperty(document, 'fonts', {
            configurable: true,
            get: () => ({
                get status() { return fontStatus; },
                get ready() { return activeReadyPromise; },
            }),
        });

        try {
            let resolved = false;
            const exportPromise = window.waitForExportReady(2000).then(() => {
                resolved = true;
            });

            firstFonts.resolve();
            await Promise.resolve();
            await Promise.resolve();
            expect(resolved).toBe(false);

            fontStatus = 'loading';
            activeReadyPromise = secondFonts.promise;

            imgComplete = true;
            img.dispatchEvent(new Event('load'));
            await new Promise(r => setTimeout(r, 30));
            expect(resolved).toBe(false);

            fontStatus = 'loaded';
            secondFonts.resolve();
            await exportPromise;
            expect(resolved).toBe(true);
        } finally {
            if (origFonts) {
                Object.defineProperty(document, 'fonts', origFonts);
            } else {
                delete (document as unknown as Record<string, unknown>).fonts;
            }
        }
    });

    test('W-F03: Copy as Markdown preserves exact backslash count before pipe in GFM table math with ref links', async () => {
        const root = document.getElementById('markdown-preview')!;
        const md = [
            '| Expr | Link |',
            '| --- | --- |',
            '| $a\\\\|b$ | [docs][d] |',
            '',
            '[d]: docs.md',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', enableKatex: true });
        const table = root.querySelector('table')!;
        const range = document.createRange();
        range.selectNodeContents(table);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const copied = selectedContent(root, range, 'markdown')!;
        expect(copied).toContain('$a\\\\|b$');
        expect(copied).not.toContain('$a\\\\\\|b$');
        expect(copied).toContain('[docs](docs.md)');
    });

    test('W-F04: Copy as Markdown on a named footnote starting with display math does not duplicate [^n]: marker', async () => {
        const root = document.getElementById('markdown-preview')!;
        const md = [
            'one[^n]',
            '',
            '[^n]: $$x$$',
            '',
            '    See [docs][d]',
            '',
            '[d]: docs.md',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', enableKatex: true });
        const range = document.createRange();
        range.selectNodeContents(root);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        const copied = selectedContent(root, range, 'markdown')!;
        expect(copied).toContain('[^n]: $$x$$');
        expect(copied).not.toContain('[^n]: [^n]:');
        expect(copied).toContain('[docs](docs.md)');
    });

    test('W-F05: nested Typst matrix does not shift outer mat(augment: -1, ...) rule column', () => {
        const latex = transpileTypstToLatex('mat(augment: -1, mat(1, 2), 3; 4, 5)');
        expect(latex).toContain('\\begin{array}{c|c}');
        expect(latex).not.toContain('\\begin{array}{cc|c}');
        expect(latex).toContain('\\begin{pmatrix} 1 & 2 \\end{pmatrix}');
        expect(() => transpileTypstToLatex('mat(augment: 3, mat(1, 2), 3; 4, 5)')).toThrow(/out of range/i);
    });

    test('W-F06: strict DOT edge redeclaration with plain label clears superseded HTML image from requiredRefs', () => {
        const strictDigraph = [
            'strict digraph {',
            '  a -> b [label=<<TABLE><TR><TD><IMG SRC="old.png"/></TD></TR></TABLE>>]',
            '  a -> b [label="Final"]',
            '}',
        ].join('\n');
        const res = analyzeGraphvizImageRefs(strictDigraph);
        expect(res.candidateRefs).toContain('old.png');
        expect(res.requiredRefs).toEqual([]);

        const strictUndirected = [
            'strict graph {',
            '  a -- b [label=<<TABLE><TR><TD><IMG SRC="old.png"/></TD></TR></TABLE>>]',
            '  b -- a [label="Final"]',
            '}',
        ].join('\n');
        expect(analyzeGraphvizImageRefs(strictUndirected).requiredRefs).toEqual([]);

        const nonStrict = [
            'digraph {',
            '  a -> b [label=<<TABLE><TR><TD><IMG SRC="old.png"/></TD></TR></TABLE>>]',
            '  a -> b [label="Final"]',
            '}',
        ].join('\n');
        expect(analyzeGraphvizImageRefs(nonStrict).requiredRefs).toContain('old.png');
    });

    test('W-F07: Graphviz worker startup timeout marks graphviz-timeout-error and offers retry recovery action', async () => {
        const root = document.getElementById('markdown-preview')!;
        const posted: Array<{ action?: string; kind?: string; recoveryAction?: string }> = [];
        window.webkit = {
            messageHandlers: {
                errorFeedback: { postMessage: (msg: unknown) => posted.push(msg as { action?: string; kind?: string; recoveryAction?: string }) },
            },
        };
        await window.renderMarkdown('```dot\ndigraph { a -> b }\n```', {
            context: 'app',
            isFileBacked: true,
            documentId: 'r63-wf07',
            documentGeneration: 'r63-wf07',
        });
        root.innerHTML = '<pre class="hljs" data-source-line="1" data-source-line-end="3"><code class="language-dot">digraph { a -> b }</code></pre>';
        posted.length = 0;

        const stalledWorker = createDeferred<GraphvizWorkerLike | null>();
        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            timeoutMs: 25,
            workerFactory: () => stalledWorker.promise,
        });

        const errEl = root.querySelector('.graphviz-error')!;
        expect(errEl).not.toBeNull();
        expect(errEl.classList.contains('graphviz-timeout-error')).toBe(true);
        expect(errEl.getAttribute('data-graphviz-failure')).toBe('timeout');

        await new Promise(r => setTimeout(r, 20));
        const recoverBtn = root.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        recoverBtn!.click();
        const recoverCall = posted.find(m => m.action === 'recover' && m.kind === 'graphviz');
        expect(recoverCall?.recoveryAction).toBe('retry');
    });

    test('W-F08: stalled default worker module import is evicted on abort so next attempt invokes importer fresh', async () => {
        const stalledGv = createDeferred<{ default?: unknown }>();
        let gvImporterCalls = 0;
        let staleCtorInstantiations = 0;
        class StaleGvWorker implements GraphvizWorkerLike {
            constructor() { staleCtorInstantiations++; }
            postMessage() {}
            terminate() {}
            addEventListener() {}
            removeEventListener() {}
        }
        class FreshGvWorker implements GraphvizWorkerLike {
            postMessage() {}
            terminate() {}
            addEventListener() {}
            removeEventListener() {}
        }
        setGraphvizWorkerImporterForTesting(() => {
            gvImporterCalls++;
            return gvImporterCalls === 1 ? stalledGv.promise : Promise.resolve({ default: FreshGvWorker });
        });

        const ac1 = new AbortController();
        const p1 = createDefaultGraphvizWorkerWithResult({ signal: ac1.signal });
        ac1.abort();
        const r1 = await p1;
        expect(r1.worker).toBeNull();
        expect(gvImporterCalls).toBe(1);

        const r2 = await createDefaultGraphvizWorkerWithResult();
        expect(gvImporterCalls).toBe(2);
        expect(r2.reason).toBe('ok');
        expect(r2.worker).toBeInstanceOf(FreshGvWorker);

        stalledGv.resolve({ default: StaleGvWorker });
        await Promise.resolve();
        await Promise.resolve();
        expect(staleCtorInstantiations).toBe(0);
        const r3 = await createDefaultGraphvizWorkerWithResult();
        expect(r3.worker).toBeInstanceOf(FreshGvWorker);

        const stalledTypst = createDeferred<{ default?: unknown }>();
        let typstCalls = 0;
        let staleTypstInstantiations = 0;
        class StaleTypstWorker implements TypstNativeWorkerLike {
            constructor() { staleTypstInstantiations++; }
            postMessage() {}
            terminate() {}
            addEventListener() {}
            removeEventListener() {}
        }
        class FreshTypstWorker implements TypstNativeWorkerLike {
            postMessage() {}
            terminate() {}
            addEventListener() {}
            removeEventListener() {}
        }
        setTypstNativeWorkerImporterForTesting(() => {
            typstCalls++;
            return typstCalls === 1 ? stalledTypst.promise : Promise.resolve({ default: FreshTypstWorker });
        });

        await expect(renderTypstViaNative('$x$', () => true, undefined, { timeoutMs: 25 })).rejects.toThrow();
        expect(typstCalls).toBe(1);
        const freshTypst = await createDefaultTypstNativeWorker();
        expect(typstCalls).toBe(2);
        expect(freshTypst).toBeInstanceOf(FreshTypstWorker);

        stalledTypst.resolve({ default: StaleTypstWorker });
        await Promise.resolve();
        await Promise.resolve();
        expect(staleTypstInstantiations).toBe(0);
    });

    test('W-F09: theme refresh timeout preserves mermaid-timeout-error metadata and Retry action', async () => {
        const root = document.getElementById('markdown-preview')!;
        const posted: Array<{ action?: string; kind?: string; recoveryAction?: string }> = [];
        window.webkit = {
            messageHandlers: {
                errorFeedback: { postMessage: (msg: unknown) => posted.push(msg as { action?: string; kind?: string; recoveryAction?: string }) },
            },
        };
        await window.renderMarkdown('```mermaid\ngraph TD\nA["$$x$$"]-->B\n```\n', {
            context: 'app',
            isFileBacked: true,
            documentId: 'r63-wf09',
            documentGeneration: 'r63-wf09',
        });
        posted.length = 0;
        const stalledKatex = createDeferred<unknown>();
        setMermaidKatexLoaderForTesting(() => stalledKatex.promise);

        const outcome = await refreshThemeDependentDiagrams(
            root,
            'dark',
            () => true,
            () => {},
            undefined,
            { mermaidTimeoutMs: 25 }
        );
        expect(outcome).toBe('failed');
        const notice = root.querySelector('.mermaid-error.diagram-theme-error')!;
        expect(notice).not.toBeNull();
        expect(notice.classList.contains('mermaid-timeout-error')).toBe(true);
        expect(notice.getAttribute('data-mermaid-failure')).toBe('timeout');

        await new Promise(r => setTimeout(r, 20));
        const recoverBtn = root.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        recoverBtn!.click();
        const recoverCall = posted.find(m => m.action === 'recover' && m.kind === 'mermaid');
        expect(recoverCall?.recoveryAction).toBe('retry');
    });

    test('W-F10: Find navigates and highlights distinct nested SVG <use> label instances and clears cleanly', () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = [
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 2000" width="400" height="2000">',
            '  <defs>',
            '    <text id="lbl" x="10" y="20" font-size="16">Vienna</text>',
            '    <g id="pair"><use href="#lbl" y="30"/><use href="#lbl" y="1800"/></g>',
            '  </defs>',
            '  <use id="outer" href="#pair"/>',
            '</svg>',
        ].join('\n');
        const svg = root.querySelector('svg')!;
        svg.getBoundingClientRect = () => new DOMRect(0, 0, 400, 2000);

        const scrollTargets: number[] = [];
        const scrollToSpy = jest.spyOn(window, 'scrollTo').mockImplementation((arg: unknown, y?: number) => {
            if (typeof arg === 'object' && arg !== null && 'top' in arg) {
                scrollTargets.push(Number((arg as { top: number }).top));
            } else if (typeof y === 'number') {
                scrollTargets.push(y);
            }
        });

        try {
            const engine = new SearchEngine();
            const count = engine.search('Vienna', { caseSensitive: false, wholeWord: false, useRegex: false });
            expect(count).toBe(2);

            const rect0 = svg.querySelector('rect.svg-use-search-active-rect')!;
            expect(rect0).not.toBeNull();
            const y0 = Number(rect0.getAttribute('y'));

            engine.next();
            const rect1 = svg.querySelector('rect.svg-use-search-active-rect')!;
            expect(rect1).not.toBeNull();
            const y1 = Number(rect1.getAttribute('y'));
            expect(y1 - y0).toBeGreaterThan(1500);
            expect(scrollTargets.length).toBeGreaterThanOrEqual(2);
            expect(scrollTargets[1]).toBeGreaterThan(scrollTargets[0] + 1000);

            engine.previous();
            const rectBack = svg.querySelector('rect.svg-use-search-active-rect')!;
            expect(Number(rectBack.getAttribute('y'))).toBe(y0);

            engine.clear();
            expect(svg.querySelector('rect.svg-use-search-active-rect')).toBeNull();
        } finally {
            scrollToSpy.mockRestore();
        }
    });

    test('W-F11: authored .graphviz-diagram spans do not exhaust the 32-diagram Follow Graphviz budget', async () => {
        const root = document.getElementById('markdown-preview')!;
        const spans = Array.from({ length: 32 }, (_, i) => `<span class="graphviz-diagram">ex${i}</span>`).join(' ');
        const base = `${spans}\n\nEnd\n\n`;
        const delta = '```dot\ndigraph { a -> b }\n```\n';

        const baseOpts = { context: 'quicklook' as const, followFile: true, documentId: 'r63-wf11', documentGeneration: 'g1' };
        await window.renderMarkdown(base, baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(base, baseOpts);
        const appendRes = await window.renderMarkdown(delta, {
            ...baseOpts,
            followAppendBase: base.length,
        });

        expect(appendRes).toBeUndefined();
        expect(root.querySelector('.graphviz-error')).toBeNull();
        expect(root.querySelector('div.graphviz-diagram svg')).not.toBeNull();
    });

    test('W-F12: oversized math expression does not drop output errorDetails for a valid peer formula', async () => {
        const oversized = 'a'.repeat(65_537);
        const result = await renderMathSources(
            [
                { id: 'm-big', raw: `$${oversized}$`, payload: oversized, display: false, firstLine: 1, lastLine: 1 },
                { id: 'm-small', raw: '$x$', payload: 'x', display: false, firstLine: 2, lastLine: 2 },
            ],
            'ns-r63',
            undefined,
            () => true,
            {
                renderDoc: async (_doc, stage) => {
                    const target = stage.querySelector('[data-flux-math-id="m-small"]') ?? stage.firstElementChild;
                    if (target) {
                        target.innerHTML = '<mjx-container><span class="mjx-output-error">Detailed output diagnostic</span></mjx-container>';
                    }
                },
            }
        );

        expect(result.errors).toEqual(expect.arrayContaining([
            { sourceId: 'm-big', code: 'input-limit' },
            { sourceId: 'm-small', code: 'output' },
        ]));
        expect(result.errorDetails?.['m-small']).toContain('Detailed output diagnostic');
    });

    test('W-F13: newline inside GFM task-list marker preserves exact line range for inline formula', async () => {
        const root = document.getElementById('markdown-preview')!;
        const md = '- [\n  ] Evaluate $x$\n';
        await window.renderMarkdown(md, { context: 'app', enableKatex: true });

        const checkbox = root.querySelector('input[type="checkbox"]');
        expect(checkbox).not.toBeNull();
        const mathNode = root.querySelector('.flux-math-source, mjx-container')!;
        expect(mathNode).not.toBeNull();
        expect(originalMathSourceRange(mathNode)).toEqual({ firstLine: 2, lastLine: 2 });
    });

    test('W-F14: svgImageMetrics includes font-size declared on the root <svg> element', () => {
        const rootAttr = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400" font-size="32"><text x="0" y="40">A</text></svg>'
        );
        const rootStyle = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400" style="font-size:32px"><text x="0" y="40">A</text></svg>'
        );
        const childAttr = 'data:image/svg+xml,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400"><text x="0" y="40" font-size="32">A</text></svg>'
        );
        expect(svgImageMetrics(rootAttr)?.textWidthInEm).toBeCloseTo(600 / 32, 5);
        expect(svgImageMetrics(rootStyle)?.textWidthInEm).toBeCloseTo(600 / 32, 5);
        expect(svgImageMetrics(childAttr)?.textWidthInEm).toBeCloseTo(600 / 32, 5);
    });

    test('W-F15: parseDataUriImageDimensions supports exponent-form SVG viewBoxes', () => {
        const expSvg = 'data:image/svg+xml;base64,' + Buffer.from(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 2.6e2 2e1"><rect width="260" height="20"/></svg>'
        ).toString('base64');
        const plainSvg = 'data:image/svg+xml;base64,' + Buffer.from(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 260 20"><rect width="260" height="20"/></svg>'
        ).toString('base64');
        const zeroSvg = 'data:image/svg+xml;base64,' + Buffer.from(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 0 20"></svg>'
        ).toString('base64');

        expect(parseDataUriImageDimensions(expSvg)).toEqual({ width: '260px', height: '20px' });
        expect(parseDataUriImageDimensions(plainSvg)).toEqual({ width: '260px', height: '20px' });
        expect(parseDataUriImageDimensions(zeroSvg)).toBeNull();
    });
});
