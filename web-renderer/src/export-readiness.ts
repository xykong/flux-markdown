import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { shellElementById } from './reading-controls';

export type DiagramEngineKind = 'mermaid' | 'vega' | 'graphviz' | 'typst';

export class MathematicalExportError extends Error {}
export class DiagramExportError extends Error {
    readonly engine?: DiagramEngineKind;
    constructor(message: string, engine?: DiagramEngineKind) {
        super(message);
        this.engine = engine;
    }
}
export class ImageExportError extends Error {}
export class ExportTimeoutError extends Error {}

export type ExportPreparation =
    | { status: 'ready' }
    | { status: 'mathematics' }
    | { status: 'diagram'; engine?: DiagramEngineKind }
    | { status: 'image' }
    | { status: 'timeout' };

interface SVGImageTrackRecord {
    state: 'pending' | 'loaded' | 'failed';
    promise: Promise<void>;
    resolve: () => void;
    reject: (err: Error) => void;
}

const svgImageTrackers = new WeakMap<Element, SVGImageTrackRecord>();

export function trackSVGImageLoad(svgImg: Element): { markLoaded: () => void; markFailed: () => void } {
    let resolveFn!: () => void;
    let rejectFn!: (err: Error) => void;
    const promise = new Promise<void>((resolve, reject) => {
        resolveFn = resolve;
        rejectFn = reject;
    });
    // Prevent unhandled rejection noise when an image fails outside an export.
    promise.catch(() => {});

    const record: SVGImageTrackRecord = {
        state: 'pending',
        promise,
        resolve: resolveFn,
        reject: rejectFn,
    };
    svgImageTrackers.set(svgImg, record);

    return {
        markLoaded: () => {
            if (svgImageTrackers.get(svgImg) !== record) return;
            record.state = 'loaded';
            record.resolve();
        },
        markFailed: () => {
            if (svgImageTrackers.get(svgImg) !== record) return;
            record.state = 'failed';
            record.reject(new ImageExportError('Cannot export: an SVG image failed to load'));
        },
    };
}

/**
 * Verifies whether a completed HTMLImageElement with naturalWidth === 0 actually decoded
 * (for example, a 1x1 PNG selected as a 2x srcset candidate whose density-adjusted integer
 * naturalWidth rounds to 0 in WebKit) rather than failing to load.
 */
export async function verifyCompletedZeroWidthImage(img: HTMLImageElement): Promise<boolean> {
    if (img.naturalWidth > 0 || img.naturalHeight > 0) return true;
    if (img.classList.contains('image-load-failed')) return false;
    if (typeof img.decode === 'function') {
        try {
            await img.decode();
            return !img.classList.contains('image-load-failed');
        } catch {
            return false;
        }
    }
    return false;
}

export async function prepareExport(wait: () => Promise<void>): Promise<ExportPreparation> {
    try {
        await wait();
        return { status: 'ready' };
    } catch (error) {
        if (error instanceof MathematicalExportError) return { status: 'mathematics' };
        if (error instanceof DiagramExportError) {
            return error.engine ? { status: 'diagram', engine: error.engine } : { status: 'diagram' };
        }
        if (error instanceof ImageExportError) return { status: 'image' };
        if (error instanceof ExportTimeoutError) return { status: 'timeout' };
        throw error;
    }
}

function hasFailureMatch(root: HTMLElement, selector: string, requireOwned: boolean): boolean {
    const matches = root.querySelectorAll(selector);
    if (!matches.length) return false;
    if (!requireOwned) return true;
    for (const el of Array.from(matches)) {
        if (isRendererOwned(el, 'error-node')) return true;
    }
    return false;
}

/** Rendering is awaited by the caller; then fonts/images must settle before print. */
function markSVGImageExportFailure(svgImg: Element): void {
    svgImg.classList.add('image-load-failed');
    markRendererOwned(svgImg, 'error-node');
    let outer = svgImg.closest('svg');
    while (outer?.parentElement?.closest('svg')) {
        outer = outer.parentElement.closest('svg');
    }
    if (outer) {
        outer.classList.add('svg-image-load-failed');
        markRendererOwned(outer, 'error-node');
    }
}

/**
 * Decodes an SVG `<image>` URL via an offscreen HTMLImageElement when available (real WebKit)
 * so corrupt `data:` URIs or dynamically inserted diagram `<image>` marks fail export readiness
 * immediately instead of racing past `prepareExport()` (W14, W15).
 */
function probeSVGImageHref(svgImg: Element, href: string): Promise<void> {
    if (typeof Image !== 'function' || typeof Image.prototype.decode !== 'function') {
        return Promise.resolve();
    }
    const probe = new Image();
    probe.src = href;
    return probe.decode().catch(() => {
        markSVGImageExportFailure(svgImg);
        throw new ImageExportError('Cannot export: an SVG image failed to decode');
    });
}

