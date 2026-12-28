import { isRendererOwned } from './renderer-owned';

export interface DOMPointAnchor {
    node: Node;
    offset: number;
}

export interface SourceSelectionAnchor {
    sourceLine: string | null;
    survivingRowIndex: number;
    charOffset: number;
}

export function isOwnedRemovedDiffNode(node: Node, boundary: Element): boolean {
    let cur: Element | null = node instanceof Element ? node : node.parentElement;
    while (cur && cur !== boundary) {
        if (cur.classList.contains('diff-char-removed') && isRendererOwned(cur, 'diff-marker')) {
            return true;
        }
        cur = cur.parentElement;
    }
    return false;
}

export function survivingSourceRows(root: HTMLElement): HTMLElement[] {
    return Array.from(root.querySelectorAll<HTMLElement>('.source-diff-line:not(.diff-exiting)'));
}

export function survivingRowTextLength(row: HTMLElement): number {
    let total = 0;
    const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
    for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
        if (!isOwnedRemovedDiffNode(text, row)) total += text.data.length;
    }
    return total;
}

export function compareDomPoints(aNode: Node, aOffset: number, bNode: Node, bOffset: number): number {
    try {
        const ra = document.createRange();
        ra.setStart(aNode, aOffset);
        ra.collapse(true);
        const rb = document.createRange();
        rb.setStart(bNode, bOffset);
        rb.collapse(true);
        return ra.compareBoundaryPoints(Range.START_TO_START, rb);
    } catch {
        return 0;
    }
}

export function applyRestoredSelection(
    liveSel: Selection,
    startPt: DOMPointAnchor,
    endPt: DOMPointAnchor
): void {
    try {
        if (typeof liveSel.setBaseAndExtent === 'function') {
            liveSel.setBaseAndExtent(startPt.node, startPt.offset, endPt.node, endPt.offset);
        } else if (typeof liveSel.collapse === 'function' && typeof liveSel.extend === 'function') {
            liveSel.collapse(startPt.node, startPt.offset);
            liveSel.extend(endPt.node, endPt.offset);
        } else {
            const backward = compareDomPoints(startPt.node, startPt.offset, endPt.node, endPt.offset) > 0;
            const r = document.createRange();
            r.setStart(backward ? endPt.node : startPt.node, backward ? endPt.offset : startPt.offset);
            r.setEnd(backward ? startPt.node : endPt.node, backward ? startPt.offset : endPt.offset);
            liveSel.removeAllRanges();
            liveSel.addRange(r);
        }
    } catch { /* ignore invalid restored range */ }
}

/**
 * Anchors a Source View selection endpoint by `data-source-line` + character offset in surviving
 * source text (excluding `.diff-exiting` rows and `.diff-char-removed` spans) so exiting diff
 * timers, diff mark clearing, Find clearing, or print never shift restored selections (W14-11, W22-23).
 */
export function captureSourceSelectionPoint(
    root: HTMLElement,
    rows: HTMLElement[],
    node: Node,
    offset: number
): SourceSelectionAnchor | null {
    const el = node instanceof Element ? node : node.parentElement;
    const row = el?.closest<HTMLElement>('.source-diff-line');
    if (!row || !root.contains(row) || row.classList.contains('diff-exiting')) return null;
    const survivingRowIndex = rows.indexOf(row);
    if (survivingRowIndex < 0) return null;
    const sourceLine = row.getAttribute('data-source-line');
    try {
        const prefixRange = document.createRange();
        prefixRange.selectNodeContents(row);
        prefixRange.setEnd(node, offset);
        let charOffset = 0;
        const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
        for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
            if (isOwnedRemovedDiffNode(text, row)) continue;
            if (text === node) {
                charOffset += Math.max(0, Math.min(offset, text.data.length));
                break;
            }
            const nodeRange = document.createRange();
            nodeRange.selectNodeContents(text);
            if (prefixRange.compareBoundaryPoints(Range.START_TO_END, nodeRange) <= 0) break;
            if (prefixRange.compareBoundaryPoints(Range.END_TO_END, nodeRange) >= 0) {
                charOffset += text.data.length;
            } else {
                const partial = document.createRange();
                partial.setStart(text, 0);
                partial.setEnd(node, offset);
                charOffset += partial.toString().length;
                break;
            }
        }
        return { sourceLine, survivingRowIndex, charOffset };
    } catch {
        return null;
    }
}

