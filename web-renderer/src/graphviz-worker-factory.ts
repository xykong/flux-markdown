export interface GraphvizWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

export type GraphvizWorkerCreateResult =
    | { worker: GraphvizWorkerLike; reason: 'ok' }
    | { worker: null; reason: 'load-error' | 'unsupported'; error?: Error };

type GraphvizWorkerConstructor = new () => GraphvizWorkerLike;
type GraphvizWorkerImporter = () => Promise<{ default?: unknown }>;

let cachedCtorPromise: Promise<GraphvizWorkerConstructor> | null = null;
let importerOverrideForTesting: GraphvizWorkerImporter | null = null;

export async function createDefaultGraphvizWorkerWithResult(): Promise<GraphvizWorkerCreateResult> {
    if (!cachedCtorPromise) {
        const importer = importerOverrideForTesting ?? (() => import('./graphviz-worker?worker'));
        const pending = Promise.resolve()
            .then(() => importer())
            .then(mod => {
                const ctor = typeof mod?.default === 'function'
                    ? (mod.default as unknown as GraphvizWorkerConstructor)
                    : null;
                if (!ctor) {
                    if (cachedCtorPromise === pending) cachedCtorPromise = null;
                    throw new Error('Graphviz worker module did not export a Worker constructor');
                }
                return ctor;
            })
            .catch(err => {
                if (cachedCtorPromise === pending) cachedCtorPromise = null;
                throw err instanceof Error ? err : new Error(String(err));
            });
        // Prevent unhandled rejection noise if callers inspect the promise asynchronously.
        pending.catch(() => {});
        cachedCtorPromise = pending;
    }
    let Ctor: GraphvizWorkerConstructor;
    try {
        Ctor = await cachedCtorPromise;
    } catch (err) {
        return {
            worker: null,
            reason: 'load-error',
            error: err instanceof Error ? err : new Error(String(err)),
        };
    }
    try {
        return { worker: new Ctor(), reason: 'ok' };
    } catch (err) {
        const error = err instanceof Error ? err : new Error(String(err));
        if (typeof Worker === 'undefined' || error instanceof ReferenceError) {
            return { worker: null, reason: 'unsupported', error };
        }
        return { worker: null, reason: 'load-error', error };
    }
}

export async function createDefaultGraphvizWorker(): Promise<GraphvizWorkerLike | null> {
    const result = await createDefaultGraphvizWorkerWithResult();
    return result.worker;
}

export function setGraphvizWorkerImporterForTesting(importer: GraphvizWorkerImporter | null): void {
    importerOverrideForTesting = importer;
    cachedCtorPromise = null;
}

export function resetGraphvizWorkerFactoryForTesting(): void {
    cachedCtorPromise = null;
    importerOverrideForTesting = null;
}
