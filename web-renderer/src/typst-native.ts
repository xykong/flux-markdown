import mathFontUrl from './assets/typst/NewCMMath-Regular.otf?url';
import textFontUrl from './assets/typst/NewCM10-Regular.otf?url';
import compilerWasmUrl from '@myriaddreamin/typst-ts-web-compiler/wasm?url';
import rendererWasmUrl from '@myriaddreamin/typst-ts-renderer/wasm?url';
import { sanitizeDiagramHTML } from './safe-html';
import {
    createDefaultTypstNativeWorker,
    resetTypstNativeWorkerFactoryForTesting,
    type TypstNativeWorkerLike,
} from './typst-native-worker-factory';

interface TypstNativeSlot {
    id: number;
    retired: boolean;
    worker: TypstNativeWorkerLike | null;
    workerPromise: Promise<TypstNativeWorkerLike | null> | null;
    queue: Promise<unknown>;
    activeJob: { isCurrent: () => boolean; retire: () => void } | null;
}

const DEFAULT_NATIVE_TYPST_TIMEOUT_MS = 15_000;
let nativeTypstTimeoutMs = DEFAULT_NATIVE_TYPST_TIMEOUT_MS;
let nextSlotId = 0;
let nextWorkerReqId = 0;

function createSlot(): TypstNativeSlot {
    return {
        id: ++nextSlotId,
        retired: false,
        worker: null,
        workerPromise: null,
        queue: Promise.resolve(),
        activeJob: null,
    };
}

let activeSlot: TypstNativeSlot = createSlot();

/** Allows regression tests to exercise bounded native Typst timeouts deterministically (W12-03). */
export function setTypstNativeTimeoutForTesting(timeoutMs: number): void {
    nativeTypstTimeoutMs = Math.max(1, timeoutMs);
}

/** Terminates any cached native Typst worker and resets slot state for isolated tests. */
export function resetTypstNativeWorkerForTesting(): void {
    retireSlot(activeSlot);
    resetTypstNativeWorkerFactoryForTesting();
}

class TypstCancelledError extends Error {
    constructor() {
        super('Typst native render superseded');
        this.name = 'TypstCancelledError';
    }
}

export class TypstTimeoutError extends Error {
    constructor() {
        super('Typst native render timed out');
        this.name = 'TypstTimeoutError';
    }
}

/**
 * Distinct error for Typst compiler diagnostics so callers NEVER silently fall back to
 * lossy tex2typst transpilation when the Typst compiler explicitly rejected the source (W6-03).
 */
export class TypstCompileError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'TypstCompileError';
    }
}

function resolveWorkerAssetUrl(rawUrl: string): string {
    if (!rawUrl || /^[a-z][a-z0-9+.-]*:/i.test(rawUrl)) {
        return rawUrl;
    }
    try {
        const base = (typeof document !== 'undefined' && document.baseURI)
            || (typeof window !== 'undefined' && window.location?.href)
            || '';
        if (base) {
            return new URL(rawUrl, base).href;
        }
    } catch {
        // Fall back to the raw asset string if base resolution is unavailable.
    }
    return rawUrl;
}

function terminateWorkerSafe(worker: TypstNativeWorkerLike | null): void {
    if (!worker) return;
    try {
        worker.terminate();
    } catch {
        // Ignore teardown errors on already-closed workers.
    }
}

function retireSlot(slot: TypstNativeSlot): void {
    if (slot.retired) return;
    slot.retired = true;
    const oldWorker = slot.worker;
    slot.worker = null;
    slot.workerPromise = null;
    terminateWorkerSafe(oldWorker);
    const job = slot.activeJob;
    slot.activeJob = null;
    if (activeSlot === slot) {
        activeSlot = createSlot();
    }
    job?.retire();
}

