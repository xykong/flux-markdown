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
    renderMermaidDiagrams,
    refreshThemeDependentDiagrams,
    renderGraphvizDiagrams,
    resetGraphvizWorkerForTesting,
    setMermaidRenderTimeoutForTesting,
} from '../src/diagram-engines';
import {
    renderTypstViaNative,
    setTypstNativeTimeoutForTesting,
    resetTypstNativeWorkerForTesting,
} from '../src/typst-native';
import type { TypstNativeWorkerLike } from '../src/typst-native-worker-factory';

function createStubTypstWorker(behavior: 'hang' | 'ok' | 'delayed-ok'): {
    worker: TypstNativeWorkerLike;
    terminated: () => boolean;
    posts: () => number;
} {
    let isTerminated = false;
    let postCount = 0;
    const listeners: Record<'message' | 'error', Set<EventListener>> = {
        message: new Set(),
        error: new Set(),
    };
    const worker: TypstNativeWorkerLike = {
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
            postCount += 1;
            const req = message as { id: number };
            if (behavior === 'hang') return;
            const delay = behavior === 'ok' ? 0 : 100;
            setTimeout(() => {
                if (isTerminated) return;
                const evt = {
                    data: { id: req.id, ok: true, svg: '<svg viewBox="0 0 20 10"><path d="M0 0h10"/></svg>' },
                } as unknown as Event;
                for (const fn of Array.from(listeners.message)) fn(evt);
            }, delay);
        },
    };
    return {
        worker,
        terminated: () => isTerminated,
        posts: () => postCount,
    };
}