export function captureMarkdownSourceSelectionAnchors(
    root: HTMLElement,
    sel: Selection
): { anchor: SourceSelectionAnchor; focus: SourceSelectionAnchor } | null {
    if (!sel.anchorNode || !sel.focusNode) return null;
    const rows = survivingSourceRows(root);
    if (rows.length === 0) return null;
    const isBackward = compareDomPoints(sel.anchorNode, sel.anchorOffset, sel.focusNode, sel.focusOffset) > 0;
    const startNode = isBackward ? sel.focusNode : sel.anchorNode;
    const startOffset = isBackward ? sel.focusOffset : sel.anchorOffset;
    const endNode = isBackward ? sel.anchorNode : sel.focusNode;
    const endOffset = isBackward ? sel.anchorOffset : sel.focusOffset;

    let startAnchor = captureSourceSelectionPoint(root, rows, startNode, startOffset);
    if (!startAnchor) {
        for (let i = 0; i < rows.length; i++) {
            const row = rows[i];
            if (compareDomPoints(row, row.childNodes.length, startNode, startOffset) > 0) {
                startAnchor = {
                    sourceLine: row.getAttribute('data-source-line'),
                    survivingRowIndex: i,
                    charOffset: 0,
                };
                break;
            }
        }
    }
    let endAnchor = captureSourceSelectionPoint(root, rows, endNode, endOffset);
    if (!endAnchor) {
        for (let i = rows.length - 1; i >= 0; i--) {
            const row = rows[i];
            if (compareDomPoints(row, 0, endNode, endOffset) < 0) {
                endAnchor = {
                    sourceLine: row.getAttribute('data-source-line'),
                    survivingRowIndex: i,
                    charOffset: survivingRowTextLength(row),
                };
                break;
            }
        }
    }
    if (!startAnchor || !endAnchor) return null;
    if (
        startAnchor.survivingRowIndex > endAnchor.survivingRowIndex ||
        (startAnchor.survivingRowIndex === endAnchor.survivingRowIndex && startAnchor.charOffset >= endAnchor.charOffset)
    ) {
        return null;
    }
    return isBackward
        ? { anchor: endAnchor, focus: startAnchor }
        : { anchor: startAnchor, focus: endAnchor };
}

export function resolveSourceSelectionPoint(
    root: HTMLElement,
    rows: HTMLElement[],
    anchor: SourceSelectionAnchor
): DOMPointAnchor | null {
    let row: HTMLElement | undefined;
    if (anchor.sourceLine) {
        row = rows.find(r => r.getAttribute('data-source-line') === anchor.sourceLine);
    }
    if (!row) row = rows[anchor.survivingRowIndex];
    if (!row || !row.isConnected || !root.contains(row)) return null;
    let remaining = anchor.charOffset;
    const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
    let lastText: Text | null = null;
    for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
        if (isOwnedRemovedDiffNode(text, row)) continue;
        lastText = text;
        if (remaining <= text.data.length) {
            return { node: text, offset: remaining };
        }
        remaining -= text.data.length;
    }
    if (lastText) return { node: lastText, offset: lastText.data.length };
    return { node: row, offset: 0 };
}

const NON_SELECTABLE_TEXT_TAGS = new Set([
    'style', 'script', 'defs', 'metadata', 'title', 'desc', 'noscript', 'template',
]);