function acquireSlotWorker(
    slot: TypstNativeSlot,
    workerFactory?: () => TypstNativeWorkerLike | null | Promise<TypstNativeWorkerLike | null>,
    shouldDiscard?: () => boolean,
    acquireSignal?: AbortSignal
): Promise<TypstNativeWorkerLike | null> {
    if (workerFactory) {
        return Promise.resolve().then(() => workerFactory()).then(
            worker => {
                if (slot.retired || shouldDiscard?.()) {
                    terminateWorkerSafe(worker);
                    return null;
                }
                return worker;
            },
            () => null
        );
    }
    if (slot.worker) {
        return Promise.resolve(slot.worker);
    }
    if (!slot.workerPromise) {
        const created = createDefaultTypstNativeWorker({
            signal: acquireSignal,
            isAlive: () => !slot.retired && !(shouldDiscard?.()),
        }).then(
            worker => {
                if (slot.retired || shouldDiscard?.()) {
                    terminateWorkerSafe(worker);
                    if (!slot.retired && slot.workerPromise === created) {
                        slot.workerPromise = null;
                    }
                    return null;
                }
                if (!worker) {
                    if (slot.workerPromise === created) {
                        slot.workerPromise = null;
                    }
                    return null;
                }
                slot.worker = worker;
                return worker;
            },
            () => {
                if (!slot.retired && slot.workerPromise === created) {
                    slot.workerPromise = null;
                }
                return null;
            }
        );
        slot.workerPromise = created;
    }
    return slot.workerPromise;
}

export interface RenderTypstNativeOptions {
    workerFactory?: () => TypstNativeWorkerLike | null | Promise<TypstNativeWorkerLike | null>;
    timeoutMs?: number;
}

/**
 * Render a Typst math block natively to sanitized SVG via an interruptible Web Worker hosting
 * typst.ts WASM. Used only in Host App context where full fidelity is desired.
 *
 * Each worker slot runs jobs sequentially while enforcing a hard deadline and generation/abort
 * fence. On timeout, abort, or supersession, the active worker is forcibly terminated via
 * `worker.terminate()` so synchronous WASM compilation can never block the WebKit main thread
 * or outlive its budget (W12-03, R54 W-02). Never falls back to uninterruptible main-thread WASM.
 */
