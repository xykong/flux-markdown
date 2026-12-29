export interface TypstNativeWorkerLike {
    postMessage(message: unknown): void;
    terminate(): void;
    addEventListener(type: 'message' | 'error', listener: EventListener): void;
    removeEventListener(type: 'message' | 'error', listener: EventListener): void;
}

type TypstNativeWorkerConstructor = new () => TypstNativeWorkerLike;
let cachedCtorPromise: Promise<TypstNativeWorkerConstructor | null> | null = null;

export async function createDefaultTypstNativeWorker(): Promise<TypstNativeWorkerLike | null> {
    if (!cachedCtorPromise) {
        cachedCtorPromise = import('./typst-native-worker?worker')
            .then(mod => (typeof mod.default === 'function' ? (mod.default as unknown as TypstNativeWorkerConstructor) : null))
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

export function resetTypstNativeWorkerFactoryForTesting(): void {
    cachedCtorPromise = null;
}
