export interface GraphvizWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

type GraphvizWorkerConstructor = new () => GraphvizWorkerLike;
let cachedCtorPromise: Promise<GraphvizWorkerConstructor | null> | null = null;

export async function createDefaultGraphvizWorker(): Promise<GraphvizWorkerLike | null> {
    if (!cachedCtorPromise) {
        cachedCtorPromise = import('./graphviz-worker?worker')
            .then(mod => (typeof mod.default === 'function' ? (mod.default as unknown as GraphvizWorkerConstructor) : null))
            .catch(() => null);
    }
    const Ctor = await cachedCtorPromise;
    if (!Ctor) return null;
    try {
        return new Ctor();
    } catch {
        return null;
    }
}

export function resetGraphvizWorkerFactoryForTesting(): void {
    cachedCtorPromise = null;
}
