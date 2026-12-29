export interface GraphvizWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

type GraphvizWorkerConstructor = new () => GraphvizWorkerLike;
type GraphvizWorkerImporter = () => Promise<{ default?: unknown }>;

let cachedCtorPromise: Promise<GraphvizWorkerConstructor | null> | null = null;
let importerOverrideForTesting: GraphvizWorkerImporter | null = null;

export async function createDefaultGraphvizWorker(): Promise<GraphvizWorkerLike | null> {
    if (!cachedCtorPromise) {
        const importer = importerOverrideForTesting ?? (() => import('./graphviz-worker?worker'));
        const pending = Promise.resolve()
            .then(() => importer())
            .then(mod => {
                const ctor = typeof mod?.default === 'function'
                    ? (mod.default as unknown as GraphvizWorkerConstructor)
                    : null;
                if (!ctor && cachedCtorPromise === pending) {
                    cachedCtorPromise = null;
                }
                return ctor;
            })
            .catch(() => {
                if (cachedCtorPromise === pending) {
                    cachedCtorPromise = null;
                }
                return null;
            });
        cachedCtorPromise = pending;
    }
    const Ctor = await cachedCtorPromise;
    if (!Ctor) return null;
    try {
        return new Ctor();
    } catch {
        return null;
    }
}

export function setGraphvizWorkerImporterForTesting(importer: GraphvizWorkerImporter | null): void {
    importerOverrideForTesting = importer;
    cachedCtorPromise = null;
}

export function resetGraphvizWorkerFactoryForTesting(): void {
    cachedCtorPromise = null;
    importerOverrideForTesting = null;
}
