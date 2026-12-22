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
 * Temporary semantic grouping AND local print-fit policy for overwide display equations (W7-15).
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

    root.querySelectorAll<HTMLElement>('div.flux-math-source').forEach(block => {
        const svg = block.querySelector<SVGSVGElement>('mjx-container > svg');
        if (!svg) return;
        const measuredPx = measureMathSVGWidthPx(svg, rootFontSizePx);
        if (!Number.isFinite(measuredPx) || measuredPx <= targetWidthPx) return;

        const prevMaxWidth = svg.style.maxWidth;
        const prevWidth = svg.style.width;
        const prevHeight = svg.style.height;
        const prevScaleAttr = block.getAttribute('data-math-print-scale');
        const prevOverflowAttr = block.getAttribute('data-math-print-overflow');

        const idealScale = targetWidthPx / measuredPx;
        const appliedScale = Math.max(MIN_PRINT_READABLE_SCALE, idealScale);
        const fittedPx = Math.round(measuredPx * appliedScale * 100) / 100;

        svg.style.width = `${fittedPx}px`;
        svg.style.maxWidth = '100%';
        svg.style.height = 'auto';
        block.setAttribute('data-math-print-scale', appliedScale.toFixed(3));
        if (idealScale < MIN_PRINT_READABLE_SCALE) {
            block.setAttribute('data-math-print-overflow', 'true');
        }

        styleRestores.push(() => {
            svg.style.maxWidth = prevMaxWidth;
            svg.style.width = prevWidth;
            svg.style.height = prevHeight;
            if (prevScaleAttr === null) block.removeAttribute('data-math-print-scale');
            else block.setAttribute('data-math-print-scale', prevScaleAttr);
            if (prevOverflowAttr === null) block.removeAttribute('data-math-print-overflow');
            else block.setAttribute('data-math-print-overflow', prevOverflowAttr);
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
