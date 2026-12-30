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

interface InflightGraphvizImport {
    promise: Promise<GraphvizWorkerConstructor>;
    waiters: number;
    abandoned: boolean;
}

let cachedCtor: GraphvizWorkerConstructor | null = null;
let inflightImport: InflightGraphvizImport | null = null;
let importerOverrideForTesting: GraphvizWorkerImporter | null = null;

export interface CreateDefaultGraphvizWorkerOptions {
    signal?: AbortSignal;
    isAlive?: () => boolean;
}

export async function createDefaultGraphvizWorkerWithResult(
    options?: CreateDefaultGraphvizWorkerOptions
): Promise<GraphvizWorkerCreateResult> {
    const isCallerAlive = (): boolean =>
        !options?.signal?.aborted && (options?.isAlive ? options.isAlive() : true);
    if (!isCallerAlive()) {
        return { worker: null, reason: 'unsupported' };
    }

    let Ctor: GraphvizWorkerConstructor;
    if (cachedCtor) {
        Ctor = cachedCtor;
    } else {
        // R63 W-F08: Track live waiters on an in-flight module import so once every waiter
        // times out or cancels, the stalled import is evicted from `inflightImport` and the
        // next render gets a fresh acquisition attempt; late resolutions from abandoned imports
        // neither overwrite `cachedCtor` nor construct disposable workers for expired callers.
        if (!inflightImport) {
            const importer = importerOverrideForTesting ?? (() => import('./graphviz-worker?worker'));
            const entry: InflightGraphvizImport = {
                promise: undefined as unknown as Promise<GraphvizWorkerConstructor>,
                waiters: 0,
                abandoned: false,
            };
            const pending = Promise.resolve()
                .then(() => importer())
                .then(mod => {
                    const ctor = typeof mod?.default === 'function'
                        ? (mod.default as unknown as GraphvizWorkerConstructor)
                        : null;
                    if (!ctor) {
                        if (inflightImport === entry) inflightImport = null;
                        throw new Error('Graphviz worker module did not export a Worker constructor');
                    }
                    if (!entry.abandoned && inflightImport === entry) {
                        cachedCtor = ctor;
                        inflightImport = null;
                    }
                    return ctor;
                })
                .catch(err => {
                    if (inflightImport === entry) inflightImport = null;
                    throw err instanceof Error ? err : new Error(String(err));
                });
            // Prevent unhandled rejection noise if callers inspect the promise asynchronously.
            pending.catch(() => {});
            entry.promise = pending;
            inflightImport = entry;
        }
        const entry = inflightImport;
        entry.waiters++;
        let released = false;
        const releaseWaiter = (forAbort: boolean): void => {
            if (released) return;
            released = true;
            entry.waiters = Math.max(0, entry.waiters - 1);
            if (forAbort && entry.waiters === 0) {
                entry.abandoned = true;
                if (inflightImport === entry) {
                    inflightImport = null;
                }
            }
        };
        const signal = options?.signal;
        try {
            Ctor = await new Promise<GraphvizWorkerConstructor>((resolve, reject) => {
                const onAbort = () => {
                    releaseWaiter(true);
                    reject(new Error('Graphviz worker acquisition aborted'));
                };
                if (signal) {
                    if (signal.aborted) {
                        onAbort();
                        return;
                    }
                    signal.addEventListener('abort', onAbort, { once: true });
                }
                entry.promise.then(
                    ctor => {
                        if (signal) signal.removeEventListener('abort', onAbort);
                        releaseWaiter(false);
                        resolve(ctor);
                    },
                    err => {
                        if (signal) signal.removeEventListener('abort', onAbort);
                        releaseWaiter(false);
                        reject(err);
                    }
                );
            });
        } catch (err) {
            if (!isCallerAlive()) {
                return { worker: null, reason: 'unsupported' };
            }
            return {
                worker: null,
                reason: 'load-error',
                error: err instanceof Error ? err : new Error(String(err)),
            };
        }
    }
    if (!isCallerAlive()) {
        return { worker: null, reason: 'unsupported' };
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

export async function createDefaultGraphvizWorker(
    options?: CreateDefaultGraphvizWorkerOptions
): Promise<GraphvizWorkerLike | null> {
    const result = await createDefaultGraphvizWorkerWithResult(options);
    return result.worker;
}

export function setGraphvizWorkerImporterForTesting(importer: GraphvizWorkerImporter | null): void {
    importerOverrideForTesting = importer;
    cachedCtor = null;
    if (inflightImport) inflightImport.abandoned = true;
    inflightImport = null;
}

export function resetGraphvizWorkerFactoryForTesting(): void {
    cachedCtor = null;
    if (inflightImport) inflightImport.abandoned = true;
    inflightImport = null;
    importerOverrideForTesting = null;
}
