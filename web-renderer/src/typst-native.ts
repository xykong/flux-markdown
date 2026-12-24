import mathFontUrl from './assets/typst/NewCMMath-Regular.otf?url';
import textFontUrl from './assets/typst/NewCM10-Regular.otf?url';
import compilerWasmUrl from '@myriaddreamin/typst-ts-web-compiler/wasm?url';
import rendererWasmUrl from '@myriaddreamin/typst-ts-renderer/wasm?url';
import { sanitizeDiagramHTML } from './safe-html';

type TypstInstance = InstanceType<typeof import('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs').TypstSnippet>;

interface TypstNativeSlot {
    id: number;
    retired: boolean;
    initPromise: Promise<TypstInstance> | null;
    runtimeReady: boolean;
    queue: Promise<unknown>;
    activeJob: { isCurrent: () => boolean; retire: () => void } | null;
}

const DEFAULT_NATIVE_TYPST_TIMEOUT_MS = 15_000;
let nativeTypstTimeoutMs = DEFAULT_NATIVE_TYPST_TIMEOUT_MS;
let nextSlotId = 0;

function createSlot(): TypstNativeSlot {
    return {
        id: ++nextSlotId,
        retired: false,
        initPromise: null,
        runtimeReady: false,
        queue: Promise.resolve(),
        activeJob: null,
    };
}

let activeSlot: TypstNativeSlot = createSlot();

/** Allows regression tests to exercise bounded native Typst timeouts deterministically (W12-03). */
export function setTypstNativeTimeoutForTesting(timeoutMs: number): void {
    nativeTypstTimeoutMs = Math.max(1, timeoutMs);
}

class TypstCancelledError extends Error {
    constructor() {
        super('Typst native render superseded');
        this.name = 'TypstCancelledError';
    }
}

