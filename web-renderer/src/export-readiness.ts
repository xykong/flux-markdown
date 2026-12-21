import { isRendererOwned } from './renderer-owned';

export class MathematicalExportError extends Error {}
export type ExportPreparation = { status: 'ready' } | { status: 'mathematics' };

export async function prepareExport(wait: () => Promise<void>): Promise<ExportPreparation> {
    try { await wait(); return { status: 'ready' }; }
    catch (error) {
        if (error instanceof MathematicalExportError) return { status: 'mathematics' };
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
export async function waitForExportReady(
    timeoutMs = 15000,
    checkCurrent: () => void = () => {},
    requireOwnedErrors = false
): Promise<void> {
    checkCurrent();
    const root = document.getElementById('markdown-preview');
    if (!root || !root.isConnected) {
        throw new Error('Cannot export: preview root is missing');
    }
    if (hasFailureMatch(root, '.render-error, .source-render-error', requireOwnedErrors)) {
        throw new Error('Cannot export: document rendering failed');
    }
    if (hasFailureMatch(root, '.math-error, .katex-error', requireOwnedErrors)) {
        throw new MathematicalExportError('Cannot export: mathematics or an equation reference failed to render');
    }
    if (hasFailureMatch(root, '.mermaid-error, .vega-error, .graphviz-error, .typst-error', requireOwnedErrors)) {
        throw new Error('Cannot export: a diagram failed to render');
    }

    const cleanup: Array<() => void> = [];
    let timer: ReturnType<typeof setTimeout> | undefined;

    // Promote offscreen lazy images to eager for export so they do not stall until timeout,
    // and restore their original author attributes during cleanup.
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
    for (const svgImg of svgImages) {
        if (svgImg.classList.contains('image-load-failed')) {
            throw new Error('Cannot export: an SVG image failed to load');
        }
        const href = svgImg.getAttribute('href') ?? svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? '';
        if (href && !href.startsWith('data:') && !href.startsWith('blob:') && !href.startsWith('local-md:') && !/^https?:/i.test(href)) {
            throw new Error('Cannot export: an SVG image reference could not be resolved');
        }
    }

    const images = imgs.map(img => {
        const check = () => { if (img.naturalWidth === 0) throw new Error('Cannot export: an image failed to load'); };
        if (img.complete) return Promise.resolve().then(check);
        return new Promise<void>((resolve, reject) => {
            const loaded = () => resolve();
            const failed = () => reject(new Error('Cannot export: an image failed to load'));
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
        throw new Error('Export fonts did not settle');
    };
    try {
        await Promise.race([
            Promise.all([...images, fontsReady()]),
            new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new Error('Export resources timed out')), timeoutMs); }),
        ]);
        checkCurrent();
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        cleanup.forEach(dispose => dispose());
    }
}
