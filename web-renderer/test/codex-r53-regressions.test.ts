import {
    renderGraphvizDiagrams,
    renderTypstDiagrams,
    resetGraphvizWorkerForTesting,
    GRAPHVIZ_SYNC_FALLBACK_BUDGET,
} from '../src/diagram-engines';
import type { GraphvizWorkerLike } from '../src/graphviz-worker-factory';
import {
    beginReadingRender,
    finishReadingRender,
    recordReadingJump,
    resetReadingHistory,
} from '../src/reading-state';

function createStubGraphvizWorker(behavior: 'hang' | 'ok' | 'delayed-ok'): {
    worker: GraphvizWorkerLike;
    terminated: () => boolean;
    postCount: () => number;
} {
    let isTerminated = false;
    let posts = 0;
    const listeners: Record<'message' | 'error', Set<EventListener>> = {
        message: new Set(),
        error: new Set(),
    };
    const worker: GraphvizWorkerLike = {
        addEventListener(type, listener) {
            listeners[type].add(listener);
        },
        removeEventListener(type, listener) {
            listeners[type].delete(listener);
        },
        terminate() {
            isTerminated = true;
        },
        postMessage(message: unknown) {
            posts += 1;
            const req = message as { id: number; src: string };
            if (behavior === 'hang') {
                return;
            }
            const deliver = () => {
                if (isTerminated) return;
                const evt = { data: { id: req.id, ok: true, svg: '<svg width="10" height="10"><g></g></svg>' } } as unknown as Event;
                for (const fn of Array.from(listeners.message)) fn(evt);
            };
            if (behavior === 'ok') {
                setTimeout(deliver, 0);
            } else {
                setTimeout(deliver, 80);
            }
        },
    };
    return {
        worker,
        terminated: () => isTerminated,
        postCount: () => posts,
    };
}