export function isTransientSelectionControl(node: Node, boundary: Element): boolean {
    let cur: Element | null = node instanceof Element ? node : node.parentElement;
    while (cur && cur !== boundary) {
        if (
            NON_SELECTABLE_TEXT_TAGS.has(cur.localName.toLowerCase()) ||
            isRendererOwned(cur, 'ui-control') ||
            isRendererOwned(cur, 'diff-marker') ||
            isRendererOwned(cur, 'blockquote-placeholder')
        ) {
            return true;
        }
        cur = cur.parentElement;
    }
    return false;
}

export function capturePreSelectionOffset(
    pre: HTMLElement,
    node: Node,
    offset: number,
    skipTransient = false
): number | null {
    if (compareDomPoints(node, offset, pre, 0) <= 0) return 0;
    let totalLen = 0;
    const walkerAll = document.createTreeWalker(pre, NodeFilter.SHOW_TEXT);
    for (let t = walkerAll.nextNode() as Text | null; t; t = walkerAll.nextNode() as Text | null) {
        if (skipTransient && isTransientSelectionControl(t, pre)) continue;
        totalLen += t.data.length;
    }
    if (compareDomPoints(node, offset, pre, pre.childNodes.length) >= 0) return totalLen;
    try {
        const prefixRange = document.createRange();
        prefixRange.selectNodeContents(pre);
        prefixRange.setEnd(node, offset);
        let charOffset = 0;
        const walker = document.createTreeWalker(pre, NodeFilter.SHOW_TEXT);
        for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
            if (skipTransient && isTransientSelectionControl(text, pre)) continue;
            if (text === node) {
                charOffset += Math.max(0, Math.min(offset, text.data.length));
                break;
            }
            const nodeRange = document.createRange();
            nodeRange.selectNodeContents(text);
            if (prefixRange.compareBoundaryPoints(Range.START_TO_END, nodeRange) <= 0) break;
            if (prefixRange.compareBoundaryPoints(Range.END_TO_END, nodeRange) >= 0) {
                charOffset += text.data.length;
            } else {
                const partial = document.createRange();
                partial.setStart(text, 0);
                partial.setEnd(node, offset);
                charOffset += partial.toString().length;
                break;
            }
        }
        return charOffset;
    } catch {
        return null;
    }
}

export function resolvePreSelectionOffset(
    pre: HTMLElement,
    targetOffset: number,
    skipTransient = false
): DOMPointAnchor {
    let remaining = Math.max(0, targetOffset);
    const walker = document.createTreeWalker(pre, NodeFilter.SHOW_TEXT);
    let lastText: Text | null = null;
    for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
        if (skipTransient && isTransientSelectionControl(text, pre)) continue;
        lastText = text;
        if (remaining <= text.data.length) {
            return { node: text, offset: remaining };
        }
        remaining -= text.data.length;
    }
    if (lastText) return { node: lastText, offset: lastText.data.length };
    return { node: pre, offset: 0 };
}

// Unit-indexed selection capture/restore counting both visible text characters AND atomic
// void/replaced elements (`img`, `br`, `hr`, and textless inline `<svg>`) as 1 unit each (W20-08, W21-09).
const PREVIEW_SELECTION_ATOMIC_TAGS = new Set(['IMG', 'BR', 'HR']);

function isTextlessAtomicSvg(el: Element, block: Element): boolean {
    if (el.tagName.toUpperCase() !== 'SVG') return false;
    if (el.parentElement?.closest('svg')) return false;
    if (isTransientSelectionControl(el, block)) return false;
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    for (let t = walker.nextNode() as Text | null; t; t = walker.nextNode() as Text | null) {
        if (!/\S/.test(t.data) || isTransientSelectionControl(t, block)) continue;
        return false;
    }
    return true;
}

function isInsideAtomicSvg(node: Node, block: Element): boolean {
    let cur: Element | null = node.parentElement;
    while (cur && cur !== block) {
        if (cur.tagName.toUpperCase() === 'SVG' && isTextlessAtomicSvg(cur, block)) return true;
        cur = cur.parentElement;
    }
    return false;
}

