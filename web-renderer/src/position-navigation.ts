export interface DocumentPosition { line?: number; anchor?: string }

export interface SourceLineLookupOptions {
    /** When progressive slices are still pending, suppress out-of-window nearest-line fallback (W23-08). */
    progressiveDirection?: 'none' | 'append' | 'prepend';
    /** Returns true when an unmounted progressive slice or relocated footnote still covers `line` (W26-05). */
    hasPendingLine?: (line: number) => boolean;
}

export function findSourceLineTarget(
    root: HTMLElement,
    line: number,
    options?: SourceLineLookupOptions
): HTMLElement | null {
    if (!Number.isSafeInteger(line) || line < 1) return null;
    const nodes = Array.from(root.querySelectorAll<HTMLElement>('[data-source-line]'))
        .filter(node => Number.isFinite(Number(node.dataset.sourceLine)));
    if (nodes.length === 0) return null;
    const endLineOf = (el: HTMLElement): number => {
        const navEnd = Number(el.dataset.navLineEnd);
        if (Number.isFinite(navEnd)) return navEnd;
        const sourceEnd = Number(el.dataset.sourceLineEnd);
        if (Number.isFinite(sourceEnd)) return sourceEnd;
        return Number(el.dataset.sourceLine);
    };
    const covering = nodes.filter(node => {
        const start = Number(node.dataset.sourceLine);
        return start <= line && endLineOf(node) >= line;
    });
    // Prefer smaller ranges and then deeper nested blocks.
    covering.sort((a,b) => {
        const range = (el:HTMLElement) => endLineOf(el) - Number(el.dataset.sourceLine);
        return range(a) - range(b) || (a.contains(b) ? 1 : b.contains(a) ? -1 : 0);
    });
    if (covering.length) return covering[0];
    const progressive = options?.progressiveDirection ?? 'none';
    if (progressive !== 'none' && options?.hasPendingLine?.(line)) {
        // An unmounted slice (e.g. relocated `<section class="footnotes">` at document end) holds
        // an exact target covering `line`; defer instead of jumping to an unrelated later block (W26-05).
        return null;
    }
    const following = nodes.filter(node => Number(node.dataset.sourceLine) > line)
        .sort((a,b) => Number(a.dataset.sourceLine) - Number(b.dataset.sourceLine));
    if (progressive === 'append') {
        // Later slices have not mounted yet: accept only a following block proving `line` lies
        // inside a blank gap within the already-mounted prefix; never clamp to the last early block.
        return following[0] || null;
    }
    if (progressive === 'prepend') {
        // Earlier slices have not mounted yet: accept only if a mounted block already precedes `line`.
        const hasPreceding = nodes.some(node => Number(node.dataset.sourceLine) <= line);
        if (!hasPreceding) return null;
        return following[0] || nodes.sort((a,b) => Number(b.dataset.sourceLine) - Number(a.dataset.sourceLine))[0] || null;
    }
    return following[0] || nodes.sort((a,b) => Number(b.dataset.sourceLine) - Number(a.dataset.sourceLine))[0] || null;
}
