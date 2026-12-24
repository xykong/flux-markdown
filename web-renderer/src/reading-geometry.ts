// Older WebKit divides client rects by CSS zoom even though pointer and
// scrolling APIs use viewport coordinates. Detect the behavior, not the OS.
let legacyElements: boolean | undefined;
let legacyRanges: boolean | undefined;

export function resetReadingGeometryProbeForTesting(): void {
    legacyElements = undefined;
    legacyRanges = undefined;
}

function measureClientRects(): void {
    const probe = document.createElement('span');
    probe.style.cssText = 'position:fixed;top:0;left:0;visibility:hidden;pointer-events:none;font:16px monospace';
    probe.textContent = 'MMMM';
    document.body.append(probe);
    const range = document.createRange();
    range.selectNodeContents(probe);
    const elementWidth = probe.getBoundingClientRect().width;
    const hasRangeRect = typeof range.getBoundingClientRect === 'function';
    const rangeWidth = hasRangeRect ? range.getBoundingClientRect().width : 0;
    probe.style.setProperty('zoom', '2');
    legacyElements = elementWidth > 0 && probe.getBoundingClientRect().width < elementWidth * 1.5;
    legacyRanges = hasRangeRect && rangeWidth > 0 && range.getBoundingClientRect().width < rangeWidth * 1.5;
    probe.remove();
}

export function readingRect(target: Element | Range): DOMRect {
    const rect = target.getBoundingClientRect();
    const isRange = target instanceof Range;
    const node = isRange ? target.commonAncestorContainer : target;
    const element = node instanceof Element ? node : node.parentElement;
    const root = element?.closest<HTMLElement>('#markdown-preview');
    // CSS zoom is applied exclusively to `#markdown-preview`. Elements outside it (such as a
    // focused diagram reparented into `#diagram-focus` under `document.body`) use unzoomed
    // viewport coordinates and must never inherit `--zoom-scale` in legacy WebKit mode (W20-16).
    if (!root) return rect;
    const zoom = parseFloat(root.style.getPropertyValue('zoom') || '')
        || parseFloat(document.documentElement.style.getPropertyValue('--zoom-scale') || '')
        || 1;
    if (zoom === 1 || element?.closest('.diagram-tools')) return rect;
    if (legacyElements === undefined) measureClientRects();
    if (!(isRange ? legacyRanges : legacyElements)) return rect;
    // WebKit subtracts the document scroll offset after removing zoom from
    // the document-space rect. Undo that subtraction before scaling.
    return new DOMRect(
        (rect.x + window.scrollX) * zoom - window.scrollX,
        (rect.y + window.scrollY) * zoom - window.scrollY,
        rect.width * zoom,
        rect.height * zoom,
    );
}

/**
 * Computes an element's `scroll-margin-top` in viewport pixels so jump restoration and active-heading
 * tracking agree at any CSS preview zoom level (e.g. 200% zoom -> 2x viewport margin — W25-14).
 */
export function viewportScrollMarginTop(target: Element, root?: HTMLElement | null, zoomOverride?: number): number | undefined {
    const raw = parseFloat(getComputedStyle(target).scrollMarginTop);
    if (!Number.isFinite(raw)) return undefined;
    const previewRoot = root ?? target.closest<HTMLElement>('#markdown-preview');
    const zoom = zoomOverride !== undefined && Number.isFinite(zoomOverride) && zoomOverride > 0
        ? zoomOverride
        : (parseFloat(previewRoot?.style.getPropertyValue('zoom') || '')
            || parseFloat(document.documentElement.style.getPropertyValue('--zoom-scale') || '')
            || 1);
    return raw * zoom;
}