export async function waitForExportReady(
    timeoutMs = 15000,
    checkCurrent: () => void = () => {},
    requireOwnedErrors = false,
    signal?: AbortSignal
): Promise<void> {
    checkCurrent();
    if (signal?.aborted) {
        throw new Error('Document changed during export');
    }
    const root = shellElementById('markdown-preview');
    if (!root || !root.isConnected) {
        throw new Error('Cannot export: preview root is missing');
    }
    if (hasFailureMatch(root, '.render-error, .source-render-error', requireOwnedErrors)) {
        throw new Error('Cannot export: document rendering failed');
    }
    if (hasFailureMatch(root, '.math-error, .katex-error', requireOwnedErrors)) {
        throw new MathematicalExportError('Cannot export: mathematics or an equation reference failed to render');
    }
    const failedDiagramEngines: DiagramEngineKind[] = [];
    for (const [selector, engine] of [
        ['.mermaid-error', 'mermaid'],
        ['.vega-error', 'vega'],
        ['.graphviz-error', 'graphviz'],
        ['.typst-error', 'typst'],
    ] as const) {
        if (hasFailureMatch(root, selector, requireOwnedErrors)) {
            failedDiagramEngines.push(engine);
        }
    }
    if (failedDiagramEngines.length > 0) {
        const uniqueEngine = failedDiagramEngines.length === 1 ? failedDiagramEngines[0] : undefined;
        throw new DiagramExportError('Cannot export: a diagram failed to render', uniqueEngine);
    }

    const cleanup: Array<() => void> = [];
    let timer: ReturnType<typeof setTimeout> | undefined;

    try {
        // Put every temporary loading mutation inside the cleanup scope so any early throw
        // (including an already-failed SVG image) restores original author attributes.
        const imgs = Array.from(root.querySelectorAll('img'));
        for (const img of imgs) {
            const originalLoading = img.getAttribute('loading');
            if (originalLoading && originalLoading.toLowerCase() === 'lazy') {
                img.setAttribute('loading', 'eager');
                cleanup.push(() => {
                    if (img.isConnected) img.setAttribute('loading', originalLoading);
                });
            }
        }

        const svgImages = Array.from(root.querySelectorAll('svg image'));
        const svgWaits: Array<Promise<void>> = [];
        for (const svgImg of svgImages) {
            if (svgImg.classList.contains('image-load-failed')) {
                throw new ImageExportError('Cannot export: an SVG image failed to load');
            }
            const href = svgImg.getAttribute('href') ?? svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? '';
            if (href && !href.startsWith('data:') && !href.startsWith('blob:') && !href.startsWith('local-md:') && !/^https?:/i.test(href)) {
                throw new ImageExportError('Cannot export: an SVG image reference could not be resolved');
            }
            const tracker = svgImageTrackers.get(svgImg);
            if (tracker) {
                if (tracker.state === 'failed') {
                    throw new ImageExportError('Cannot export: an SVG image failed to load');
                }
                if (tracker.state === 'pending') {
                    if (href.startsWith('data:')) {
                        if (typeof Image === 'function' && typeof Image.prototype.decode === 'function') {
                            const probe = probeSVGImageHref(svgImg, href);
                            probe.catch(() => {});
                            svgWaits.push(Promise.race([tracker.promise, probe]));
                        }
                    } else {
                        svgWaits.push(tracker.promise);
                    }
                }
            } else if (href) {
                // Untracked SVG image (e.g. inserted by a diagram engine after initial image pass): verify decoding.
                svgWaits.push(probeSVGImageHref(svgImg, href));
            }
        }

        const images = imgs.map(img => {
            if (img.classList.contains('image-load-failed')) {
                return Promise.reject(new ImageExportError('Cannot export: an image failed to load'));
            }
            if (img.complete) {
                if (img.naturalWidth > 0 || img.naturalHeight > 0) return Promise.resolve();
                return verifyCompletedZeroWidthImage(img).then(ok => {
                    if (!ok) throw new ImageExportError('Cannot export: an image failed to load');
                });
            }
            return new Promise<void>((resolve, reject) => {
                const loaded = () => {
                    if (img.classList.contains('image-load-failed')) {
                        reject(new ImageExportError('Cannot export: an image failed to load'));
                        return;
                    }
                    if (img.naturalWidth > 0 || img.naturalHeight > 0 || typeof img.decode !== 'function') {
                        resolve();
                        return;
                    }
                    verifyCompletedZeroWidthImage(img).then(ok => {
                        if (ok) resolve();
                        else reject(new ImageExportError('Cannot export: an image failed to load'));
                    });
                };
                const failed = () => reject(new ImageExportError('Cannot export: an image failed to load'));
                img.addEventListener('load', loaded, { once: true });
                img.addEventListener('error', failed, { once: true });
                cleanup.push(() => { img.removeEventListener('load', loaded); img.removeEventListener('error', failed); });
            });
        });

        const fontsReady = async () => {
            // Font requests can start only after the new mathematics participates in
            // layout. Recheck after each ready promise rather than trusting an old one.
            for (let pass = 0; pass < 6; pass++) {
                checkCurrent();
                root.getBoundingClientRect();
                await document.fonts?.ready;
                checkCurrent();
                root.getBoundingClientRect();
                if (!document.fonts || document.fonts.status === 'loaded') return;
            }
            throw new ExportTimeoutError('Export fonts did not settle');
        };

        const abortWait = signal
            ? new Promise<never>((_, reject) => {
                if (signal.aborted) {
                    reject(new Error('Document changed during export'));
                    return;
                }
                const onAbort = () => reject(new Error('Document changed during export'));
                signal.addEventListener('abort', onAbort, { once: true });
                cleanup.push(() => signal.removeEventListener('abort', onAbort));
            })
            : null;

        const racers: Array<Promise<unknown>> = [
            Promise.all([...images, ...svgWaits, fontsReady()]),
            new Promise<never>((_, reject) => {
                timer = setTimeout(() => reject(new ExportTimeoutError('Export resources timed out')), timeoutMs);
            }),
        ];
        if (abortWait) racers.push(abortWait);

        try {
            await Promise.race(racers);
        } catch (err) {
            // Re-verify generation BEFORE letting stale image errors or timeouts escape (W5-04).
            checkCurrent();
            throw err;
        }
        checkCurrent();
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        cleanup.forEach(dispose => dispose());
    }
}