describe('Round 54 Web Renderer regressions', () => {
    beforeEach(() => {
        document.body.innerHTML = '<div id="markdown-preview"></div>';
        mockMermaidInitialize.mockReset();
        mockMermaidRender.mockReset();
        setMermaidRenderTimeoutForTesting(15_000);
        setTypstNativeTimeoutForTesting(15_000);
        resetGraphvizWorkerForTesting();
        resetTypstNativeWorkerForTesting();
    });

    afterEach(() => {
        setMermaidRenderTimeoutForTesting(15_000);
        setTypstNativeTimeoutForTesting(15_000);
        resetGraphvizWorkerForTesting();
        resetTypstNativeWorkerForTesting();
        delete (globalThis as Record<string, unknown>).Worker;
    });

    test('F-01: Mermaid initial render and theme refresh honor bounded timeout and AbortSignal cancellation', async () => {
        const root = document.getElementById('markdown-preview')!;

        // 1. Initial render with hung mermaid.render settles promptly on timeout with owned .mermaid-error.
        root.innerHTML = '<div class="mermaid">graph TD\nA-->B</div>';
        mockMermaidRender.mockReturnValueOnce(new Promise(() => {}));
        const t0 = Date.now();
        await renderMermaidDiagrams([root], root, 'default', false, () => true, () => {}, undefined, {
            timeoutMs: 35,
        });
        expect(Date.now() - t0).toBeLessThan(1500);
        expect(root.querySelector('.mermaid-error')).not.toBeNull();
        expect(root.querySelector('.mermaid-error-message')?.textContent).toMatch(/timed out/i);

        // 2. Initial render aborts promptly on AbortSignal without mutating DOM.
        root.innerHTML = '<div class="mermaid">graph TD\nC-->D</div>';
        mockMermaidRender.mockReturnValueOnce(new Promise(() => {}));
        const ac = new AbortController();
        const renderPromise = renderMermaidDiagrams([root], root, 'default', false, () => true, () => {}, undefined, {
            signal: ac.signal,
            timeoutMs: 5000,
        });
        await new Promise(r => setTimeout(r, 10));
        ac.abort();
        await renderPromise;
        expect(root.querySelector('.mermaid-error')).toBeNull();
        expect(root.querySelector('svg')).toBeNull();

        // 3. Theme refresh with hung mermaid.render returns 'failed' on timeout and preserves previous SVG.
        root.innerHTML = '<div class="mermaid">graph TD\nE-->F</div>';
        mockMermaidRender.mockResolvedValueOnce({ svg: '<svg id="orig"><rect width="10" height="10"/></svg>' });
        await renderMermaidDiagrams([root], root, 'default', false, () => true, () => {});
        expect(root.querySelector('svg#orig')).not.toBeNull();

        mockMermaidRender.mockReturnValueOnce(new Promise(() => {}));
        const themeOutcome = await refreshThemeDependentDiagrams(root, 'dark', () => true, () => {}, undefined, {
            mermaidTimeoutMs: 35,
        });
        expect(themeOutcome).toBe('failed');
        expect(root.querySelector('svg#orig')).not.toBeNull();
        expect(root.querySelector('.diagram-theme-error')).not.toBeNull();

        // 4. Theme refresh aborts cleanly to 'stale' on AbortSignal.
        mockMermaidRender.mockReturnValueOnce(new Promise(() => {}));
        const themeAc = new AbortController();
        const themePromise = refreshThemeDependentDiagrams(root, 'default', () => true, () => {}, undefined, {
            signal: themeAc.signal,
            mermaidTimeoutMs: 5000,
        });
        await new Promise(r => setTimeout(r, 10));
        themeAc.abort();
        await expect(themePromise).resolves.toBe('stale');
    });

    test('F-02: Native Typst runs in terminateable Web Worker, terminates on timeout/abort, and fails cleanly when worker is unavailable', async () => {
        const hung = createStubTypstWorker('hang');
        const healthy = createStubTypstWorker('ok');
        const slow = createStubTypstWorker('delayed-ok');

        // 1. Timeout forcibly terminates the hung worker and next render recovers on a fresh worker.
        setTypstNativeTimeoutForTesting(35);
        const spawned = [hung.worker, healthy.worker];
        let idx = 0;
        (globalThis as Record<string, unknown>).Worker = function FakeTypstWorker() {
            return spawned[idx++];
        };
        await expect(renderTypstViaNative('a/b', () => true)).rejects.toThrow(/timed out/i);
        expect(hung.posts()).toBe(1);
        expect(hung.terminated()).toBe(true);

        setTypstNativeTimeoutForTesting(2000);
        const okHtml = await renderTypstViaNative('x + y', () => true);
        expect(okHtml).toContain('typst-native');
        expect(healthy.posts()).toBe(1);
        expect(healthy.terminated()).toBe(false);

        // 2. AbortSignal immediately terminates an in-flight worker without returning stale SVG.
        const ac = new AbortController();
        const abortedPromise = renderTypstViaNative('z^2', () => true, ac.signal, {
            workerFactory: () => slow.worker,
        });
        await new Promise(r => setTimeout(r, 10));
        ac.abort();
        await expect(abortedPromise).resolves.toBe('');
        expect(slow.terminated()).toBe(true);

        // 3. When no Web Worker can be constructed, native Typst rejects cleanly instead of blocking main thread.
        await expect(
            renderTypstViaNative('1 + 1', () => true, undefined, { workerFactory: () => null })
        ).rejects.toThrow(/worker unavailable/i);
    });

    test('F-03: Graphviz rejects cleanly with bounded .graphviz-error when Web Worker is unavailable instead of running synchronous main-thread WASM', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { a -> b; }</code></pre>';

        await renderGraphvizDiagrams([root], () => true, () => {}, root, false, undefined, {
            workerFactory: () => null,
            timeoutMs: 2000,
        });
        expect(root.querySelector('.graphviz-diagram')).toBeNull();
        const err = root.querySelector('.graphviz-error');
        expect(err).not.toBeNull();
        expect(err?.textContent).toMatch(/Web Worker/i);
    });

    test('F-04: Failed in-render theme reconciliation exposes failed/themeError/themePending status, rejects waitForRenderComplete, and recovers cleanly on retry', async () => {
        await import('../src/index');

        let resolveFirstMermaid!: (val: { svg: string }) => void;
        mockMermaidRender
            .mockImplementationOnce(() => new Promise<{ svg: string }>(res => { resolveFirstMermaid = res; }))
            .mockRejectedValueOnce(new Error('dark theme refresh failed'))
            .mockResolvedValueOnce({ svg: '<svg id="m-dark"><rect width="20" height="10"/></svg>' });

        const renderPromise = window.renderMarkdown('```mermaid\ngraph TD\nA-->B\n```', {
            context: 'app',
            theme: 'light',
            documentGeneration: 'doc-r54-f04',
            documentId: 'doc-r54-f04',
        });

        // Wait until first mermaid.render is in flight, then switch theme mid-render so reconciliation runs.
        await new Promise(r => setTimeout(r, 20));
        window.updateTheme('dark');
        resolveFirstMermaid({ svg: '<svg id="m-light"><rect width="20" height="10"/></svg>' });
        await renderPromise;

        const failedStatus = window.lastRenderStatus();
        expect(failedStatus.status).toBe('failed');
        expect(failedStatus.themePending).toBe(true);
        expect(failedStatus.themeError).toBe(true);
        await expect(window.waitForRenderComplete()).rejects.toThrow(/theme refresh failed/i);
        expect(document.querySelector('#markdown-preview svg#m-light')).not.toBeNull();
        expect(document.querySelector('#markdown-preview .diagram-theme-error')).not.toBeNull();

        // Successful retry via updateTheme restores completed status and clears themePending/themeError.
        window.updateTheme('dark');
        await expect(window.prepareExport()).resolves.toEqual({ status: 'ready' });
        const recoveredStatus = window.lastRenderStatus();
        expect(recoveredStatus.status).toBe('completed');
        expect(recoveredStatus.themePending).toBe(false);
        expect(recoveredStatus.themeError).toBe(false);
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
    });
});
