import { isAuthorHiddenElement } from './authored-visibility';

export interface DocumentPosition { line?: number; anchor?: string }

export interface SourceLineLookupOptions {
    /** When progressive slices are still pending, suppress out-of-window nearest-line fallback (W23-08). */
    progressiveDirection?: 'none' | 'append' | 'prepend';
    /** Returns true when an unmounted progressive slice or relocated footnote still covers `line` (W26-05). */
    hasPendingLine?: (line: number) => boolean;
    /** Require an exact covering block instead of clamping to a neighboring or final row (F-03). */
    exactOnly?: boolean;
    /** Optional override for whether an exact covering node is revealable/navigable (R43 F-16). */
    isRevealable?: (el: HTMLElement) => boolean;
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
    // Prefer smaller ranges and then deeper nested blocks, choosing a revealable exact candidate
    // ahead of permanently author-hidden siblings while preserving all-hidden controls (R43 F-16).
    const compareCovering = (a: HTMLElement, b: HTMLElement): number => {
        const range = (el: HTMLElement) => endLineOf(el) - Number(el.dataset.sourceLine);
        return range(a) - range(b) || (a.contains(b) ? 1 : b.contains(a) ? -1 : 0);
    };
    if (covering.length) {
        const isRevealable = options?.isRevealable ?? ((el: HTMLElement) => !isAuthorHiddenElement(el, root, { includeAriaHidden: false }));
        const revealable = covering.filter(isRevealable);
        if (revealable.length) {
            revealable.sort(compareCovering);
            return revealable[0];
        }
        covering.sort(compareCovering);
        return covering[0];
    }
    if (options?.exactOnly) return null;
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

export interface TSVSourceLineSpan {
    /** 1-based document line number corresponding to this TSV source line. */
    lineNumber: number;
    /** 0-based UTF-16 start offset within the `<pre>` text content. */
    startOffset: number;
    /** 0-based UTF-16 exclusive end offset (before line break) within the `<pre>` text content. */
    endOffset: number;
    /** Total number of lines in the `<pre>` text content. */
    totalLines: number;
    /** 0-based line index within the `<pre>` text content. */
    localIndex: number;
}

/**
 * Resolves a 1-based source line number to exact UTF-16 character offsets inside a TSV source
 * `<pre>` element without splitting or modifying literal tabs and LF/CRLF/CR line endings (F-12).
 */
export function resolveTSVSourceLineSpan(
    text: string,
    line: number,
    firstLineNumber = 1
): TSVSourceLineSpan | null {
    if (!Number.isSafeInteger(line) || !Number.isSafeInteger(firstLineNumber) || firstLineNumber < 1) {
        return null;
    }
    const targetLocalIndex = line - firstLineNumber;
    if (targetLocalIndex < 0) return null;
    if (text.length === 0) {
        return null;
    }
    let currentLine = 0;
    let lineStart = 0;
    let targetStart = -1;
    let targetEnd = -1;
    for (let i = 0; i < text.length; i++) {
        const ch = text.charCodeAt(i);
        if (ch === 13 || ch === 10) {
            if (currentLine === targetLocalIndex) {
                targetStart = lineStart;
                targetEnd = i;
            }
            if (ch === 13 && i + 1 < text.length && text.charCodeAt(i + 1) === 10) {
                i++;
            }
            currentLine++;
            lineStart = i + 1;
        }
    }
    // Match parseTSV line semantics: a final line segment exists when text does not end right
    // after a line terminator, or when the file consists solely of empty newline record(s).
    const hasTrailingContent = lineStart < text.length;
    if (hasTrailingContent) {
        if (currentLine === targetLocalIndex) {
            targetStart = lineStart;
            targetEnd = text.length;
        }
        currentLine++;
    }
    const totalLines = currentLine;
    if (targetStart < 0 || targetLocalIndex >= totalLines) return null;
    return {
        lineNumber: line,
        startOffset: targetStart,
        endOffset: targetEnd,
        totalLines,
        localIndex: targetLocalIndex,
    };
}

/** Builds a DOM Range covering `[startOffset, endOffset]` across text nodes inside `container`. */
export function buildTextRangeForOffsets(
    container: Node,
    startOffset: number,
    endOffset: number
): Range | null {
    const walker = document.createTreeWalker(container, NodeFilter.SHOW_TEXT);
    let current = 0;
    let startNode: Text | null = null;
    let startPos = 0;
    let endNode: Text | null = null;
    let endPos = 0;
    let lastTextNode: Text | null = null;
    let node = walker.nextNode() as Text | null;
    while (node) {
        const len = node.data.length;
        lastTextNode = node;
        if (!startNode && startOffset <= current + len) {
            startNode = node;
            startPos = Math.max(0, startOffset - current);
        }
        if (!endNode && endOffset <= current + len) {
            endNode = node;
            endPos = Math.max(0, endOffset - current);
            break;
        }
        current += len;
        node = walker.nextNode() as Text | null;
    }
    if (!startNode && lastTextNode && startOffset === current) {
        startNode = lastTextNode;
        startPos = lastTextNode.data.length;
    }
    if (!endNode && lastTextNode && endOffset === current) {
        endNode = lastTextNode;
        endPos = lastTextNode.data.length;
    }
    if (!startNode || !endNode) return null;
    const range = document.createRange();
    range.setStart(startNode, startPos);
    range.setEnd(endNode, endPos);
    return range;
}
