import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { shellElementById } from './reading-controls';
import { eligiblePrecedingPictureSources } from './image-source';
import { isAuthorHiddenElement } from './authored-visibility';

export type DiagramEngineKind = 'mermaid' | 'vega' | 'graphviz' | 'typst';
export type ImageBlockerCategory = 'local' | 'remote' | 'embedded' | 'mixed';

export class MathematicalExportError extends Error {}
export class DiagramExportError extends Error {
    readonly engine?: DiagramEngineKind;
    constructor(message: string, engine?: DiagramEngineKind) {
        super(message);
        this.engine = engine;
    }
}
export class ImageExportError extends Error {
    readonly imageCategory?: ImageBlockerCategory;
    readonly canChooseImageFolder?: boolean;
    constructor(message: string, imageCategory?: ImageBlockerCategory, canChooseImageFolder?: boolean) {
        super(message);
        this.imageCategory = imageCategory;
        this.canChooseImageFolder = canChooseImageFolder;
    }
}
export class ExportTimeoutError extends Error {}
export class FrontMatterTruncatedExportError extends Error {}

export type ExportPreparation =
    | { status: 'ready' }
    | { status: 'mathematics' }
    | { status: 'diagram'; engine?: DiagramEngineKind }
    | { status: 'image'; imageCategory?: ImageBlockerCategory; canChooseImageFolder?: boolean }
    | { status: 'frontmatterTruncated' }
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
            const cls = classifyImageElement(svgImg);
            record.reject(new ImageExportError('Cannot export: an SVG image failed to load', cls.category, cls.canChooseImageFolder));
        },
    };
}

function isOwnedImageFailure(el: Element, requireOwned: boolean): boolean {
    return el.classList.contains('image-load-failed') && (!requireOwned || isRendererOwned(el, 'error-node'));
}

/**
 * Shared source-eligibility check between image registration and export readiness (W14-06, W18-16).
 * Returns false for intentional source-less `<img alt="...">` placeholders (including ones carrying
 * an authored unowned `.image-load-failed` class in completed renders), while returning true for
 * images with `src`, `srcset`, a `<picture>` `<source srcset>`, an invalidated authored source, or
 * a renderer-owned failure state.
 */
export function hasEligibleImageSource(img: HTMLImageElement, requireOwned = false): boolean {
    if (isOwnedImageFailure(img, requireOwned)) return true;
    if (img.getAttribute('data-invalid-image-source') === 'true') return true;
    if (img.getAttribute('src')?.trim()) return true;
    if (img.getAttribute('srcset')?.trim()) return true;
    const picture = img.closest('picture');
    if (picture) {
        for (const child of eligiblePrecedingPictureSources(picture, img)) {
            if (child.getAttribute('srcset')?.trim()) {
                return true;
            }
        }
    }
    return false;
}

/**
 * Verifies whether a completed HTMLImageElement with naturalWidth === 0 actually decoded
 * (for example, a 1x1 PNG selected as a 2x srcset candidate whose density-adjusted integer
 * naturalWidth rounds to 0 in WebKit) rather than failing to load.
 */