function isAtomicPreviewSelectionElement(el: Element, block: Element): boolean {
    if (isTransientSelectionControl(el, block)) return false;
    if (PREVIEW_SELECTION_ATOMIC_TAGS.has(el.tagName.toUpperCase())) return true;
    return isTextlessAtomicSvg(el, block);
}

export function captureElementSelectionOffset(block: Element, node: Node, offset: number): number | null {
    if (compareDomPoints(node, offset, block, 0) <= 0) return 0;
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    let units = 0;
    for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
        if (cur.nodeType === Node.TEXT_NODE) {
            const text = cur as Text;
            if (isTransientSelectionControl(text, block) || isInsideAtomicSvg(text, block)) continue;
            if (text === node) {
                return units + Math.max(0, Math.min(offset, text.data.length));
            }
            const cmpStart = compareDomPoints(node, offset, text, 0);
            if (cmpStart <= 0) return units;
            const cmpEnd = compareDomPoints(node, offset, text, text.data.length);
            if (cmpEnd >= 0) {
                units += text.data.length;
            } else {
                return units;
            }
        } else if (cur instanceof Element && isAtomicPreviewSelectionElement(cur, block)) {
            if (isInsideAtomicSvg(cur, block)) continue;
            const parent = cur.parentNode;
            if (!parent) continue;
            const childIdx = Array.prototype.indexOf.call(parent.childNodes, cur);
            if (childIdx < 0) continue;
            const cmpBefore = compareDomPoints(node, offset, parent, childIdx);
            if (cmpBefore <= 0) return units;
            const cmpAfter = compareDomPoints(node, offset, parent, childIdx + 1);
            if (cmpAfter >= 0) {
                units += 1;
            } else {
                return units;
            }
        }
    }
    return units;
}

export function resolveElementSelectionOffset(block: Element, targetOffset: number): DOMPointAnchor {
    let remaining = Math.max(0, targetOffset);
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    let lastPoint: DOMPointAnchor | null = null;
    for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
        if (cur.nodeType === Node.TEXT_NODE) {
            const text = cur as Text;
            if (isTransientSelectionControl(text, block) || isInsideAtomicSvg(text, block)) continue;
            if (remaining <= text.data.length) {
                return { node: text, offset: remaining };
            }
            remaining -= text.data.length;
            lastPoint = { node: text, offset: text.data.length };
        } else if (cur instanceof Element && isAtomicPreviewSelectionElement(cur, block)) {
            if (isInsideAtomicSvg(cur, block)) continue;
            const parent = cur.parentNode;
            if (!parent) continue;
            const childIdx = Array.prototype.indexOf.call(parent.childNodes, cur);
            if (childIdx < 0) continue;
            if (remaining === 0) {
                return { node: parent, offset: childIdx };
            }
            if (remaining === 1) {
                return { node: parent, offset: childIdx + 1 };
            }
            remaining -= 1;
            lastPoint = { node: parent, offset: childIdx + 1 };
        }
    }
    if (lastPoint) return lastPoint;
    return { node: block, offset: 0 };
}

function isTransientRootChild(node: Node): boolean {
    return node instanceof Element && (
        isRendererOwned(node, 'diff-marker') ||
        isRendererOwned(node, 'ui-control') ||
        isRendererOwned(node, 'blockquote-placeholder')
    );
}

type CapturedPreviewEndpoint =
    | { kind: 'block'; blockRef: Element; blockIdx: number; charOffset: number }
    | { kind: 'root-boundary'; prevNode: Node | null; nextNode: Node | null; fallbackIndex: number }
    | { kind: 'root-direct-text'; prevElement: Element | null; charOffset: number };

function directChildNodes(parent: Node): ChildNode[] {
    const out: ChildNode[] = [];
    for (let cur = parent.firstChild; cur; cur = cur.nextSibling) {
        out.push(cur);
    }
    return out;
}

