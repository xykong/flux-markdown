export interface TypstNativeWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

type TypstNativeWorkerConstructor = new () => TypstNativeWorkerLike;
type TypstNativeWorkerImporter = () => Promise<{ default?: unknown }>;

interface InflightTypstImport {
    promise: Promise<TypstNativeWorkerConstructor | null>;
    waiters: number;
    abandoned: boolean;
}

let cachedCtor: TypstNativeWorkerConstructor | null = null;
let inflightImport: InflightTypstImport | null = null;
let importerOverrideForTesting: TypstNativeWorkerImporter | null = null;

export interface CreateDefaultTypstWorkerOptions {
    signal?: AbortSignal;
    isAlive?: () => boolean;
}

export async function createDefaultTypstNativeWorker(
    options?: CreateDefaultTypstWorkerOptions
): Promise<TypstNativeWorkerLike | null> {
    const isCallerAlive = (): boolean =>
        !options?.signal?.aborted && (options?.isAlive ? options.isAlive() : true);
    if (!isCallerAlive()) return null;

    let Ctor: TypstNativeWorkerConstructor | null;
    if (cachedCtor) {
        Ctor = cachedCtor;
    } else {
        // R63 W-F08: Evict stalled module imports once their last active waiter expires/aborts
        // so subsequent jobs can retry cleanly and late abandoned resolutions neither overwrite
        // `cachedCtor` nor instantiate workers for expired callers.
        if (!inflightImport) {
            const importer = importerOverrideForTesting ?? (() => import('./typst-native-worker?worker'));
            const entry: InflightTypstImport = {
                promise: undefined as unknown as Promise<TypstNativeWorkerConstructor | null>,
                waiters: 0,
                abandoned: false,
            };
            const pending = Promise.resolve()
                .then(() => importer())
                .then(mod => {
                    const ctor = typeof mod?.default === 'function'
                        ? (mod.default as unknown as TypstNativeWorkerConstructor)
                        : null;
                    if (ctor && !entry.abandoned && inflightImport === entry) {
                        cachedCtor = ctor;
                        inflightImport = null;
                    } else if (!ctor && inflightImport === entry) {
                        inflightImport = null;
                    }
                    return ctor;
                })
                .catch(() => {
                    if (inflightImport === entry) inflightImport = null;
                    return null;
                });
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
        Ctor = await new Promise<TypstNativeWorkerConstructor | null>(resolve => {
            const onAbort = () => {
                releaseWaiter(true);
                resolve(null);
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
                () => {
                    if (signal) signal.removeEventListener('abort', onAbort);
                    releaseWaiter(false);
                    resolve(null);
                }
            );
        });
    }
    if (!Ctor || !isCallerAlive()) return null;
    try {
        return new Ctor();
    } catch {
        return null;
    }
}

export function setTypstNativeWorkerImporterForTesting(importer: TypstNativeWorkerImporter | null): void {
    importerOverrideForTesting = importer;
    cachedCtor = null;
    if (inflightImport) inflightImport.abandoned = true;
    inflightImport = null;
}

export function resetTypstNativeWorkerFactoryForTesting(): void {
    cachedCtor = null;
    if (inflightImport) inflightImport.abandoned = true;
    inflightImport = null;
    importerOverrideForTesting = null;
}
