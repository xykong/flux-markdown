const PRINT_DEFAULT_CONTENT_WIDTH_PX = 680;
const MIN_PRINT_READABLE_SCALE = 0.5;

function measureMathSVGWidthPx(svg: SVGSVGElement, rootFontSizePx: number): number {
    const rectWidth = svg.getBoundingClientRect().width;
    if (Number.isFinite(rectWidth) && rectWidth > 0) return rectWidth;
    const rawWidth = svg.getAttribute('width')?.trim() || '';
    const exMatch = /^([\d.]+)ex$/i.exec(rawWidth);
    if (exMatch) {
        return Number(exMatch[1]) * (rootFontSizePx * 0.5);
    }
    const pxMatch = /^([\d.]+)(?:px)?$/i.exec(rawWidth);
    if (pxMatch) {
        return Number(pxMatch[1]);
    }
    return 0;
}

/**
 * Computes the printable available width for a math node by taking the minimum of the
 * overall printable root width and any narrower ancestor container (such as a table cell,
 * list item, or blockquote) so inline equations in narrow columns also fit cleanly (W8-10).
 */
function printableContainerWidthPx(node: HTMLElement, root: HTMLElement, fallbackWidthPx: number): number {
    let available = fallbackWidthPx;
    let cur = node.parentElement;
    while (cur && cur !== root) {
        if (/^(TD|TH|LI|BLOCKQUOTE|P)$/i.test(cur.tagName) && cur.clientWidth > 0) {
            const st = typeof getComputedStyle === 'function' ? getComputedStyle(cur) : null;
            const pad = (parseFloat(st?.paddingLeft || '') || 0) + (parseFloat(st?.paddingRight || '') || 0);
            const inner = cur.clientWidth - pad;
            if (Number.isFinite(inner) && inner > 0) {
                available = Math.min(available, Math.max(80, inner));
            }
        }
        cur = cur.parentElement;
    }
    return available;
}

/**
 * Temporary semantic grouping AND local print-fit policy for overwide display AND inline equations (W7-15, W8-10).
 * Original DOM nodes and inline dimensions are completely restored when the returned undo runs.
 */
export function prepareMathPrint(root: HTMLElement, printableWidthPx?: number): () => void {
    const groups: HTMLElement[] = [];
    const styleRestores: Array<() => void> = [];

    const rootStyle = typeof getComputedStyle === 'function' ? getComputedStyle(root) : null;
    const rootFontSizePx = parseFloat(rootStyle?.fontSize || '') || 16;
    const padX = (parseFloat(rootStyle?.paddingLeft || '') || 0) + (parseFloat(rootStyle?.paddingRight || '') || 0);
    const measuredRootWidth = root.clientWidth > 0 ? Math.max(240, root.clientWidth - padX) : PRINT_DEFAULT_CONTENT_WIDTH_PX;
    const targetWidthPx = printableWidthPx && printableWidthPx > 0
        ? printableWidthPx
        : Math.min(measuredRootWidth, PRINT_DEFAULT_CONTENT_WIDTH_PX);

    root.querySelectorAll<HTMLElement>('div.flux-math-source, span.flux-math-source').forEach(node => {
        const svg = node.querySelector<SVGSVGElement>('mjx-container > svg');
        if (!svg) return;
        const isInline = node.tagName === 'SPAN';
        const availableWidthPx = isInline ? printableContainerWidthPx(node, root, targetWidthPx) : targetWidthPx;
        const measuredPx = measureMathSVGWidthPx(svg, rootFontSizePx);
        if (!Number.isFinite(measuredPx) || measuredPx <= availableWidthPx) return;

        const prevMaxWidth = svg.style.maxWidth;
        const prevWidth = svg.style.width;
        const prevHeight = svg.style.height;
        const prevNodeDisplay = node.style.display;
        const prevNodeMaxWidth = node.style.maxWidth;
        const prevScaleAttr = node.getAttribute('data-math-print-scale');
        const prevOverflowAttr = node.getAttribute('data-math-print-overflow');

        const idealScale = availableWidthPx / measuredPx;
        const appliedScale = Math.max(MIN_PRINT_READABLE_SCALE, idealScale);
        const fittedPx = Math.round(measuredPx * appliedScale * 100) / 100;

        if (isInline) {
            node.style.display = 'inline-block';
            node.style.maxWidth = '100%';
        }
        svg.style.width = `${fittedPx}px`;
        svg.style.maxWidth = '100%';
        svg.style.height = 'auto';
        node.setAttribute('data-math-print-scale', appliedScale.toFixed(3));
        if (idealScale < MIN_PRINT_READABLE_SCALE) {
            node.setAttribute('data-math-print-overflow', 'true');
        }

        styleRestores.push(() => {
            svg.style.maxWidth = prevMaxWidth;
            svg.style.width = prevWidth;
            svg.style.height = prevHeight;
            if (isInline) {
                node.style.display = prevNodeDisplay;
                node.style.maxWidth = prevNodeMaxWidth;
            }
            if (prevScaleAttr === null) node.removeAttribute('data-math-print-scale');
            else node.setAttribute('data-math-print-scale', prevScaleAttr);
            if (prevOverflowAttr === null) node.removeAttribute('data-math-print-overflow');
            else node.setAttribute('data-math-print-overflow', prevOverflowAttr);
        });
    });

    root.querySelectorAll('h1,h2,h3,h4,h5,h6,p').forEach(heading => {
        if (heading.tagName === 'P') {
            const text = heading.textContent?.trim() || '';
            if (text.length > 200 || !/[:：]$/.test(text) || heading.querySelector('mjx-container')) return;
        }
        const next = heading.nextElementSibling;
        if (!next?.matches('div.flux-math-source, .block-copy-host')) return;
        if (next.classList.contains('block-copy-host') && !next.querySelector('div.flux-math-source')) return;
        const group = document.createElement('div');
        group.className = 'math-print-group';
        heading.before(group); group.append(heading, next); groups.push(group);
    });
    return () => {
        for (const restore of styleRestores) restore();
        groups.forEach(group => { if (group.parentNode) group.replaceWith(...Array.from(group.childNodes)); });
    };
}