export async function verifyCompletedZeroWidthImage(img: HTMLImageElement, requireOwned = false): Promise<boolean> {
    if (img.naturalWidth > 0 || img.naturalHeight > 0) return true;
    if (isOwnedImageFailure(img, requireOwned)) return false;
    if (typeof img.decode === 'function') {
        try {
            await img.decode();
            return !isOwnedImageFailure(img, requireOwned);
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
        if (error instanceof ImageExportError) {
            if (error.imageCategory !== undefined) {
                return {
                    status: 'image',
                    imageCategory: error.imageCategory,
                    canChooseImageFolder: error.canChooseImageFolder === true,
                };
            }
            return { status: 'image' };
        }
        if (error instanceof FrontMatterTruncatedExportError) return { status: 'frontmatterTruncated' };
        if (error instanceof ExportTimeoutError) return { status: 'timeout' };
        throw error;
    }
}

function classifyImageElement(el: Element): { category?: ImageBlockerCategory; canChooseImageFolder: boolean } {
    const canChoose = el.getAttribute('data-choose-image-folder') === 'true';
    const provenance = el.getAttribute('data-image-provenance');
    if (provenance === 'local' || provenance === 'remote' || provenance === 'embedded') {
        return { category: provenance, canChooseImageFolder: canChoose && provenance === 'local' };
    }
    // WR-04: Preserve ambiguous/unknown responsive image provenance as `mixed` with folder
    // selection disabled instead of falling back to an unused `src` or dropping details entirely.
    if (provenance === 'unknown') {
        return { category: 'mixed', canChooseImageFolder: false };
    }
    const rawHref = el.tagName.toLowerCase() === 'img'
        ? ((el as HTMLImageElement).currentSrc || el.getAttribute('src') || el.getAttribute('data-original-image-source') || '').trim()
        : (readSVGImageHref(el) || el.getAttribute('data-original-image-source') || '').trim();
    if (/^data:/i.test(rawHref)) {
        return { category: 'embedded', canChooseImageFolder: false };
    }
    if (/^https?:/i.test(rawHref)) {
        return { category: 'remote', canChooseImageFolder: false };
    }
    if (/^local-md:/i.test(rawHref) || canChoose || el.getAttribute('data-invalid-image-source') === 'true') {
        return { category: 'local', canChooseImageFolder: canChoose };
    }
    if (rawHref) {
        return { category: 'local', canChooseImageFolder: canChoose };
    }
    if (
        el.tagName.toLowerCase() === 'img'
        && (
            !!el.getAttribute('srcset')?.trim()
            || (() => {
                const pic = el.closest('picture');
                return !!pic && eligiblePrecedingPictureSources(pic, el as HTMLImageElement).some(s => Boolean(s.getAttribute('srcset')?.trim()));
            })()
        )
    ) {
        return { category: 'mixed', canChooseImageFolder: false };
    }
    return { category: undefined, canChooseImageFolder: false };
}

class PendingImageFailureError extends Error {
    readonly failingElement?: Element;
    constructor(message: string, failingElement?: Element) {
        super(message);
        this.name = 'PendingImageFailureError';
        this.failingElement = failingElement;
    }
}

function buildImageExportError(
    message: string,
    root: HTMLElement,
    failingElement?: Element,
    requireOwned = false
): ImageExportError {
    const failed = new Set<Element>();
    for (const el of Array.from(root.querySelectorAll('img.image-load-failed, svg image.image-load-failed'))) {
        if (isAuthorHiddenElement(el, root, { includeAriaHidden: false })) continue;
        if (!requireOwned || isRendererOwned(el, 'error-node')) {
            failed.add(el);
        }
    }
    if (failingElement) failed.add(failingElement);
    const categories = new Set<ImageBlockerCategory>();
    let canChooseImageFolder = false;
    for (const el of failed) {
        const cls = classifyImageElement(el);
        if (cls.category) categories.add(cls.category);
        if (cls.canChooseImageFolder) canChooseImageFolder = true;
    }
    let imageCategory: ImageBlockerCategory | undefined;
    if (categories.has('mixed') || categories.size > 1) {
        imageCategory = 'mixed';
    } else if (categories.size === 1) {
        imageCategory = Array.from(categories)[0];
    }
    return new ImageExportError(message, imageCategory, imageCategory !== undefined ? canChooseImageFolder : undefined);
}

function hasFailureMatch(root: HTMLElement, selector: string, requireOwned: boolean): boolean {
    const matches = root.querySelectorAll(selector);
    if (!matches.length) return false;
    for (const el of Array.from(matches)) {
        if (isAuthorHiddenElement(el, root, { includeAriaHidden: false })) continue;
        if (!requireOwned || isRendererOwned(el, 'error-node')) return true;
    }
    return false;
}

/** Rendering is awaited by the caller; then fonts/images must settle before print. */
function markSVGImageExportFailure(svgImg: Element): void {
    svgImg.classList.add('image-load-failed');
    markRendererOwned(svgImg, 'error-node');
    if (!svgImg.getAttribute('data-image-provenance') && /^data:/i.test(readSVGImageHref(svgImg))) {
        svgImg.setAttribute('data-image-provenance', 'embedded');
    }
    let outer = svgImg.closest('svg');
    while (outer?.parentElement?.closest('svg')) {
        outer = outer.parentElement.closest('svg');
    }
    if (outer) {
        outer.classList.add('svg-image-load-failed');
        if (outer.querySelector('image.image-load-failed[data-choose-image-folder="true"]')) {
            outer.setAttribute('data-choose-image-folder', 'true');
        } else {
            outer.removeAttribute('data-choose-image-folder');
        }
        if (outer.querySelector('image.image-load-failed[data-image-provenance="local"]')) {
            outer.setAttribute('data-image-provenance', 'local');
        } else if (outer.querySelector('image.image-load-failed[data-image-provenance="remote"]')) {
            outer.setAttribute('data-image-provenance', 'remote');
        } else if (outer.querySelector('image.image-load-failed[data-image-provenance="embedded"]')) {
            outer.setAttribute('data-image-provenance', 'embedded');
        }
        markRendererOwned(outer, 'error-node');
    }
}

/**
 * Decodes an SVG `<image>` URL via an offscreen HTMLImageElement when available (real WebKit).
 * Pure probe: never mutates DOM state on its own so a late failure after the live `<image>`
 * loaded or after export cancellation cannot poison subsequent exports (W10-15).
 */
function probeSVGImageHref(href: string): Promise<void> {
    if (typeof Image !== 'function' || typeof Image.prototype.decode !== 'function') {
        return Promise.resolve();
    }
    const probe = new Image();
    probe.src = href;
    return probe.decode().catch(() => {
        throw new ImageExportError('Cannot export: an SVG image failed to decode');
    });
}

function readSVGImageHref(svgImg: Element): string {
    // Match SVG 2 attribute-presence precedence and native MarkdownImageDataCollector (Q13-17):
    // when `href` is present (even if empty/whitespace), it supersedes `xlink:href`.
    if (svgImg.hasAttribute('href')) {
        return (svgImg.getAttribute('href') ?? '').trim();
    }
    return (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? svgImg.getAttribute('xlink:href') ?? '').trim();
}

function isAllowedSVGExportHref(href: string): boolean {
    return /^(?:data|blob|local-md|https?):/i.test(href);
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
    const assertNoDocumentErrors = (): void => {
        checkCurrent();
        if (signal?.aborted) {
            throw new Error('Document changed during export');
        }
        if (!root.isConnected) {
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
    };

    assertNoDocumentErrors();

    const loadingCleanup: Array<() => void> = [];
    const deadline = Date.now() + timeoutMs;

    try {
        // Put every temporary loading mutation inside the outer cleanup scope so any early throw
        // restores original author attributes across all convergence passes.
        const eagerForced = new WeakSet<HTMLImageElement>();
        const forceEagerImages = (imgs: HTMLImageElement[]) => {
            for (const img of imgs) {
                if (eagerForced.has(img)) continue;
                const originalLoading = img.getAttribute('loading');
                if (originalLoading && originalLoading.toLowerCase() === 'lazy') {
                    eagerForced.add(img);
                    img.setAttribute('loading', 'eager');
                    loadingCleanup.push(() => {
                        if (img.isConnected) img.setAttribute('loading', originalLoading);
                    });
                }
            }
        };

        const imageCandidateKey = (img: HTMLImageElement): string =>
            img.currentSrc || img.getAttribute('src') || '';

        // Remember completed zero-width decodes keyed by (img, candidateKey) across passes
        // so unchanged candidates are not redundantly re-decoded, while any candidate switch
        // forces a fresh decode inside the unified deadline + abort race (W7-05, W7-07).
        const verifiedZeroWidthCandidate = new WeakMap<HTMLImageElement, string>();

        const MAX_RESOURCE_PASSES = 6;
        for (let pass = 0; pass < MAX_RESOURCE_PASSES; pass++) {
            assertNoDocumentErrors();
            const remainingMs = deadline - Date.now();
            if (remainingMs <= 0) {
                throw new ExportTimeoutError('Export resources timed out');
            }

            const passCleanup: Array<() => void> = [];
            let timer: ReturnType<typeof setTimeout> | undefined;
            const initialSrcByImg = new Map<HTMLImageElement, string>();
            const resolvedImgSrcInPass = new Map<HTMLImageElement, string>();
            const initialHrefBySvgImg = new Map<Element, string>();
            const resolvedSvgHrefInPass = new Map<Element, string>();

            try {
                const imgs = Array.from(root.querySelectorAll('img')).filter(
                    img => !isAuthorHiddenElement(img, root, { includeAriaHidden: false }) && hasEligibleImageSource(img, requireOwnedErrors)
                );
                forceEagerImages(imgs);
                for (const img of imgs) {
                    if (isOwnedImageFailure(img, requireOwnedErrors)) {
                        // R59 W-F02: Detect existing failed images once in O(N) before creating
                        // per-image promises so N failed images never trigger N full-DOM rescans.
                        throw buildImageExportError('Cannot export: an image failed to load', root, img, requireOwnedErrors);
                    }
                    initialSrcByImg.set(img, imageCandidateKey(img));
                }

                const svgImages = Array.from(root.querySelectorAll('svg image')).filter(
                    svgImg => !isAuthorHiddenElement(svgImg, root, { includeAriaHidden: false })
                );
                // Pass 1 (W14-16): validate ALL immediate SVG image failures synchronously BEFORE
                // creating any derived tracker/probe promises so an early throw can never leave an
                // unhandled rejection on an earlier pending image!
                for (const svgImg of svgImages) {
                    if (isOwnedImageFailure(svgImg, requireOwnedErrors)) {
                        throw buildImageExportError('Cannot export: an SVG image failed to load', root, svgImg, requireOwnedErrors);
                    }
                    const href = readSVGImageHref(svgImg);
                    initialHrefBySvgImg.set(svgImg, href);
                    if (href && !isAllowedSVGExportHref(href)) {
                        throw buildImageExportError('Cannot export: an SVG image reference could not be resolved', root, svgImg, requireOwnedErrors);
                    }
                    const tracker = svgImageTrackers.get(svgImg);
                    if (tracker && tracker.state === 'failed') {
                        throw buildImageExportError('Cannot export: an SVG image failed to load', root, svgImg, requireOwnedErrors);
                    }
                }

                const svgWaits: Array<Promise<void>> = [];
                const trackSvgWait = (p: Promise<void>) => {
                    p.catch(() => {});
                    svgWaits.push(p);
                };
                for (const svgImg of svgImages) {
                    const href = initialHrefBySvgImg.get(svgImg) ?? '';
                    const isDataHref = /^data:/i.test(href);
                    const tracker = svgImageTrackers.get(svgImg);
                    if (tracker) {
                        if (tracker.state === 'pending') {
                            if (isDataHref) {
                                if (typeof Image === 'function' && typeof Image.prototype.decode === 'function') {
                                    const capturedTracker = tracker;
                                    const probe = probeSVGImageHref(href);
                                    probe.catch(() => {});
                                    let waitSettled = false;
                                    passCleanup.push(() => { waitSettled = true; });
                                    const p1 = capturedTracker.promise.then(() => {
                                        waitSettled = true;
                                        resolvedSvgHrefInPass.set(svgImg, href);
                                    });
                                    p1.catch(() => {});
                                    const p2 = probe.then(() => {
                                        waitSettled = true;
                                        resolvedSvgHrefInPass.set(svgImg, href);
                                    }, err => {
                                        if (!waitSettled && !signal?.aborted && svgImg.isConnected &&
                                            svgImageTrackers.get(svgImg) === capturedTracker &&
                                            capturedTracker.state === 'pending' &&
                                            readSVGImageHref(svgImg) === href) {
                                            waitSettled = true;
                                            markSVGImageExportFailure(svgImg);
                                        }
                                        throw err instanceof ImageExportError
                                            ? new PendingImageFailureError(err.message, svgImg)
                                            : err;
                                    });
                                    p2.catch(() => {});
                                    trackSvgWait(Promise.race([p1, p2]));
                                } else {
                                    resolvedSvgHrefInPass.set(svgImg, href);
                                }
                            } else {
                                trackSvgWait(tracker.promise.then(() => {
                                    resolvedSvgHrefInPass.set(svgImg, href);
                                }));
                            }
                        } else {
                            resolvedSvgHrefInPass.set(svgImg, href);
                        }
                    } else if (href) {
                        let waitSettled = false;
                        passCleanup.push(() => { waitSettled = true; });
                        trackSvgWait(probeSVGImageHref(href).then(() => {
                            waitSettled = true;
                            resolvedSvgHrefInPass.set(svgImg, href);
                        }, err => {
                            if (!waitSettled && !signal?.aborted && svgImg.isConnected &&
                                !svgImageTrackers.get(svgImg) &&
                                readSVGImageHref(svgImg) === href) {
                                waitSettled = true;
                                markSVGImageExportFailure(svgImg);
                            }
                            throw err instanceof ImageExportError
                                ? new PendingImageFailureError(err.message, svgImg)
                                : err;
                        }));
                    } else {
                        resolvedSvgHrefInPass.set(svgImg, href);
                    }
                }

                const images = imgs.map(img => {
                    const candidateAtStart = imageCandidateKey(img);
                    if (img.complete) {
                        if (img.naturalWidth > 0 || img.naturalHeight > 0) {
                            resolvedImgSrcInPass.set(img, candidateAtStart);
                            return Promise.resolve();
                        }
                        if (verifiedZeroWidthCandidate.get(img) === candidateAtStart) {
                            resolvedImgSrcInPass.set(img, candidateAtStart);
                            return Promise.resolve();
                        }
                        return verifyCompletedZeroWidthImage(img, requireOwnedErrors).then(ok => {
                            const currentKey = imageCandidateKey(img);
                            // If the responsive image switched candidates while decode was in flight,
                            // ignore the stale decode outcome (positive OR negative) and leave this image
                            // unresolved in resolvedImgSrcInPass so the stability sweep rechecks the new candidate (W20-07).
                            if (currentKey !== candidateAtStart) {
                                return;
                            }
                            if (!ok || isOwnedImageFailure(img, requireOwnedErrors)) {
                                throw new PendingImageFailureError('Cannot export: an image failed to load', img);
                            }
                            verifiedZeroWidthCandidate.set(img, candidateAtStart);
                            resolvedImgSrcInPass.set(img, candidateAtStart);
                        });
                    }
                    return new Promise<void>((resolve, reject) => {
                        const loaded = () => {
                            if (isOwnedImageFailure(img, requireOwnedErrors)) {
                                reject(new PendingImageFailureError('Cannot export: an image failed to load', img));
                                return;
                            }
                            const candidateBeforeDecode = imageCandidateKey(img);
                            if (img.naturalWidth > 0 || img.naturalHeight > 0 || typeof img.decode !== 'function') {
                                resolvedImgSrcInPass.set(img, candidateBeforeDecode);
                                resolve();
                                return;
                            }
                            verifyCompletedZeroWidthImage(img, requireOwnedErrors).then(ok => {
                                const settledKey = imageCandidateKey(img);
                                if (settledKey !== candidateBeforeDecode) {
                                    // Candidate changed while decode was in flight; let the stability
                                    // sweep recheck the replacement candidate instead of failing on stale A (W20-07).
                                    resolve();
                                    return;
                                }
                                if (ok && !isOwnedImageFailure(img, requireOwnedErrors)) {
                                    verifiedZeroWidthCandidate.set(img, candidateBeforeDecode);
                                    resolvedImgSrcInPass.set(img, candidateBeforeDecode);
                                    resolve();
                                } else {
                                    reject(new PendingImageFailureError('Cannot export: an image failed to load', img));
                                }
                            });
                        };
                        const failed = () => reject(new PendingImageFailureError('Cannot export: an image failed to load', img));
                        img.addEventListener('load', loaded, { once: true });
                        img.addEventListener('error', failed, { once: true });
                        passCleanup.push(() => { img.removeEventListener('load', loaded); img.removeEventListener('error', failed); });
                    });
                });

                const fontsReady = async () => {
                    for (let fontPass = 0; fontPass < 6; fontPass++) {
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
                        passCleanup.push(() => signal.removeEventListener('abort', onAbort));
                    })
                    : null;

                const racers: Array<Promise<unknown>> = [
                    Promise.all([...images, ...svgWaits, fontsReady()]),
                    new Promise<never>((_, reject) => {
                        timer = setTimeout(() => reject(new ExportTimeoutError('Export resources timed out')), remainingMs);
                    }),
                ];
                if (abortWait) racers.push(abortWait);

                try {
                    await Promise.race(racers);
                } catch (err) {
                    checkCurrent();
                    if (err instanceof PendingImageFailureError) {
                        throw buildImageExportError(err.message, root, err.failingElement, requireOwnedErrors);
                    }
                    throw err;
                }
            } finally {
                if (timer !== undefined) clearTimeout(timer);
                passCleanup.forEach(dispose => dispose());
            }

            // Perform a strictly synchronous final stability sweep over ALL connected images and
            // SVG images after every async wait in this pass has settled (W6-07, W7-05, W7-07).
            // No bare awaits occur here: if any image switched candidate, became incomplete, or
            // still needs a zero-width decode, another bounded pass runs inside the deadline/abort race.
            assertNoDocumentErrors();
            const postImgs = Array.from(root.querySelectorAll('img')).filter(
                img => !isAuthorHiddenElement(img, root, { includeAriaHidden: false }) && hasEligibleImageSource(img, requireOwnedErrors)
            );
            const postSvgImgs = Array.from(root.querySelectorAll('svg image')).filter(
                svgImg => !isAuthorHiddenElement(svgImg, root, { includeAriaHidden: false })
            );
            let needsAnotherPass = false;

            for (const svgImg of postSvgImgs) {
                if (isOwnedImageFailure(svgImg, requireOwnedErrors)) {
                    throw buildImageExportError('Cannot export: an SVG image failed to load', root, svgImg, requireOwnedErrors);
                }
                const currentHref = readSVGImageHref(svgImg);
                const tracker = svgImageTrackers.get(svgImg);
                if (tracker?.state === 'failed') {
                    throw buildImageExportError('Cannot export: an SVG image failed to load', root, svgImg, requireOwnedErrors);
                }
                const initialHref = initialHrefBySvgImg.get(svgImg);
                if (initialHref === undefined || initialHref !== currentHref) {
                    needsAnotherPass = true;
                } else if (resolvedSvgHrefInPass.get(svgImg) !== currentHref) {
                    needsAnotherPass = true;
                } else if (tracker?.state === 'pending' && !/^data:/i.test(currentHref)) {
                    needsAnotherPass = true;
                }
            }

            for (const img of postImgs) {
                if (isOwnedImageFailure(img, requireOwnedErrors)) {
                    throw buildImageExportError('Cannot export: an image failed to load', root, img, requireOwnedErrors);
                }
                const currentKey = imageCandidateKey(img);
                const initialKey = initialSrcByImg.get(img);
                const resolvedKey = resolvedImgSrcInPass.get(img);
                if (initialKey === undefined || initialKey !== currentKey || resolvedKey !== currentKey) {
                    needsAnotherPass = true;
                    continue;
                }
                if (!img.complete) {
                    needsAnotherPass = true;
                    continue;
                }
                if (img.naturalWidth === 0 && img.naturalHeight === 0 && verifiedZeroWidthCandidate.get(img) !== currentKey) {
                    needsAnotherPass = true;
                }
            }

            // R63 W-F02: Re-check document.fonts after forcing layout at the final success boundary
            // so a second font load triggered while waiting on images/SVGs runs another bounded pass
            // under the original deadline and abort signal rather than prematurely reporting ready.
            if (!needsAnotherPass && document.fonts) {
                root.getBoundingClientRect();
                if (document.fonts.status === 'loading') {
                    needsAnotherPass = true;
                }
            }

            if (!needsAnotherPass) {
                return;
            }
        }
        throw new ExportTimeoutError('Export resources did not stabilize');
    } finally {
        loadingCleanup.forEach(dispose => dispose());
    }
}