class TypstTimeoutError extends Error {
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

function isWasmRuntimeLoadError(error: unknown): boolean {
    const msg = error instanceof Error ? error.message : String(error);
    if (/SourceDiagnostic/i.test(msg)) return false;
    if (error instanceof TypeError) return true;
    return /\b(?:wasm|webassembly|fetch|network|instantiate|compileStreaming|cannot find module|failed to load|enoent|404|unreachable|memory access out of bounds)\b/i.test(msg);
}

function retireSlot(slot: TypstNativeSlot): void {
    if (slot.retired) return;
    slot.retired = true;
    slot.initPromise = null;
    slot.runtimeReady = false;
    const job = slot.activeJob;
    slot.activeJob = null;
    if (activeSlot === slot) {
        activeSlot = createSlot();
    }
    job?.retire();
}

function getTypstInstance(slot: TypstNativeSlot): Promise<TypstInstance> {
    if (!slot.initPromise) {
        const init = (async () => {
            const { TypstSnippet } = await import(
                '@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs'
            );
            const $typst = new TypstSnippet();
            $typst.use(TypstSnippet.disableDefaultFontAssets(), TypstSnippet.preloadFonts([mathFontUrl, textFontUrl]));
            $typst.setCompilerInitOptions({ getModule: () => compilerWasmUrl });
            $typst.setRendererInitOptions({ getModule: () => rendererWasmUrl });
            return $typst;
        })();
        init.catch(() => {
            if (!slot.retired && slot.initPromise === init) {
                slot.initPromise = null;
                slot.runtimeReady = false;
            }
        });
        slot.initPromise = init;
    }
    return slot.initPromise;
}

/**
 * Render a Typst math block natively to sanitized SVG via WASM.
 * Used only in Host App context where full fidelity is desired.
 *
 * Each compiler slot runs jobs sequentially to avoid concurrent WASM access, while giving
 * initialization, compilation, and diagnostic probing a bounded, generation-aware lifetime.
 * On timeout or supersession, the stalled slot is retired so the newest job starts cleanly
 * on a fresh compiler instance without waiting on an unresolved superseded promise (W12-03).
 */
export async function renderTypstViaNative(
    typstCode: string,
    isCurrent: () => boolean = () => true,
    signal?: AbortSignal
): Promise<string> {
    if (!isCurrent() || signal?.aborted) return '';

    // If the currently running job on the active slot is already superseded, immediately retire
    // that stalled slot and move to a fresh compiler instance (W12-03).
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

        const deadlineAt = Date.now() + nativeTypstTimeoutMs;
        // Accept a thunk so expired/retired slots never invoke `$typst.svg(...)` at all, and any
        // launched promise immediately attaches handlers even if synchronous work spent the budget (W25-16).
        const awaitBounded = <T>(start: () => Promise<T>): Promise<T> => {
            if (retiredEarly || !checkAlive()) {
                return Promise.reject(new TypstCancelledError());
            }
            const preRemainingMs = deadlineAt - Date.now();
            if (preRemainingMs <= 0) {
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
            let $typst: TypstInstance;
            try {
                $typst = await awaitBounded(() => getTypstInstance(slot));
            } catch (error) {
                if (error instanceof TypstCancelledError || !isCurrent() || signal?.aborted) return '';
                if (!slot.retired) {
                    slot.initPromise = null;
                    slot.runtimeReady = false;
                }
                throw error;
            }
            if (!checkAlive()) return '';

            let svg: string;
            try {
                // Place the closing `$` on its own line so a trailing `// line comment` in the
                // Typst fence can never swallow the closing math delimiter (W7-09).
                const mainContent = `#set page(width: auto, height: auto, margin: 0pt)\n$ ${typstCode}\n$`;
                svg = await awaitBounded(() => $typst.svg({ mainContent }));
                if (!slot.retired) slot.runtimeReady = true;
                if (!checkAlive()) return '';
            } catch (error) {
                if (error instanceof TypstCancelledError || !isCurrent() || signal?.aborted) return '';
                if (error instanceof TypstTimeoutError) throw error;
                const msg = error instanceof Error ? error.message : String(error);
                if (/SourceDiagnostic/i.test(msg)) {
                    if (!slot.retired) slot.runtimeReady = true;
                    throw new TypstCompileError(msg);
                }
                if (isWasmRuntimeLoadError(error)) {
                    if (!slot.retired) {
                        slot.initPromise = null;
                        slot.runtimeReady = false;
                    }
                    throw error;
                }
                if (slot.runtimeReady) {
                    throw new TypstCompileError(msg);
                }
                // First compile failed with an unclassified error before WASM readiness was established:
                // probe a trivial expression once inside the same bounded, generation-aware lifetime
                // to distinguish runtime/load failure from a syntax error.
                if (!checkAlive()) return '';
                try {
                    await awaitBounded(() => $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\n$ 1 $' }));
                    if (!slot.retired) slot.runtimeReady = true;
                    if (!checkAlive()) return '';
                    throw new TypstCompileError(msg);
                } catch (probeError) {
                    if (probeError instanceof TypstCompileError) throw probeError;
                    if (probeError instanceof TypstCancelledError || !isCurrent() || signal?.aborted) return '';
                    if (probeError instanceof TypstTimeoutError) throw probeError;
                    if (!slot.retired) {
                        slot.initPromise = null;
                        slot.runtimeReady = false;
                    }
                    throw error;
                }
            }

            // Typst includes a global `svg { fill: none }` stylesheet and an
            // invisible HTML selection layer. Keep this static SVG independent
            // of other diagrams; scoped glyph rules live in typst.css.
            const template = document.createElement('template');
            template.innerHTML = svg;
            const graphicElement = template.content.querySelector('svg');
            if (!graphicElement) throw new TypstCompileError('Typst returned no SVG');
            graphicElement.querySelectorAll('style, foreignObject').forEach(node => node.remove());
            // Typst's default text size is 11pt; match the surrounding document
            // font instead of treating its point dimensions as fixed CSS pixels.
            const width = Number(graphicElement.getAttribute('data-width') || graphicElement.getAttribute('width'));
            if (Number.isFinite(width) && width > 0) graphicElement.style.width = `${width / 11}em`;
            const graphic = sanitizeDiagramHTML(graphicElement.outerHTML);
            return `<div class="typst-math-block typst-native">${graphic}</div>`;
        } finally {
            signal?.removeEventListener('abort', onSignalAbort);
            if (slot.activeJob === jobHandle) {
                slot.activeJob = null;
            }
        }
    });
    slot.queue = operation.catch((): void => {});
    return operation;
}