function stableRootElements(root: HTMLElement): Element[] {
    const out: Element[] = [];
    for (let cur = root.firstChild; cur; cur = cur.nextSibling) {
        if (cur.nodeType === 1 && !isTransientRootChild(cur)) out.push(cur as Element);
    }
    return out;
}

function capturePreviewEndpoint(
    root: HTMLElement,
    blocks: Element[],
    node: Node,
    offset: number
): CapturedPreviewEndpoint | null {
    if (node === root) {
        const children = directChildNodes(root);
        const clampedOffset = Math.max(0, Math.min(offset, children.length));
        let prevNode: Node | null = null;
        for (let i = clampedOffset - 1; i >= 0; i--) {
            if (!isTransientRootChild(children[i])) {
                prevNode = children[i];
                break;
            }
        }
        let nextNode: Node | null = null;
        for (let i = clampedOffset; i < children.length; i++) {
            if (!isTransientRootChild(children[i])) {
                nextNode = children[i];
                break;
            }
        }
        return { kind: 'root-boundary', prevNode, nextNode, fallbackIndex: clampedOffset };
    }

    if (node.parentNode === root && node.nodeType === Node.TEXT_NODE) {
        let prevElement: Element | null = null;
        let charOffset = Math.max(0, Math.min(offset, (node as Text).data.length));
        let sib = node.previousSibling;
        while (sib) {
            if (sib.nodeType === Node.TEXT_NODE) {
                charOffset += (sib as Text).data.length;
            } else if (sib instanceof Element) {
                if (!isTransientRootChild(sib)) {
                    if (isRendererOwned(sib, 'search-highlight')) {
                        charOffset += (sib.textContent || '').length;
                    } else {
                        prevElement = sib;
                        break;
                    }
                }
            }
            sib = sib.previousSibling;
        }
        return { kind: 'root-direct-text', prevElement, charOffset };
    }

    // Handle direct search-highlight span wrapping a direct text node under `root`.
    if (node.parentNode && node.parentNode !== root && node.parentNode.parentNode === root) {
        const directParent = node.parentNode;
        if (directParent instanceof Element && isRendererOwned(directParent, 'search-highlight')) {
            let prevElement: Element | null = null;
            let charOffset = node.nodeType === Node.TEXT_NODE
                ? Math.max(0, Math.min(offset, (node as Text).data.length))
                : captureElementSelectionOffset(directParent, node, offset) ?? 0;
            let sib = directParent.previousSibling;
            while (sib) {
                if (sib.nodeType === Node.TEXT_NODE) {
                    charOffset += (sib as Text).data.length;
                } else if (sib instanceof Element) {
                    if (!isTransientRootChild(sib)) {
                        if (isRendererOwned(sib, 'search-highlight')) {
                            charOffset += (sib.textContent || '').length;
                        } else {
                            prevElement = sib;
                            break;
                        }
                    }
                }
                sib = sib.previousSibling;
            }
            return { kind: 'root-direct-text', prevElement, charOffset };
        }
    }

    let cur: Node | null = node;
    while (cur && cur.parentNode !== root) cur = cur.parentNode;
    if (cur instanceof Element && !isTransientRootChild(cur)) {
        const blockIdx = blocks.indexOf(cur);
        if (blockIdx >= 0) {
            const charOffset = captureElementSelectionOffset(cur, node, offset);
            if (charOffset !== null) {
                return { kind: 'block', blockRef: cur, blockIdx, charOffset };
            }
        }
    }
    return null;
}

