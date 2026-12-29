import {
    renderGraphvizDiagrams,
    renderVegaDiagrams,
    resetGraphvizWorkerForTesting,
} from '../src/diagram-engines';
import {
    createDefaultGraphvizWorker,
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
import {
    MathCancelledError,
    MathTimeoutError,
    renderMathSources,
    setMathRenderTimeoutForTesting,
} from '../src/math-engine';

describe('Codex R55 Web Renderer Regressions', () => {
    beforeEach(() => {
        document.body.innerHTML = '';
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setMathRenderTimeoutForTesting(null);
    });

    afterEach(() => {
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setMathRenderTimeoutForTesting(null);
    });

    // F-01 (P1): Graphviz worker acquisition obeys render deadline & abort signal, terminating late arrivals
    test('F-01: Graphviz worker acquisition times out, honors abort, subtracts elapsed budget, and terminates late workers', async () => {
        // 1. Stalled acquisition times out boundedly and terminates late-resolved worker
        const root1 = document.createElement('div');
        root1.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { a -> b; }</code></pre>';
        document.body.appendChild(root1);

        let resolveLateWorker!: (w: GraphvizWorkerLike) => void;
        let lateTerminated = false;
        const lateWorker: GraphvizWorkerLike = {
            postMessage: () => {},
            terminate: () => { lateTerminated = true; },
            addEventListener: () => {},
            removeEventListener: () => {},
        };

        const t0 = Date.now();
        await renderGraphvizDiagrams([root1], () => true, () => {}, root1, false, undefined, {
            timeoutMs: 60,
            workerFactory: () => new Promise<GraphvizWorkerLike>(resolve => { resolveLateWorker = resolve; }),
        });
        const elapsed1 = Date.now() - t0;
        expect(elapsed1).toBeLessThan(800);
        expect(root1.querySelector('.graphviz-error')).not.toBeNull();

        // Late arrival after timeout MUST be terminated immediately!
        resolveLateWorker(lateWorker);
        await new Promise(r => setTimeout(r, 10));
        expect(lateTerminated).toBe(true);

        // 2. Abort signal cancels pending acquisition immediately without waiting for timeout
        const root2 = document.createElement('div');
        root2.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { c -> d; }</code></pre>';
        document.body.appendChild(root2);
        const ac = new AbortController();
        setTimeout(() => ac.abort(), 20);
        const t1 = Date.now();
        await renderGraphvizDiagrams([root2], () => true, () => {}, root2, false, undefined, {
            timeoutMs: 5000,
            signal: ac.signal,
            workerFactory: () => new Promise(() => {}),
        });
        expect(Date.now() - t1).toBeLessThan(600);
        expect(root2.querySelector('.graphviz-error')).toBeNull();

        // 3. Acquisition delay reduces remaining layout budget instead of resetting full timeoutMs
        const root3 = document.createElement('div');
        root3.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { e -> f; }</code></pre>';
        document.body.appendChild(root3);
        let hungLayoutTerminated = false;
        const hungWorker: GraphvizWorkerLike = {
            postMessage: () => { /* intentionally never responds */ },
            terminate: () => { hungLayoutTerminated = true; },
            addEventListener: () => {},
            removeEventListener: () => {},
        };
        const t2 = Date.now();
        await renderGraphvizDiagrams([root3], () => true, () => {}, root3, false, undefined, {
            timeoutMs: 120,
            workerFactory: () => new Promise(resolve => setTimeout(() => resolve(hungWorker), 65)),
        });
        const elapsed3 = Date.now() - t2;
        expect(elapsed3).toBeLessThan(280);
        expect(hungLayoutTerminated).toBe(true);
        expect(root3.querySelector('.graphviz-error')).not.toBeNull();
    });

    // F-02 (P2): Vega enforces one aggregate stage deadline covering module imports and all blocks
    test('F-02: Vega bounds stalled module imports and shares one aggregate deadline across multiple blocks', async () => {
        // 1. Stalled dynamic import('vega') times out cleanly and mounts module-load-error
        const root1 = document.createElement('div');
        root1.innerHTML = '<pre class="hljs"><code class="language-vega">{"width":100}</code></pre>';
        document.body.appendChild(root1);
        const t0 = Date.now();
        await renderVegaDiagrams([root1], 'light', () => true, () => {}, root1, false, undefined, {
            timeoutMs: 60,
            loadVega: () => new Promise(() => {}),
        });
        expect(Date.now() - t0).toBeLessThan(800);
        const pre1 = root1.querySelector('pre');
        expect(pre1?.classList.contains('vega-error')).toBe(true);
        expect(pre1?.classList.contains('module-load-error')).toBe(true);

        // 2. Three stalled charts share ONE aggregate deadline (~90ms total, NOT 3 * 90ms)
        const root2 = document.createElement('div');
        root2.innerHTML = [1, 2, 3]
            .map(() => '<pre class="hljs"><code class="language-vega">{"width":100,"height":100}</code></pre>')
            .join('');
        document.body.appendChild(root2);

        let parseCalls = 0;
        const fakeVega = {
            loader: () => ({ load: () => new Promise(() => {}), http: () => new Promise(() => {}) }),
            parse: (spec: unknown) => {
                parseCalls += 1;
                return spec;
            },
            View: class {
                toSVG() { return new Promise(() => {}); }
                finalize() {}
            },
        } as unknown as typeof import('vega');

        const t1 = Date.now();
        await renderVegaDiagrams([root2], 'light', () => true, () => {}, root2, false, undefined, {
            timeoutMs: 90,
            loadVega: async () => fakeVega,
        });
        const elapsed2 = Date.now() - t1;
        expect(elapsed2).toBeLessThan(300);
        expect(parseCalls).toBe(1);
        expect(root2.querySelectorAll('.vega-error').length).toBe(3);
    });

    // F-03 (P2): MathJax rendering obeys timeout and abort signal, cleaning up staging DOM
    test('F-03: renderMathSources rejects stalled renders on timeout or abort and cleans up staging DOM', async () => {
        const host = document.createElement('div');
        document.body.appendChild(host);
        const source = { id: 'm1', kind: 'tex' as const, raw: '$x^2$', payload: 'x^2', display: false, firstLine: 1, lastLine: 1 };

        // 1. Timeout on active stalled render
        const t0 = Date.now();
        await expect(
            renderMathSources([source], 'r55-timeout', host, () => true, {
                timeoutMs: 60,
                renderDoc: () => new Promise(() => {}),
            })
        ).rejects.toThrow(MathTimeoutError);
        expect(Date.now() - t0).toBeLessThan(800);
        expect(document.querySelector('[data-math-measurement="r55-timeout"]')).toBeNull();

        // 2. Abort signal interrupts stalled render promptly
        const ac = new AbortController();
        setTimeout(() => ac.abort(), 20);
        const t1 = Date.now();
        await expect(
            renderMathSources([source], 'r55-abort', host, () => true, {
                timeoutMs: 5000,
                signal: ac.signal,
                renderDoc: () => new Promise(() => {}),
            })
        ).rejects.toThrow(MathCancelledError);
        expect(Date.now() - t1).toBeLessThan(800);
        expect(document.querySelector('[data-math-measurement="r55-abort"]')).toBeNull();
    });

    // F-04 (P2): Transient worker-module import failures do not poison Graphviz or Typst worker factories
    test('F-04: Graphviz and Typst worker factories recover after transient dynamic import rejection without reset', async () => {
        let gvAttempts = 0;
        class FakeGvWorker implements GraphvizWorkerLike {
            postMessage(): void {}
            terminate(): void {}
            addEventListener(): void {}
            removeEventListener(): void {}
        }
        setGraphvizWorkerImporterForTesting(async () => {
            gvAttempts += 1;
            if (gvAttempts === 1) throw new Error('transient asset load error');
            return { default: FakeGvWorker };
        });

        const gvFirst = await createDefaultGraphvizWorker();
        expect(gvFirst).toBeNull();
        // Do NOT call resetGraphvizWorkerFactoryForTesting() — production retry must recover on its own!
        const gvSecond = await createDefaultGraphvizWorker();
        expect(gvSecond).toBeInstanceOf(FakeGvWorker);
        expect(gvAttempts).toBe(2);

        let typstAttempts = 0;
        class FakeTypstWorker implements TypstNativeWorkerLike {
            postMessage(): void {}
            terminate(): void {}
            addEventListener(): void {}
            removeEventListener(): void {}
        }
        setTypstNativeWorkerImporterForTesting(async () => {
            typstAttempts += 1;
            if (typstAttempts === 1) throw new Error('transient worker chunk load error');
            return { default: FakeTypstWorker };
        });

        const typstFirst = await createDefaultTypstNativeWorker();
        expect(typstFirst).toBeNull();
        const typstSecond = await createDefaultTypstNativeWorker();
        expect(typstSecond).toBeInstanceOf(FakeTypstWorker);
        expect(typstAttempts).toBe(2);
    });
});