export async function renderTypstViaNative(
    typstCode: string,
    isCurrent: () => boolean = () => true,
    signal?: AbortSignal,
    options?: RenderTypstNativeOptions
): Promise<string> {
    if (!isCurrent() || signal?.aborted) return '';

    // If the currently running job on the active slot is already superseded, immediately retire
    // and terminate that stalled worker so the newest job starts cleanly on a fresh worker (W12-03).
    if (activeSlot.activeJob && !activeSlot.activeJob.isCurrent()) {
        retireSlot(activeSlot);
    }

    const slot = activeSlot;
    const checkAlive = (): boolean => !slot.retired && isCurrent() && !signal?.aborted;

    const operation = slot.queue.then(async (): Promise<string> => {
        if (!checkAlive()) return '';

        let retiredEarly = false;
        let retireWaiters: Array<() => void> = [];
        const notifyRetired = (): void => {
            if (retiredEarly) return;
            retiredEarly = true;
            const callbacks = retireWaiters;
            retireWaiters = [];
            for (const cb of callbacks) cb();
        };

        const jobHandle = {
            isCurrent: () => isCurrent() && !signal?.aborted,
            retire: notifyRetired,
        };
        slot.activeJob = jobHandle;

        const onSignalAbort = (): void => {
            retireSlot(slot);
        };
        signal?.addEventListener('abort', onSignalAbort, { once: true });

        const effectiveTimeoutMs =
            options?.timeoutMs !== undefined && Number.isFinite(options.timeoutMs) && options.timeoutMs > 0
                ? Math.min(options.timeoutMs, nativeTypstTimeoutMs)
                : nativeTypstTimeoutMs;
        const deadlineAt = Date.now() + Math.max(1, effectiveTimeoutMs);
        let customWorker: TypstNativeWorkerLike | null = null;

        const awaitWithDeadline = <T>(start: () => Promise<T>): Promise<T> => {
            if (retiredEarly || !checkAlive()) {
                return Promise.reject(new TypstCancelledError());
            }
            const remainingMs = deadlineAt - Date.now();
            if (remainingMs <= 0) {
                retireSlot(slot);
                return Promise.reject(new TypstTimeoutError());
            }
            let promise: Promise<T>;
            try {
                promise = start();
            } catch (syncErr) {
                return Promise.reject(syncErr);
            }
            const postRemainingMs = deadlineAt - Date.now();
            if (retiredEarly || !checkAlive()) {
                void promise.catch(() => {});
                return Promise.reject(new TypstCancelledError());
            }
            if (postRemainingMs <= 0) {
                void promise.catch(() => {});
                retireSlot(slot);
                return Promise.reject(new TypstTimeoutError());
            }
            return new Promise<T>((resolve, reject) => {
                let settled = false;
                const cleanup = (): void => {
                    clearTimeout(timer);
                    const idx = retireWaiters.indexOf(onRetire);
                    if (idx >= 0) retireWaiters.splice(idx, 1);
                };
                const onRetire = (): void => {
                    if (settled) return;
                    settled = true;
                    cleanup();
                    reject(new TypstCancelledError());
                };
                const timer = setTimeout(() => {
                    if (settled) return;
                    settled = true;
                    cleanup();
                    retireSlot(slot);
                    reject(new TypstTimeoutError());
                }, postRemainingMs);
                retireWaiters.push(onRetire);
                promise.then(
                    value => {
                        if (settled) return;
                        settled = true;
                        cleanup();
                        resolve(value);
                    },
                    err => {
                        if (settled) return;
                        settled = true;
                        cleanup();
                        reject(err);
                    }
                );
            });
        };

        try {
            let worker: TypstNativeWorkerLike | null;
            try {
                let acquireSettled = false;
                const acquireController = typeof AbortController === 'function' ? new AbortController() : undefined;
                try {
                    worker = await awaitWithDeadline(() =>
                        acquireSlotWorker(
                            slot,
                            options?.workerFactory,
                            () => acquireSettled || !checkAlive(),
                            acquireController?.signal
                        )
                    );
                } finally {
                    acquireSettled = true;
                    acquireController?.abort();
                }
            } catch (error) {
                if (error instanceof TypstCancelledError || !isCurrent() || signal?.aborted) return '';
                throw error;
            }
            if (options?.workerFactory) {
                customWorker = worker;
            }
            if (!checkAlive()) {
                terminateWorkerSafe(customWorker);
                customWorker = null;
                return '';
            }
            if (!worker) {
                throw new Error('Native Typst Web Worker unavailable');
            }

            // Place the closing `$` on its own line so a trailing `// line comment` in the
            // Typst fence can never swallow the closing math delimiter (W7-09).
            const mainContent = `#set page(width: auto, height: auto, margin: 0pt)\n$ ${typstCode}\n$`;
            const reqId = ++nextWorkerReqId;
            const resolvedMathFont = resolveWorkerAssetUrl(mathFontUrl);
            const resolvedTextFont = resolveWorkerAssetUrl(textFontUrl);
            const resolvedCompilerWasm = resolveWorkerAssetUrl(compilerWasmUrl);
            const resolvedRendererWasm = resolveWorkerAssetUrl(rendererWasmUrl);

            let svg: string;
            try {
                svg = await new Promise<string>((resolve, reject) => {
                    let settled = false;
                    let timer: ReturnType<typeof setTimeout> | undefined;
                    let livenessPoll: ReturnType<typeof setInterval> | undefined;

                    const cleanup = (terminateActive: boolean): void => {
                        if (timer !== undefined) {
                            clearTimeout(timer);
                            timer = undefined;
                        }
                        if (livenessPoll !== undefined) {
                            clearInterval(livenessPoll);
                            livenessPoll = undefined;
                        }
                        const idx = retireWaiters.indexOf(onRetire);
                        if (idx >= 0) retireWaiters.splice(idx, 1);
                        worker!.removeEventListener('message', onMessage);
                        worker!.removeEventListener('error', onError);
                        if (terminateActive) {
                            if (customWorker) {
                                terminateWorkerSafe(customWorker);
                                customWorker = null;
                            }
                            retireSlot(slot);
                        } else if (customWorker) {
                            terminateWorkerSafe(customWorker);
                            customWorker = null;
                        }
                    };

                    const onRetire = (): void => {
                        if (settled) return;
                        settled = true;
                        cleanup(true);
                        reject(new TypstCancelledError());
                    };

                    const onMessage: EventListener = (evt: Event) => {
                        if (settled) return;
                        const data = (evt as MessageEvent<{
                            id?: number;
                            ok?: boolean;
                            svg?: string;
                            error?: string;
                            errorKind?: 'compile' | 'runtime';
                        }>).data;
                        if (!data || data.id !== reqId) return;
                        settled = true;
                        const stillLive = checkAlive();
                        if (!stillLive) {
                            cleanup(true);
                            reject(new TypstCancelledError());
                            return;
                        }
                        if (Date.now() >= deadlineAt) {
                            cleanup(true);
                            reject(new TypstTimeoutError());
                            return;
                        }
                        if (data.ok && typeof data.svg === 'string') {
                            cleanup(false);
                            resolve(data.svg);
                        } else if (data.errorKind === 'compile') {
                            cleanup(false);
                            reject(new TypstCompileError(data.error || 'Typst compile error'));
                        } else {
                            // Runtime/WASM failure: tear down this worker so the next render gets a clean worker.
                            cleanup(true);
                            reject(new Error(data.error || 'Typst native worker failed'));
                        }
                    };

                    const onError: EventListener = (evt: Event) => {
                        if (settled) return;
                        settled = true;
                        cleanup(true);
                        const msg = (evt as ErrorEvent).message || 'Typst native worker error';
                        reject(new Error(msg));
                    };

                    const remainingMs = deadlineAt - Date.now();
                    if (retiredEarly || !checkAlive()) {
                        cleanup(true);
                        reject(new TypstCancelledError());
                        return;
                    }
                    if (remainingMs <= 0) {
                        cleanup(true);
                        reject(new TypstTimeoutError());
                        return;
                    }

                    worker!.addEventListener('message', onMessage);
                    worker!.addEventListener('error', onError);
                    retireWaiters.push(onRetire);
                    timer = setTimeout(() => {
                        if (settled) return;
                        settled = true;
                        cleanup(true);
                        reject(new TypstTimeoutError());
                    }, remainingMs);
                    livenessPoll = setInterval(() => {
                        if (!settled && !checkAlive()) {
                            onRetire();
                        }
                    }, 25);

                    try {
                        worker!.postMessage({
                            id: reqId,
                            mainContent,
                            mathFontUrl: resolvedMathFont,
                            textFontUrl: resolvedTextFont,
                            compilerWasmUrl: resolvedCompilerWasm,
                            rendererWasmUrl: resolvedRendererWasm,
                        });
                    } catch (postErr) {
                        if (!settled) {
                            settled = true;
                            cleanup(true);
                            reject(postErr instanceof Error ? postErr : new Error(String(postErr)));
                        }
                    }
                });
            } catch (error) {
                if (error instanceof TypstCancelledError || !isCurrent() || signal?.aborted) return '';
                throw error;
            }
            if (!checkAlive()) return '';

            // Typst includes a global `svg { fill: none }` stylesheet and an
            // invisible HTML selection layer. Keep this static SVG independent
            // of global page styles and free of hidden overlay text.
            // Parse via HTML template (not strict XML DOMParser) so non-XML attribute
            // values inside `<foreignObject>` never trigger `<parsererror>` (W6-04).
            let graphic = svg;
            const tpl = document.createElement('template');
            tpl.innerHTML = svg;
            const svgEl = tpl.content.querySelector('svg');
            if (svgEl) {
                svgEl.querySelectorAll('style, foreignObject, foreignobject').forEach(el => el.remove());
                graphic = svgEl.outerHTML;
            }
            graphic = sanitizeDiagramHTML(graphic);
            const verifyTpl = document.createElement('template');
            verifyTpl.innerHTML = graphic;
            if (!verifyTpl.content.querySelector('svg')) {
                throw new Error('Typst native returned no valid SVG');
            }
            if (!checkAlive()) return '';

            return `<div class="typst-math-block typst-native">${graphic}</div>`;
        } finally {
            terminateWorkerSafe(customWorker);
            signal?.removeEventListener('abort', onSignalAbort);
            if (slot.activeJob === jobHandle) {
                slot.activeJob = null;
            }
        }
    });

    slot.queue = operation.catch(() => {});
    return operation;
}