function resolvePreviewEndpoint(
    root: HTMLElement,
    liveBlocks: Element[],
    pt: CapturedPreviewEndpoint,
    preferAfterPrev: boolean
): DOMPointAnchor | null {
    if (pt.kind === 'root-boundary') {
        const children = directChildNodes(root);
        const resolveNext = (): DOMPointAnchor | null => {
            if (pt.nextNode && pt.nextNode.parentNode === root) {
                const idx = children.indexOf(pt.nextNode as ChildNode);
                if (idx >= 0) return { node: root, offset: idx };
            }
            return null;
        };
        const resolvePrev = (): DOMPointAnchor | null => {
            if (pt.prevNode && pt.prevNode.parentNode === root) {
                const idx = children.indexOf(pt.prevNode as ChildNode);
                if (idx >= 0) return { node: root, offset: idx + 1 };
            }
            return null;
        };
        if (preferAfterPrev) {
            return resolvePrev() ?? resolveNext() ?? { node: root, offset: Math.min(pt.fallbackIndex, children.length) };
        }
        return resolveNext() ?? resolvePrev() ?? { node: root, offset: Math.min(pt.fallbackIndex, children.length) };
    }

    if (pt.kind === 'root-direct-text') {
        let cur: ChildNode | null = pt.prevElement && pt.prevElement.parentNode === root
            ? pt.prevElement.nextSibling
            : root.firstChild;
        let remaining = pt.charOffset;
        let lastText: Text | null = null;
        while (cur) {
            if (cur.nodeType === Node.TEXT_NODE) {
                const text = cur as Text;
                lastText = text;
                if (remaining <= text.data.length) {
                    return { node: text, offset: remaining };
                }
                remaining -= text.data.length;
            } else if (cur instanceof Element) {
                if (isRendererOwned(cur, 'search-highlight')) {
                    const walker = document.createTreeWalker(cur, NodeFilter.SHOW_TEXT);
                    for (let t = walker.nextNode() as Text | null; t; t = walker.nextNode() as Text | null) {
                        lastText = t;
                        if (remaining <= t.data.length) {
                            return { node: t, offset: remaining };
                        }
                        remaining -= t.data.length;
                    }
                } else if (!isTransientRootChild(cur)) {
                    break;
                }
            }
            cur = cur.nextSibling;
        }
        if (lastText) return { node: lastText, offset: lastText.data.length };
        return null;
    }

    const targetBlock = (pt.blockRef.isConnected && pt.blockRef.parentNode === root)
        ? pt.blockRef
        : liveBlocks[pt.blockIdx];
    if (!targetBlock || !targetBlock.isConnected) return null;
    return resolveElementSelectionOffset(targetBlock, pt.charOffset);
}

/**
 * Captures a directional logical selection within a single element container (such as a focused
 * diagram host inside `#diagram-focus`) and returns a restore closure (W22-25).
 */
export function captureContainerSelectionRestore(
    container: Element,
    sel: Selection | null = window.getSelection()
): (() => boolean) | null {
    if (!sel || sel.rangeCount === 0 || sel.isCollapsed || !sel.anchorNode || !sel.focusNode) return null;
    if (!container.contains(sel.anchorNode) || !container.contains(sel.focusNode)) return null;
    const anchorOff = captureElementSelectionOffset(container, sel.anchorNode, sel.anchorOffset);
    const focusOff = captureElementSelectionOffset(container, sel.focusNode, sel.focusOffset);
    if (anchorOff === null || focusOff === null || anchorOff === focusOff) return null;
    return () => {
        const liveSel = window.getSelection();
        if (!liveSel || !container.isConnected) return false;
        const startPt = resolveElementSelectionOffset(container, anchorOff);
        const endPt = resolveElementSelectionOffset(container, focusOff);
        applyRestoredSelection(liveSel, startPt, endPt);
        return true;
    };
}

/**
 * Captures a directional logical selection inside `#markdown-preview` (handling Preview root-boundary,
 * direct text, top-level SVG, block elements, Markdown Source rows, and TSV `<pre>` views) so
 * print, Find highlight clearing/re-indexing, and diff-mark clearing preserve exact anchor->focus
 * direction and text (W22-23, W22-24).
 */
