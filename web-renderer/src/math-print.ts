import { originalMathSource } from './math-source-store';
import { originalDiagramSource } from './diagram-source-store';
import { markRendererOwned } from './renderer-owned';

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
 * Temporary semantic grouping AND local print-fit policy for overwide display, inline, and
 * transpiled Typst MathJax equations (W7-15, W8-10, W22-16, W22-37).
 * Original DOM nodes and inline dimensions are completely restored when the returned undo runs.
 */
export function prepareMathPrint(root: HTMLElement, printableWidthPx?: number): () => void {
    const groups: HTMLElement[] = [];
    const styleRestores: Array<() => void> = [];
    const temporaryFallbacks: HTMLElement[] = [];

    const rootStyle = typeof getComputedStyle === 'function' ? getComputedStyle(root) : null;
    const rootFontSizePx = parseFloat(rootStyle?.fontSize || '') || 16;
    const padX = (parseFloat(rootStyle?.paddingLeft || '') || 0) + (parseFloat(rootStyle?.paddingRight || '') || 0);
    const measuredRootWidth = root.clientWidth > 0 ? Math.max(240, root.clientWidth - padX) : PRINT_DEFAULT_CONTENT_WIDTH_PX;
    const targetWidthPx = printableWidthPx && printableWidthPx > 0
        ? printableWidthPx
        : Math.min(measuredRootWidth, PRINT_DEFAULT_CONTENT_WIDTH_PX);

    root.querySelectorAll<HTMLElement>(
        'div.flux-math-source, span.flux-math-source, div.typst-math-block.typst-transpiled'
    ).forEach(node => {
        const svg = node.querySelector<SVGSVGElement>('mjx-container > svg');
        if (!svg) return;
        const isPhrasing = node.tagName === 'SPAN';
        const isInline = isPhrasing && !node.classList.contains('flux-math-display-inline');
        // Apply narrower ancestor container widths (blockquote, list item, table cell) to display
        // and transpiled equations as well as inline spans so scale and readable source fallback
        // match the real printable column width (W26-09).
        const availableWidthPx = printableContainerWidthPx(node, root, targetWidthPx);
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
        // Fit strictly within `availableWidthPx` (`max-width: 100%`) so the recorded print scale
        // always matches the final used width rather than claiming 0.500 when clamped lower (W22-37).
        const usedWidthPx = Math.round(availableWidthPx * 100) / 100;
        const actualScale = usedWidthPx / measuredPx;

        if (isInline) {
            node.style.display = 'inline-block';
            node.style.maxWidth = '100%';
        }
        svg.style.width = `${usedWidthPx}px`;
        svg.style.maxWidth = '100%';
        svg.style.height = 'auto';
        node.setAttribute('data-math-print-scale', actualScale.toFixed(3));

        if (idealScale < MIN_PRINT_READABLE_SCALE) {
            node.setAttribute('data-math-print-overflow', 'true');
            // Resolve source directly on `node` or its enclosing registered Typst wrapper (W23-04).
            const sourceText = originalMathSource(node)
                ?? originalDiagramSource(node)?.source
                ?? (node.parentElement ? originalDiagramSource(node.parentElement)?.source : undefined);
            if (sourceText && !isInline) {
                const fallback = document.createElement(isPhrasing ? 'span' : 'pre');
                fallback.className = 'math-print-overflow-source';
                fallback.textContent = sourceText;
                markRendererOwned(fallback, 'ui-control');
                node.appendChild(fallback);
                temporaryFallbacks.push(fallback);
            }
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
        // Inspect intervening DOM siblings (not just nextElementSibling) so visible text nodes
        // between a heading and a formula are never reordered past the formula during or after print (WR-10).
        const betweenNodes: Node[] = [];
        let cursor: ChildNode | null = heading.nextSibling;
        while (cursor) {
            if (cursor.nodeType === Node.COMMENT_NODE) {
                betweenNodes.push(cursor);
                cursor = cursor.nextSibling;
                continue;
            }
            if (cursor.nodeType === Node.TEXT_NODE) {
                if (!(cursor.textContent || '').trim()) {
                    betweenNodes.push(cursor);
                    cursor = cursor.nextSibling;
                    continue;
                }
                return;
            }
            break;
        }
        if (!(cursor instanceof Element)) return;
        const next = cursor;
        const isTypstWrapper = next.tagName === 'DIV' && !!next.querySelector(':scope > div.typst-math-block');
        const isMathSibling = next.matches('div.flux-math-source, div.typst-math-block')
            || (next.classList.contains('block-copy-host') && !!next.querySelector('div.flux-math-source'))
            || isTypstWrapper;
        if (!isMathSibling) return;
        const group = document.createElement('div');
        group.className = 'math-print-group';
        heading.before(group);
        group.append(heading, ...betweenNodes, next);
        groups.push(group);
    });
    return () => {
        for (const fallback of temporaryFallbacks) fallback.remove();
        for (const restore of styleRestores) restore();
        groups.forEach(group => {
            if (!group.parentNode) return;
            const frag = document.createDocumentFragment();
            while (group.firstChild) frag.appendChild(group.firstChild);
            group.replaceWith(frag);
        });
    };
}