describe('Round 53 Web Renderer regressions', () => {
    beforeEach(() => {
        document.body.innerHTML = '<div id="markdown-preview"></div>';
        window.scrollBy = jest.fn();
        resetGraphvizWorkerForTesting();
        resetReadingHistory();
    });

    afterEach(() => {
        resetGraphvizWorkerForTesting();
        jest.restoreAllMocks();
        delete (globalThis as Record<string, unknown>).Worker;
    });

    test('F-01: default Graphviz path uses interruptible Web Worker, terminates on deadline/abort, and spawns fresh worker', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { a -> b; }</code></pre>';

        const hung = createStubGraphvizWorker('hang');
        const healthy = createStubGraphvizWorker('ok');
        const spawned = [hung.worker, healthy.worker];
        let spawnIdx = 0;

        // Install global Worker so the default non-dotExecutor path executes through the worker!
        (globalThis as Record<string, unknown>).Worker = function FakeWorker() {
            return spawned[spawnIdx++];
        };

        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            timeoutMs: 30,
        });
        expect(hung.postCount()).toBe(1);
        expect(hung.terminated()).toBe(true);
        expect(root.querySelector('.graphviz-error')).not.toBeNull();

        // Next healthy render spawns a fresh worker and renders SVG cleanly.
        root.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { x -> y; }</code></pre>';
        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            timeoutMs: 2000,
        });
        expect(healthy.postCount()).toBe(1);
        expect(healthy.terminated()).toBe(false);
        expect(root.querySelector('.graphviz-diagram svg')).not.toBeNull();

        // AbortSignal immediately terminates a slow worker without mounting error or stale SVG.
        const slow = createStubGraphvizWorker('delayed-ok');
        root.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { m -> n; }</code></pre>';
        const controller = new AbortController();
        const p = renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            signal: controller.signal,
            timeoutMs: 5000,
            workerFactory: () => slow.worker,
        });
        await new Promise(r => setTimeout(r, 10));
        controller.abort();
        await p;
        expect(slow.terminated()).toBe(true);
        expect(root.querySelector('.graphviz-diagram')).toBeNull();
        expect(root.querySelector('.graphviz-error')).toBeNull();
    });

    test('F-01: unavailable Graphviz worker fails closed with bounded error instead of main-thread WASM', async () => {
        const root = document.getElementById('markdown-preview')!;
        const edges = Array.from({ length: GRAPHVIZ_SYNC_FALLBACK_BUDGET.maxEdgeOps + 5 }, (_, i) => `n${i} -> n${i + 1};`).join('\n');
        root.innerHTML = `<pre class="hljs"><code class="language-dot">digraph {\n${edges}\n}</code></pre>`;

        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            timeoutMs: 2000,
            workerFactory: () => null,
        });
        expect(root.querySelector('.graphviz-error')).not.toBeNull();
        expect(root.querySelector('.graphviz-diagram')).toBeNull();
    });

    test('F-02: Typst abort signal acts as a publication fence even when isCurrent() remains true', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<div class="typst-placeholder" data-typst-id="t1"></div>';
        const sources = new Map<string, string>([['t1', '$x^2 + y^2 = z^2$']]);

        // Pre-aborted signal must not mount empty blocks or error nodes.
        const ac1 = new AbortController();
        ac1.abort();
        await renderTypstDiagrams([root], root, 'quicklook', false, () => true, () => {}, undefined, {
            signal: ac1.signal,
            typstSources: sources,
        });
        expect(root.querySelector('.typst-placeholder')).not.toBeNull();
        expect(root.querySelector('.typst-error')).toBeNull();
        expect(root.querySelector('.typst-math-block')).toBeNull();

        // Mid-flight abort during transpilation with isCurrent() === true must leave placeholder intact.
        const ac2 = new AbortController();
        const runPromise = renderTypstDiagrams([root], root, 'quicklook', false, () => true, () => {}, undefined, {
            signal: ac2.signal,
            typstSources: sources,
        });
        ac2.abort();
        await runPromise;
        expect(root.querySelector('.typst-placeholder')).not.toBeNull();
        expect(root.querySelector('.typst-error')).toBeNull();
        expect(root.querySelector('.typst-math-block')).toBeNull();
    });

    test('F-03: provisional local identity preserves anchor on same-file reload while anonymous renders stay isolated', async () => {
        const scrollCalls: Array<ScrollToOptions> = [];
        window.scrollTo = jest.fn((opts?: ScrollToOptions | number) => {
            if (typeof opts === 'object' && opts) {
                scrollCalls.push(opts);
                Object.defineProperty(window, 'scrollY', { value: opts.top ?? 0, configurable: true });
            }
        }) as unknown as typeof window.scrollTo;

        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<h1 id="intro">Intro</h1><p>Para 1</p><h2 id="target-sec">Target Section</h2><p>Body</p>';
        const targetEl = root.querySelector('#target-sec') as HTMLElement;
        jest.spyOn(targetEl, 'getBoundingClientRect').mockReturnValue({
            top: 90, bottom: 130, left: 0, right: 400, width: 400, height: 40, x: 0, y: 90, toJSON: () => ({}),
        });
        for (const el of Array.from(root.children) as HTMLElement[]) {
            if (el !== targetEl) {
                jest.spyOn(el, 'getBoundingClientRect').mockReturnValue({
                    top: -200, bottom: -160, left: 0, right: 400, width: 400, height: 40, x: 0, y: -200, toJSON: () => ({}),
                });
            }
        }
        Object.defineProperty(window, 'scrollY', { value: 320, configurable: true });

        // 1. First render with provisional localIdentity (no native documentId yet).
        const firstAnchor = beginReadingRender(undefined, { localIdentity: 'app:file:///docs/a.md' });
        expect(firstAnchor).toBeUndefined();
        finishReadingRender();

        // Record a local reading jump on provisional document A.
        recordReadingJump(
            { id: 'intro', hash: 'h1', index: 0, top: 0, scrollY: 0, zoom: 1 },
            { id: 'target-sec', hash: 'h2', index: 2, top: 40, scrollY: 320, zoom: 1 }
        );

        // 2. Reload SAME provisional document -> must capture anchor (NOT discard it)!
        const preserved = beginReadingRender(undefined, { localIdentity: 'app:file:///docs/a.md' });
        expect(preserved).toBeDefined();
        expect(preserved?.id).toBe('target-sec');
        finishReadingRender(undefined, preserved);

        // 3. Switch to distinct anonymous document -> must reset scroll to top and clear anchor!
        scrollCalls.length = 0;
        const switched = beginReadingRender(undefined, { localIdentity: 'app:anonymous:2' });
        expect(switched).toBeUndefined();
        expect(scrollCalls.some(c => c.top === 0 && c.left === 0)).toBe(true);
        finishReadingRender();
    });

    test('F-03: two metadata-less window.renderMarkdown calls receive distinct identities and do not share scroll/history', async () => {
        const scrollCalls: Array<ScrollToOptions> = [];
        window.scrollTo = jest.fn((opts?: ScrollToOptions | number) => {
            if (typeof opts === 'object' && opts) {
                scrollCalls.push(opts);
                Object.defineProperty(window, 'scrollY', { value: opts.top ?? 0, configurable: true });
            }
        }) as unknown as typeof window.scrollTo;

        await import('../src/index');
        await window.renderMarkdown('# Doc One\n\nParagraph one.');
        Object.defineProperty(window, 'scrollY', { value: 240, configurable: true });
        scrollCalls.length = 0;

        await window.renderMarkdown('# Doc Two\n\nParagraph two.');
        expect(scrollCalls.some(c => c.top === 0 && c.left === 0)).toBe(true);
    });
});