export function captureRootSelectionRestore(
    root: HTMLElement,
    options?: {
        preferDirectNodes?: boolean;
        tsvSource?: boolean;
    }
): (() => boolean) | null {
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0 || sel.isCollapsed || !sel.anchorNode || !sel.focusNode) return null;
    if (!root.contains(sel.anchorNode) || !root.contains(sel.focusNode)) return null;

    const isSource = root.classList.contains('source-mode');
    if (isSource) {
        if (options?.tsvSource || !root.querySelector('.source-diff-line')) {
            const pre = root.querySelector<HTMLElement>('pre');
            if (!pre) return null;
            const anchorOff = capturePreSelectionOffset(pre, sel.anchorNode, sel.anchorOffset);
            const focusOff = capturePreSelectionOffset(pre, sel.focusNode, sel.focusOffset);
            if (anchorOff === null || focusOff === null || anchorOff === focusOff) return null;
            return () => {
                const liveSel = window.getSelection();
                const livePre = root.querySelector<HTMLElement>('pre');
                if (!liveSel || !livePre || !livePre.isConnected) return false;
                applyRestoredSelection(
                    liveSel,
                    resolvePreSelectionOffset(livePre, anchorOff),
                    resolvePreSelectionOffset(livePre, focusOff)
                );
                return true;
            };
        }
        const captured = captureMarkdownSourceSelectionAnchors(root, sel);
        if (!captured) return null;
        return () => {
            const liveSel = window.getSelection();
            if (!liveSel || !root.isConnected) return false;
            const liveRows = survivingSourceRows(root);
            const startPt = resolveSourceSelectionPoint(root, liveRows, captured.anchor);
            const endPt = resolveSourceSelectionPoint(root, liveRows, captured.focus);
            if (!startPt || !endPt) return false;
            applyRestoredSelection(liveSel, startPt, endPt);
            return true;
        };
    }

    const blocks = stableRootElements(root);
    const origAnchorNode = sel.anchorNode;
    const origAnchorOffset = sel.anchorOffset;
    const origFocusNode = sel.focusNode;
    const origFocusOffset = sel.focusOffset;
    const isBackward = compareDomPoints(origAnchorNode, origAnchorOffset, origFocusNode, origFocusOffset) > 0;
    const anchorPt = capturePreviewEndpoint(root, blocks, origAnchorNode, origAnchorOffset);
    const focusPt = capturePreviewEndpoint(root, blocks, origFocusNode, origFocusOffset);
    if (!anchorPt || !focusPt) return null;
    if (
        anchorPt.kind === 'block' && focusPt.kind === 'block' &&
        anchorPt.blockIdx === focusPt.blockIdx && anchorPt.charOffset === focusPt.charOffset
    ) {
        return null;
    }

    const preferDirectNodes = options?.preferDirectNodes === true;
    return () => {
        const liveSel = window.getSelection();
        if (!liveSel || !root.isConnected) return false;
        const maxOffset = (n: Node) => n.nodeType === Node.TEXT_NODE ? (n as Text).data.length : n.childNodes.length;
        if (
            preferDirectNodes
            && origAnchorNode !== root && origFocusNode !== root
            && origAnchorNode.isConnected && root.contains(origAnchorNode) && origAnchorOffset <= maxOffset(origAnchorNode)
            && origFocusNode.isConnected && root.contains(origFocusNode) && origFocusOffset <= maxOffset(origFocusNode)
        ) {
            applyRestoredSelection(
                liveSel,
                { node: origAnchorNode, offset: origAnchorOffset },
                { node: origFocusNode, offset: origFocusOffset }
            );
            return true;
        }
        const liveBlocks = stableRootElements(root);
        // For range start boundary prefer `nextNode` (just before first selected child);
        // for range end boundary prefer `prevNode` (just after last selected child).
        const resolvedAnchor = resolvePreviewEndpoint(root, liveBlocks, anchorPt, isBackward);
        const resolvedFocus = resolvePreviewEndpoint(root, liveBlocks, focusPt, !isBackward);
        if (!resolvedAnchor || !resolvedFocus) return false;
        applyRestoredSelection(liveSel, resolvedAnchor, resolvedFocus);
        return true;
    };
}
