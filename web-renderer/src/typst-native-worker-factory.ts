export interface TypstNativeWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

type TypstNativeWorkerConstructor = new () => TypstNativeWorkerLike;
type TypstNativeWorkerImporter = () => Promise<{ default?: unknown }>;

let cachedCtorPromise: Promise<TypstNativeWorkerConstructor | null> | null = null;
let importerOverrideForTesting: TypstNativeWorkerImporter | null = null;

export async function createDefaultTypstNativeWorker(): Promise<TypstNativeWorkerLike | null> {
    if (!cachedCtorPromise) {
        const importer = importerOverrideForTesting ?? (() => import('./typst-native-worker?worker'));
        const pending = Promise.resolve()
            .then(() => importer())
            .then(mod => {
                const ctor = typeof mod?.default === 'function'
                    ? (mod.default as unknown as TypstNativeWorkerConstructor)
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

export function setTypstNativeWorkerImporterForTesting(importer: TypstNativeWorkerImporter | null): void {
    importerOverrideForTesting = importer;
    cachedCtorPromise = null;
}

export function resetTypstNativeWorkerFactoryForTesting(): void {
    cachedCtorPromise = null;
    importerOverrideForTesting = null;
}
