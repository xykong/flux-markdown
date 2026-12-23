import {
    FollowFile,
    type FollowSnapshot,
    blockElement,
    copyPending,
    detectUnresolvedPrefixContext,
    documentSelection,
    lastBlockLine,
    lineStart,
    queryRoots,
    uniqueHeadingSlug,
    waitForSafeCommit,
} from './follow-file';
import { isCommandOrControlOnly } from './keyboard-shortcuts';
import { installSelectionCopy } from './selection-copy';
import { clearRenderedSource, copySelectionWithFormat, type DefaultCopyFormat, rememberRenderedSource } from './selection-content';
import {
    filePathToBaseHref,
    isAbsoluteLocalImageSource,
    isLocalFileURL,
    isRemoteImageSource,
    parseSrcset,
    relativeImageSource,
    resolveImageSource,
    rewriteSrcset,
} from './image-source';
import './styles/selection-copy.css';
import { diagramActionResult, disposeAllDiagramActions, pruneDiagramActions } from './diagram-actions';
import {
    beginReadingRender,
    finishReadingRender,
    abortReadingRender,
    cancelPendingReadingFrames,
    captureReadingState,
    restoreReadingState,
    resyncScrollPosition,
    navigateReadingHistory,
    updateNavigation,
    jumpToReadingTarget,
    jumpToReadingTop,
    saveReadingState,
    resetReadingHistory,
} from './reading-state';
import { closeDiagramFocus, diagramFocusRevision, focusedDiagramHostForRoot, isDiagramFocusOpen, stepFocusedDiagram, scrollReadingSurface, suspendDiagramFocusForPrint } from './diagram-focus';
import {
    cancelPendingReadingZoom,
    clearPinchSession,
    getCurrentReadingZoom,
    setReadingZoom,
    requestReadingZoom,
    applyPinchZoom,
    requestPinchZoom,
    resetZoomAt,
    type ZoomPoint,
} from './reading-zoom';
import './math-compat';
import { installSVGZoom, type SVGZoomHandle } from './svg-zoom';
import { constrainSVGImage } from './svg-image-layout';
import { installMermaidLayout, type MermaidLayoutHandle } from './mermaid-layout';
import './styles/mermaid-layout.css';
import { preserveLetterSequences } from './typography';
import { installBlockCopy, blockCopyResult, type CopyController } from './block-copy';
import './styles/block-copy.css';
import {
    installErrorFeedback,
    beginPendingFeedbackGeneration,
    commitFeedbackGeneration,
    createLinkFailureFeedbackControls,
    isFeedbackCommitPending,
    refreshErrorFeedbackLanguage,
    registerLocalRecoveryAction,
    stagePendingFeedbackGeneration,
    feedbackGeneration,
    pendingFeedbackGeneration,
    pendingFeedbackGenerationRevision,
} from './error-feedback';
import { ExportTimeoutError, waitForExportReady, prepareExport, trackSVGImageLoad, verifyCompletedZeroWidthImage } from './export-readiness';
import { readAnchorHref, sanitizeDocumentFragment } from './safe-html';
import { renderTSVTable } from './tsv';
import { installMathSyntax } from './math-syntax';
import { rememberMathSource, uniqueMathTargets } from './math-source-store';
import { rememberDiagramSource } from './diagram-source-store';
import { prepareMathPrint } from './math-print';
import { separateMathLinks } from './math-reference-links';
import { installMathLayout } from './math-layout';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { ensureMathStylesheet, clearMathStylesheet } from './math-styles';
import './styles/math.css';
import './styles/tsv.css';
import 'github-markdown-css/github-markdown.css';
import './styles/theme-overrides.css';
import './styles/highlight-adaptive.css';
import './styles/table-of-contents.css';
import './styles/image-fallback.css';
import './styles/search.css';
import './styles/source-view.css';
import './styles/callouts.css';
import './styles/print.css';
import './styles/help-overlay.css';
import './styles/blockquote-collapse.css';
import './styles/diff-animations.css';
import './styles/line-numbers.css';
import './styles/position-navigation.css';
import './styles/finder-pane.css';
import './styles/typst.css';
import './styles/rtl.css';

import MarkdownIt from 'markdown-it';
import emoji from 'markdown-it-emoji';
import { largePreviewEmoji } from './emoji';
import { quickLookTokenBatches } from './quicklook-token-batches';
import footnote from 'markdown-it-footnote';
import taskLists from 'markdown-it-task-lists';
import mark from 'markdown-it-mark';
import sub from 'markdown-it-sub';
import sup from 'markdown-it-sup';
import anchor from 'markdown-it-anchor';
import githubAlerts from 'markdown-it-github-alerts';
import definitionLists from 'markdown-it-deflist';
import abbreviations from 'markdown-it-abbr';
import insertions from 'markdown-it-ins';

import { findSourceLineTarget, type DocumentPosition } from './position-navigation';
import { extractHeadings, buildHeadingTree, headingSlug, isShellReservedId, safeHeadingDomId, type HeadingNode } from './outline';
import { TableOfContents } from './table-of-contents';
import { ReadingStatus } from './reading-status';
import {
    ReadingControls,
    setNativeToolbarWidth,
    updateReadingControlsLayout,
    captureReadingAnchor,
    restoreReadingAnchor,
    shellElementById,
} from './reading-controls';
import { SearchEngine } from './search';
import { SearchUI } from './search-ui';
import { HelpOverlay } from './help-overlay';
import { BlockquoteCollapse, revealCollapsedAncestors } from './blockquote-collapse';
import { detectRtlContent, extractVisibleProseFromElement, extractVisibleProseFromTokens } from './rtl';
import { DiffAnimator, buildPrintableSourceHTML, clearOwnedDiffMarks, pruneDisconnectedDiffMarks } from './diff-animator';
import { computeLineDiff } from './diff-engine';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';
import { hljs, resolveLanguage, applyCodeTheme, addLineNumbersToCodeBlocks } from './code-highlight';
import { escapeHtml, extractFrontMatter, renderFrontMatterHtml } from './frontmatter';
import { findElementByAnchor } from './anchor-navigation';
import { hideLinkStatusBar, installLinkStatusBar } from './link-status-bar';
import {
    buildTSVSourceFragment,
    exportDocumentHTML,
    exportDocumentHTMLPackage,
    getActiveSourceSnapshot,
    setActiveSourceSnapshot,
    setExportRevisionProvider,
} from './html-export';
import {
    renderMermaidDiagrams,
    renderVegaDiagrams,
    renderGraphvizDiagrams,
    renderTypstDiagrams,
    refreshThemeDependentDiagrams,
    copySourceRange,
} from './diagram-engines';
import type { RenderLifecycleStatus, RenderOptions, RenderResult, RenderStatusSnapshot } from './render-types';

export { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';

let restoreMathPrint: (() => void) | undefined;
let restoreSourcePrint: (() => void) | undefined;
let restoreSearchPrint: (() => void) | undefined;
let restoreDiffPrint: (() => void) | undefined;
let restoreSelectionPrint: (() => void) | undefined;
let restoreFocusPrint: (() => void) | undefined;
let isPrintingActive = false;
let pendingClearDiffDuringPrint = false;
let activePrintGen = 0;
let activePrintEpoch = 0;
let disposeMathLayout: (() => void) | undefined;
let disposeSVGZoom: SVGZoomHandle | undefined;
let disposeMermaidLayout: MermaidLayoutHandle | undefined;

interface SourceSelectionAnchor {
    sourceLine: string | null;
    survivingRowIndex: number;
    charOffset: number;
}

function isOwnedRemovedDiffNode(node: Node, row: HTMLElement): boolean {
    let cur: Element | null = node instanceof Element ? node : node.parentElement;
    while (cur && cur !== row) {
        if (cur.classList.contains('diff-char-removed')) return true;
        cur = cur.parentElement;
    }
    return false;
}

function survivingSourceRows(root: HTMLElement): HTMLElement[] {
    return Array.from(root.querySelectorAll<HTMLElement>('.source-diff-line:not(.diff-exiting)'));
}

function survivingRowTextLength(row: HTMLElement): number {
    let total = 0;
    const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT);
    for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
        if (!isOwnedRemovedDiffNode(text, row)) total += text.data.length;
    }
    return total;
}

function compareDomPoints(aNode: Node, aOffset: number, bNode: Node, bOffset: number): number {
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

function applyRestoredSelection(
    liveSel: Selection,
    startPt: { node: Node; offset: number },
    endPt: { node: Node; offset: number }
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
 * timers or print-time diff cleanup never shift restored selections onto the wrong line (W14-11).
 */
function captureSourceSelectionPoint(root: HTMLElement, rows: HTMLElement[], node: Node, offset: number): SourceSelectionAnchor | null {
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
            // Range.START_TO_END compares `prefixRange.end` against `nodeRange.start`:
            // <= 0 means `prefixRange` ends at or before `text` starts.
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

/**
 * Resolves container-boundary Source View selections (e.g. `.source-diff-content` or `#markdown-preview`
 * endpoints) onto the first and last selected surviving rows while preserving selection direction (W15-12).
 */
function captureMarkdownSourceSelectionAnchors(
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

function isTransientPrintControl(node: Node, boundary: Element): boolean {
    let cur: Element | null = node instanceof Element ? node : node.parentElement;
    while (cur && cur !== boundary) {
        if (isRendererOwned(cur, 'ui-control') || isRendererOwned(cur, 'diff-marker')) return true;
        cur = cur.parentElement;
    }
    return false;
}

function capturePreSelectionOffset(pre: HTMLElement, node: Node, offset: number, skipTransient = false): number | null {
    if (compareDomPoints(node, offset, pre, 0) <= 0) return 0;
    let totalLen = 0;
    const walkerAll = document.createTreeWalker(pre, NodeFilter.SHOW_TEXT);
    for (let t = walkerAll.nextNode() as Text | null; t; t = walkerAll.nextNode() as Text | null) {
        if (skipTransient && isTransientPrintControl(t, pre)) continue;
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
            if (skipTransient && isTransientPrintControl(text, pre)) continue;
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

function resolvePreSelectionOffset(pre: HTMLElement, targetOffset: number, skipTransient = false): { node: Node; offset: number } {
    let remaining = Math.max(0, targetOffset);
    const walker = document.createTreeWalker(pre, NodeFilter.SHOW_TEXT);
    let lastText: Text | null = null;
    for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
        if (skipTransient && isTransientPrintControl(text, pre)) continue;
        lastText = text;
        if (remaining <= text.data.length) {
            return { node: text, offset: remaining };
        }
        remaining -= text.data.length;
    }
    if (lastText) return { node: lastText, offset: lastText.data.length };
    return { node: pre, offset: 0 };
}

// Unit-indexed preview selection capture/restore counting both visible text characters AND atomic
// void/replaced elements (`img`, `br`, `hr`, and textless inline `<svg>`) as 1 unit each, so print
// round-trips preserve selection boundaries around images, breaks, and shape-only SVGs (W20-08, W21-09).
const PREVIEW_SELECTION_ATOMIC_TAGS = new Set(['IMG', 'BR', 'HR']);

function isTextlessAtomicSvg(el: Element, block: HTMLElement): boolean {
    if (el.tagName.toUpperCase() !== 'SVG') return false;
    if (el.parentElement?.closest('svg')) return false;
    if (isTransientPrintControl(el, block)) return false;
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    for (let t = walker.nextNode() as Text | null; t; t = walker.nextNode() as Text | null) {
        if (!/\S/.test(t.data) || isTransientPrintControl(t, block)) continue;
        return false;
    }
    return true;
}

function isInsideAtomicSvg(node: Node, block: HTMLElement): boolean {
    let cur: Element | null = node instanceof Element ? node.parentElement : node.parentElement;
    while (cur && cur !== block) {
        if (cur.tagName.toUpperCase() === 'SVG' && isTextlessAtomicSvg(cur, block)) return true;
        cur = cur.parentElement;
    }
    return false;
}

function isAtomicPreviewSelectionElement(el: Element, block: HTMLElement): boolean {
    if (isTransientPrintControl(el, block)) return false;
    if (PREVIEW_SELECTION_ATOMIC_TAGS.has(el.tagName)) return true;
    return isTextlessAtomicSvg(el, block);
}

function capturePreviewSelectionOffset(block: HTMLElement, node: Node, offset: number): number | null {
    if (compareDomPoints(node, offset, block, 0) <= 0) return 0;
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    let units = 0;
    for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
        if (cur.nodeType === Node.TEXT_NODE) {
            const text = cur as Text;
            if (isTransientPrintControl(text, block) || isInsideAtomicSvg(text, block)) continue;
            if (text === node) {
                return units + Math.max(0, Math.min(offset, text.data.length));
            }
            const cmpStart = compareDomPoints(node, offset, text, 0);
            if (cmpStart <= 0) return units;
            const cmpEnd = compareDomPoints(node, offset, text, text.data.length);
            if (cmpEnd >= 0) {
                units += text.data.length;
            } else {
                // Target boundary is inside this text node (impossible unless node === text).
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
                // Boundary inside the atomic element itself maps to before it.
                return units;
            }
        }
    }
    return units;
}

function resolvePreviewSelectionOffset(block: HTMLElement, targetOffset: number): { node: Node; offset: number } {
    let remaining = Math.max(0, targetOffset);
    const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    let lastPoint: { node: Node; offset: number } | null = null;
    for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
        if (cur.nodeType === Node.TEXT_NODE) {
            const text = cur as Text;
            if (isTransientPrintControl(text, block) || isInsideAtomicSvg(text, block)) continue;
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

function resolveSourceSelectionPoint(root: HTMLElement, rows: HTMLElement[], anchor: SourceSelectionAnchor): { node: Node; offset: number } | null {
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

let isMutatingForPrint = false;
let userChangedSelectionDuringPrint = false;
interface PrintSelectionFingerprint {
    anchorNode: Node | null;
    anchorOffset: number;
    focusNode: Node | null;
    focusOffset: number;
    isCollapsed: boolean;
    rangeCount: number;
}
let postBeforePrintSelection: PrintSelectionFingerprint | null = null;

function captureSelectionFingerprint(): PrintSelectionFingerprint | null {
    const sel = window.getSelection();
    if (!sel) return null;
    return {
        anchorNode: sel.anchorNode,
        anchorOffset: sel.anchorOffset,
        focusNode: sel.focusNode,
        focusOffset: sel.focusOffset,
        isCollapsed: sel.isCollapsed,
        rangeCount: sel.rangeCount,
    };
}

function sameSelectionFingerprint(a: PrintSelectionFingerprint | null, b: PrintSelectionFingerprint | null): boolean {
    if (!a || !b) return a === b;
    return a.anchorNode === b.anchorNode
        && a.anchorOffset === b.anchorOffset
        && a.focusNode === b.focusNode
        && a.focusOffset === b.focusOffset
        && a.isCollapsed === b.isCollapsed
        && a.rangeCount === b.rangeCount;
}

document.addEventListener('selectionchange', () => {
    if (isPrintingActive && !isMutatingForPrint) {
        const current = captureSelectionFingerprint();
        // Ignore asynchronous `selectionchange` events emitted by `beforeprint`'s own DOM mutations
        // (matching `postBeforePrintSelection`) while honoring genuine new user selections (W14-11, W17-08).
        if (!sameSelectionFingerprint(current, postBeforePrintSelection)) {
            userChangedSelectionDuringPrint = true;
        }
    }
});

function discardStalePrintRestores(): void {
    restoreMathPrint = undefined;
    restoreSourcePrint = undefined;
    restoreSearchPrint = undefined;
    restoreDiffPrint = undefined;
    restoreSelectionPrint = undefined;
    restoreFocusPrint = undefined;
    isPrintingActive = false;
    isMutatingForPrint = false;
    userChangedSelectionDuringPrint = false;
    postBeforePrintSelection = null;
    pendingClearDiffDuringPrint = false;
}

window.addEventListener('beforeprint', () => {
    isMutatingForPrint = true;
    try {
    restoreMathPrint?.();
    restoreSourcePrint?.();
    restoreDiffPrint?.();
    restoreSearchPrint?.();
    restoreFocusPrint?.();
    restoreSelectionPrint?.();
    discardStalePrintRestores();

    const root = shellElementById('markdown-preview');
    if (!root) return;
    const printGen = renderGeneration;
    const printEpoch = feedbackEpoch;
    isPrintingActive = true;
    userChangedSelectionDuringPrint = false;
    pendingClearDiffDuringPrint = false;
    activePrintGen = printGen;
    activePrintEpoch = printEpoch;
    const isSamePrintDoc = () =>
        renderGeneration === printGen &&
        feedbackEpoch === printEpoch &&
        root.isConnected &&
        shellElementById('markdown-preview') === root;

    // Temporarily return any diagram currently parked in #diagram-focus back into #markdown-preview
    // so direct print events include the chart exactly once, restoring focus on afterprint (W15-11).
    const undoFocus = suspendDiagramFocusForPrint();
    if (undoFocus) {
        restoreFocusPrint = () => {
            if (!isSamePrintDoc()) return;
            undoFocus();
        };
    }

    // Capture Source View selection endpoints & direction BEFORE search cleanup / DOM swap so
    // returning from print restores Markdown row, container-boundary, and TSV <pre> selections (W13-17, W15-12).
    const sourceSnap = getActiveSourceSnapshot();
    if (root.classList.contains('source-mode') && sourceSnap) {
        const sel = window.getSelection();
        if (sel && sel.rangeCount > 0 && !sel.isCollapsed && sel.anchorNode && sel.focusNode) {
            if (sourceSnap.format === 'tsv') {
                const pre = root.querySelector<HTMLElement>('pre');
                if (pre) {
                    const anchorOff = capturePreSelectionOffset(pre, sel.anchorNode, sel.anchorOffset);
                    const focusOff = capturePreSelectionOffset(pre, sel.focusNode, sel.focusOffset);
                    if (anchorOff !== null && focusOff !== null && anchorOff !== focusOff) {
                        restoreSelectionPrint = () => {
                            if (!isSamePrintDoc() || userChangedSelectionDuringPrint) return;
                            const liveSel = window.getSelection();
                            if (!liveSel) return;
                            const livePre = root.querySelector<HTMLElement>('pre');
                            if (!livePre) return;
                            applyRestoredSelection(
                                liveSel,
                                resolvePreSelectionOffset(livePre, anchorOff),
                                resolvePreSelectionOffset(livePre, focusOff)
                            );
                        };
                    }
                }
            } else {
                const captured = captureMarkdownSourceSelectionAnchors(root, sel);
                if (captured) {
                    restoreSelectionPrint = () => {
                        if (!isSamePrintDoc() || userChangedSelectionDuringPrint) return;
                        const liveSel = window.getSelection();
                        if (!liveSel) return;
                        const liveRows = survivingSourceRows(root);
                        const startPt = resolveSourceSelectionPoint(root, liveRows, captured.anchor);
                        const endPt = resolveSourceSelectionPoint(root, liveRows, captured.focus);
                        if (!startPt || !endPt) return;
                        applyRestoredSelection(liveSel, startPt, endPt);
                    };
                }
            }
        }
    }

    // Capture preview selection endpoints & direction BEFORE either Find highlight stripping OR
    // prepareMathPrint() heading grouping mutates the DOM, restoring them on afterprint unless the
    // user actively changed selection during print (W16-10, W17-08, W18-09).
    if (!root.classList.contains('source-mode')) {
        const sel = window.getSelection();
        if (sel && sel.rangeCount > 0 && !sel.isCollapsed && sel.anchorNode && sel.focusNode) {
            if (root.contains(sel.anchorNode) && root.contains(sel.focusNode)) {
                const documentBlocks = () => Array.from(root.children).filter(
                    (el): el is HTMLElement =>
                        el instanceof HTMLElement &&
                        !isRendererOwned(el, 'diff-marker') &&
                        !isRendererOwned(el, 'ui-control')
                );
                const blocks = documentBlocks();
                const capturePreviewPoint = (node: Node, offset: number): { blockRef: HTMLElement; blockIdx: number; charOffset: number } | null => {
                    let cur: Node | null = node;
                    while (cur && cur.parentNode !== root) cur = cur.parentNode;
                    if (cur instanceof HTMLElement && !isRendererOwned(cur, 'diff-marker') && !isRendererOwned(cur, 'ui-control')) {
                        const blockIdx = blocks.indexOf(cur);
                        if (blockIdx >= 0) {
                            const charOffset = capturePreviewSelectionOffset(cur, node, offset);
                            if (charOffset !== null) return { blockRef: cur, blockIdx, charOffset };
                        }
                    }
                    return null;
                };
                const origAnchorNode = sel.anchorNode;
                const origAnchorOffset = sel.anchorOffset;
                const origFocusNode = sel.focusNode;
                const origFocusOffset = sel.focusOffset;
                const willStripSearchMarks = !!searchUI?.isSearchVisible();
                const anchorPt = capturePreviewPoint(origAnchorNode, origAnchorOffset);
                const focusPt = capturePreviewPoint(origFocusNode, origFocusOffset);
                if (anchorPt && focusPt && (anchorPt.blockIdx !== focusPt.blockIdx || anchorPt.charOffset !== focusPt.charOffset)) {
                    restoreSelectionPrint = () => {
                        if (!isSamePrintDoc() || userChangedSelectionDuringPrint) return;
                        const liveSel = window.getSelection();
                        if (!liveSel) return;
                        const liveBlocks = documentBlocks();
                        const resolveBlock = (pt: { blockRef: HTMLElement; blockIdx: number }): HTMLElement | undefined => {
                            if (pt.blockRef.isConnected && pt.blockRef.parentNode === root) return pt.blockRef;
                            return liveBlocks[pt.blockIdx];
                        };
                        const startBlock = resolveBlock(anchorPt);
                        const endBlock = resolveBlock(focusPt);
                        if (!startBlock || !endBlock) return;
                        const maxOffset = (n: Node) => n.nodeType === Node.TEXT_NODE ? (n as Text).data.length : n.childNodes.length;
                        if (
                            !willStripSearchMarks
                            && origAnchorNode.isConnected && startBlock.contains(origAnchorNode) && origAnchorOffset <= maxOffset(origAnchorNode)
                            && origFocusNode.isConnected && endBlock.contains(origFocusNode) && origFocusOffset <= maxOffset(origFocusNode)
                        ) {
                            applyRestoredSelection(
                                liveSel,
                                { node: origAnchorNode, offset: origAnchorOffset },
                                { node: origFocusNode, offset: origFocusOffset }
                            );
                            return;
                        }
                        applyRestoredSelection(
                            liveSel,
                            resolvePreviewSelectionOffset(startBlock, anchorPt.charOffset),
                            resolvePreviewSelectionOffset(endBlock, focusPt.charOffset)
                        );
                    };
                }
            }
        }
    }

    // Temporarily detach ONLY renderer-owned diff deleted markers during print so author-authored
    // elements carrying `.render-diff-deleted-marker` remain visible in print (W8-09).
    const detachedDiffMarkers: Array<{ marker: Element; placeholder: Comment }> = [];
    root.querySelectorAll('.render-diff-deleted-marker').forEach(marker => {
        if (isRendererOwned(marker, 'diff-marker') && marker.parentNode) {
            const placeholder = document.createComment('flux-print-diff-marker');
            marker.before(placeholder);
            marker.remove();
            detachedDiffMarkers.push({ marker, placeholder });
        }
    });
    if (detachedDiffMarkers.length > 0) {
        restoreDiffPrint = () => {
            if (!isSamePrintDoc()) return;
            for (const { marker, placeholder } of detachedDiffMarkers) {
                if (pendingClearDiffDuringPrint) {
                    placeholder.remove();
                } else if (placeholder.isConnected) {
                    placeholder.replaceWith(marker);
                }
            }
        };
    }

    // Temporarily strip renderer-owned search highlights during print and re-apply on afterprint
    // without resetting the active match index or scrolling away.
    if (searchUI?.isSearchVisible()) {
        const savedZeroBasedIndex = (searchEngine?.getCurrentIndex() ?? 0) - 1;
        searchEngine?.clear();
        restoreSearchPrint = () => {
            if (!isSamePrintDoc()) return;
            searchUI?.refresh({
                scroll: false,
                preserveIndex: savedZeroBasedIndex >= 0 ? savedZeroBasedIndex : undefined,
            });
        };
    }

    // Print a clean, wrapping Source View snapshot (preserving TSV notices and avoiding line clipping)
    // and restore the live interactive diff tree on afterprint.
    if (root.classList.contains('source-mode') && sourceSnap) {
        const savedFragment = document.createDocumentFragment();
        const tsvFragment = sourceSnap.format === 'tsv' ? buildTSVSourceFragment(root, sourceSnap) : null;
        while (root.firstChild) savedFragment.appendChild(root.firstChild);
        if (tsvFragment) {
            root.appendChild(tsvFragment);
        } else {
            root.innerHTML = buildPrintableSourceHTML(
                sourceSnap.text,
                sourceSnap.theme,
                lastShowLineNumbers,
                sourceSnap.sourceLineStart ?? 0,
                sourceSnap.sourceLineStartUnknown === true
            );
        }
        restoreSourcePrint = () => {
            if (!isSamePrintDoc()) return;
            root.replaceChildren(savedFragment);
        };
        return;
    }

    const undoMath = prepareMathPrint(root);
    restoreMathPrint = () => {
        if (!isSamePrintDoc()) return;
        undoMath();
    };
    } finally {
        postBeforePrintSelection = isPrintingActive ? captureSelectionFingerprint() : null;
        isMutatingForPrint = false;
    }
});
window.addEventListener('afterprint', () => {
    isMutatingForPrint = true;
    try {
        const applyPendingClear = pendingClearDiffDuringPrint
            && isPrintingActive
            && renderGeneration === activePrintGen
            && feedbackEpoch === activePrintEpoch;
        restoreMathPrint?.(); restoreMathPrint = undefined;
        restoreSourcePrint?.(); restoreSourcePrint = undefined;
        restoreDiffPrint?.(); restoreDiffPrint = undefined;
        isPrintingActive = false;
        pendingClearDiffDuringPrint = false;
        if (applyPendingClear) {
            const root = shellElementById('markdown-preview');
            if (root) {
                clearOwnedDiffMarks(root);
                const focusedHost = focusedDiagramHostForRoot(root);
                if (focusedHost && !root.contains(focusedHost)) {
                    clearOwnedDiffMarks(focusedHost);
                    if (focusedHost.parentElement?.classList.contains('error-feedback-region') && isRendererOwned(focusedHost.parentElement, 'ui-wrapper')) {
                        clearOwnedDiffMarks(focusedHost.parentElement);
                    }
                }
            }
        }
        restoreSearchPrint?.(); restoreSearchPrint = undefined;
        restoreFocusPrint?.(); restoreFocusPrint = undefined;
        restoreSelectionPrint?.(); restoreSelectionPrint = undefined;
        userChangedSelectionDuringPrint = false;
        postBeforePrintSelection = null;
    } finally {
        isMutatingForPrint = false;
    }
});

function logToSwift(message: string): void {
    try {
        if (window.webkit?.messageHandlers.logger) {
            window.webkit.messageHandlers.logger.postMessage(message);
        } else {
            console.log('Swift logger not found: ' + message);
        }
    } catch {
        // Ignore bridge delivery failures in logging.
    }
}

window.onerror = function (_message, _source, lineno) {
    logToSwift(`JS Error at line=${lineno ?? 0}`);
};

logToSwift('JS: index.ts loaded, starting execution...');

const HTML_VOID_ELEMENTS = new Set([
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr',
]);

function isSingleRootHtmlBlock(html: string): boolean {
    const trimmed = html.trim();
    if (!trimmed.startsWith('<') || trimmed.startsWith('<!--') || /^<\//.test(trimmed)) return false;
    if (typeof document === 'undefined') return false;
    const tpl = document.createElement('template');
    tpl.innerHTML = trimmed;
    let rootElement: Element | null = null;
    for (const child of Array.from(tpl.content.childNodes)) {
        if (child.nodeType === Node.ELEMENT_NODE) {
            if (rootElement) return false;
            rootElement = child as Element;
        } else if (child.nodeType === Node.COMMENT_NODE) {
            return false;
        } else if (child.nodeType === Node.TEXT_NODE && /\S/.test(child.nodeValue || '')) {
            return false;
        }
    }
    if (!rootElement) return false;
    const tagName = rootElement.tagName.toLowerCase();
    // Void HTML elements and self-closing elements (e.g. `<hr>`, `<img ...>`, `<svg .../>`) are complete blocks.
    if (HTML_VOID_ELEMENTS.has(tagName) || /\/\s*>$/.test(trimmed)) return true;
    // Reject opening-only HTML block fragments (`<div>\n`, `<details>\n`) that the template parser
    // implicitly closed, because in the full document they wrap subsequent Markdown blocks (W7-06).
    const escapedTag = tagName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const closeTagRe = new RegExp(`</${escapedTag}\\s*>\\s*$`, 'i');
    if (!closeTagRe.test(trimmed)) return false;
    const tagScanRe = new RegExp(`<(\\/?)${escapedTag}(?=[\\s/>])[^>]*>`, 'gi');
    let depth = 0;
    let m: RegExpExecArray | null;
    while ((m = tagScanRe.exec(trimmed)) !== null) {
        if (m[1]) depth--;
        else if (!/\/\s*>$/.test(m[0])) depth++;
        if (depth < 0) return false;
    }
    return depth === 0;
}

interface MathMLBlockEntry {
    raw: string;
    firstLine: number;
    lastLine: number;
}

const sourceWrappedRules = new WeakSet<object>();
function installSourceRuleWrappers(instance: MarkdownIt): void {
    for (const name of Object.keys(instance.renderer.rules)) {
        const original = instance.renderer.rules[name];
        if (!original || sourceWrappedRules.has(original)) continue;
        const wrapped: typeof original = (tokens, index, options, env, renderer) => {
            const html = original(tokens, index, options, env, renderer);
            const token = tokens[index];
            if (!token.block || !token.map || token.nesting < 0 || name === 'inline' || /^<[a-z][\w-]*[^>]*data-source-line=/i.test(html)) return html;
            if (name === 'html_block') {
                if (!isSingleRootHtmlBlock(html)) return html;
                // Keep standalone `<math>` blocks free of renderer `data-source-line` attributes
                // so copied Markdown preserves exact author markup and full line ranges (W6-21).
                if (/^<math(?=[\s>])/i.test(html.trimStart())) {
                    const mathEnv = env as { mathmlBlocks?: MathMLBlockEntry[] };
                    const blocks = mathEnv.mathmlBlocks ?? (mathEnv.mathmlBlocks = []);
                    const idx = blocks.length;
                    blocks.push({
                        raw: token.content.replace(/(?:\r\n|\r|\n)$/, ''),
                        firstLine: token.map[0] + 1,
                        lastLine: token.map[1],
                    });
                    return `<div data-flux-mathml-idx="${idx}" data-source-line="${token.map[0] + 1}" data-source-line-end="${token.map[1]}">${html}</div>`;
                }
            }
            return html.replace(/^<([a-z][\w-]*)(?=[\s>])/i,
                `<$1 data-source-line="${token.map[0] + 1}" data-source-line-end="${token.map[1]}"`);
        };
        sourceWrappedRules.add(wrapped);
        instance.renderer.rules[name] = wrapped;
    }
}

function buildMd(enableTypst = true, typstSources?: Map<string, string>): MarkdownIt {
    const instance = new MarkdownIt({
        html: true,
        breaks: false,
        linkify: true,
        typographer: true,
        highlight: function (str: string, lang: string): string {
            const resolvedLang = resolveLanguage(lang);

            // Typst math blocks — keep raw fence text in a render-local table keyed by an opaque
            // placeholder ID so DOMPurify never strips arrows (`-->`) from HTML attributes (W15-02).
            if (enableTypst && (lang === 'typst' || lang === 'typst-math')) {
                const rawFence = str.replace(/(?:\r\n|\r|\n)$/, '');
                if (typstSources) {
                    const tokenId = `t-${typstSources.size + 1}`;
                    typstSources.set(tokenId, rawFence);
                    return '<div class="typst-placeholder" data-typst-lang="' + escapeHtml(lang) + '" data-typst-id="' + tokenId +
                        '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
                }
                return '<div class="typst-placeholder" data-typst-lang="' + escapeHtml(lang) + '" data-typst-source="' +
                    escapeHtml(rawFence).replace(/\n/g, '&#10;') +
                    '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
            }

            if (resolvedLang) {
                try {
                    if (hljs.getLanguage(resolvedLang)) {
                        return '<pre class="hljs"><code>' +
                            hljs.highlight(str, { language: resolvedLang, ignoreIllegals: true }).value +
                            '</code></pre>';
                    }
                } catch {
                    // Fallback to unhighlighted code block if highlight.js lookup or highlight fails.
                }
            }
            const codeClass = lang ? 'language-' + escapeHtml(lang) : '';
            return '<pre class="hljs"><code class="' + codeClass + '">' + instance.utils.escapeHtml(str) + '</code></pre>';
        },
    });

    const originalValidateLink = instance.validateLink.bind(instance);
    instance.validateLink = function (url: string): boolean {
        if (url.startsWith('data:') || url.startsWith('local-md://')) {
            return true;
        }
        if (/^file:/i.test(url)) {
            return isLocalFileURL(url);
        }
        return originalValidateLink(url);
    };

    instance.use(preserveLetterSequences);
    instance.use(footnote);
    instance.use(taskLists);
    instance.use(mark);
    instance.use(sub);
    instance.use(sup);
    instance.use(anchor, {
        permalink: false,
        getTokensText: (tokens: Array<{ type: string; content: string }>) =>
            tokens.filter(token => ['text', 'code_inline', 'flux_math_inline'].includes(token.type)).map(token => token.content).join(''),
        slugifyWithState: (text: string, state: { env: { headingSlugs?: Set<string> } }) =>
            uniqueHeadingSlug(headingSlug(text), state.env),
    });
    // Reserve explicit authored HTML `id` attributes BEFORE assigning generated Markdown heading IDs
    // so `<h2 id="intro">` and `# Intro` never receive colliding IDs in either order, while keeping
    // the author's explicit anchor stable (W16-19). Also rewrite heading IDs that collide with
    // DOMPurify's DOM-clobbering blocklist or renderer shell IDs to stable prefixed IDs (W01, W03).
    instance.core.ruler.push('safe-heading-ids', state => {
        const env = state.env as {
            headingDomIds?: Set<string>;
            headingDomIdCounters?: Map<string, number>;
            explicitHtmlIds?: Set<string>;
            scannedExplicitIds?: Array<{ line: number; id: string }>;
            suppressedHeadingSlugs?: Map<string, string>;
        };
        const usedDomIds = env.headingDomIds ?? (env.headingDomIds = new Set<string>());
        const domIdCounters = env.headingDomIdCounters ?? (env.headingDomIdCounters = new Map<string, number>());
        const explicitIds = env.explicitHtmlIds ?? (env.explicitHtmlIds = new Set<string>());
        const scannedExplicit: Array<{ line: number; id: string }> = env.scannedExplicitIds ?? (env.scannedExplicitIds = []);
        const suppressedSlugs = env.suppressedHeadingSlugs ?? (env.suppressedHeadingSlugs = new Map<string, string>());
        const extractHtmlIds = (html: string, line: number) => {
            // Require a real `id=` attribute boundary so unrelated attributes like `data-id="foo"`
            // never trigger ID reservation (W18-06).
            if (!html || !/(?:^|[\s<])id\s*=/i.test(html)) return;
            const found: string[] = [];
            if (typeof document !== 'undefined') {
                // Sanitize via `sanitizeDocumentFragment` so IDs stripped by DOMPurify (e.g. DOM-clobbering
                // `<a id="title">` or forbidden tags like `<form id="foo">`) are never reserved as surviving
                // explicit anchors (W18-06). Never fall back to regex when DOM parsing succeeded with 0 IDs.
                const sanitized = sanitizeDocumentFragment(html);
                sanitized.querySelectorAll('[id]').forEach(el => {
                    // Reserve live ID-bearing elements surviving DOMPurify (including `<pre id>` / `<code id>`),
                    // while ignoring non-rendering containers; escaped text inside code is a Text node (W19-11).
                    if (el.closest('script, style')) return;
                    const v = (el.getAttribute('id') || '').trim();
                    if (v) found.push(v);
                });
            } else {
                const stripped = html.replace(/<!--[\s\S]*?-->/g, '');
                const re = /(?:^|[\s<])id\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'=<>`]+))/gi;
                let m: RegExpExecArray | null;
                while ((m = re.exec(stripped)) !== null) {
                    const v = (m[1] || m[2] || m[3] || '').trim();
                    if (v) found.push(v);
                }
            }
            for (const id of found) {
                explicitIds.add(id);
                usedDomIds.add(id);
                scannedExplicit.push({ line, id });
            }
        };
        for (const token of state.tokens) {
            const line = token.map?.[0] ?? 0;
            if (token.type === 'html_block' && token.content) {
                extractHtmlIds(token.content, line);
            } else if (token.type === 'inline' && Array.isArray(token.children)) {
                for (const child of token.children) {
                    if (child.type === 'html_inline' && child.content) {
                        extractHtmlIds(child.content, line);
                    }
                }
            }
        }
        for (const id of explicitIds) {
            usedDomIds.add(id);
        }
        for (const token of state.tokens) {
            if (token.type !== 'heading_open') continue;
            const rawSlug = token.attrGet('id');
            if (!rawSlug) continue;
            // Always record the original heading slug in token metadata even when `data-heading-slug`
            // is suppressed for explicit-ID collisions so incremental Follow seeds identical slugs (W17-03).
            token.meta = Object.assign(token.meta || {}, { rawHeadingSlug: rawSlug });
            const preferred = safeHeadingDomId(rawSlug);
            let domId = preferred;
            if (!usedDomIds.has(preferred)) {
                if (!domIdCounters.has(preferred)) domIdCounters.set(preferred, 2);
            } else {
                let suffix = domIdCounters.get(preferred) ?? 2;
                domId = `${preferred}-${suffix}`;
                while (usedDomIds.has(domId)) {
                    suffix++;
                    domId = `${preferred}-${suffix}`;
                }
                domIdCounters.set(preferred, suffix + 1);
            }
            usedDomIds.add(domId);
            if (domId !== rawSlug) {
                // Only map `data-heading-slug` when `rawSlug` is NOT claimed by an explicit authored ID,
                // so `<a href="#intro">` continues targeting the author's explicit anchor (W16-19).
                if (!explicitIds.has(rawSlug)) {
                    token.attrSet('data-heading-slug', rawSlug);
                } else {
                    suppressedSlugs.set(domId, rawSlug);
                }
                token.attrSet('id', domId);
            }
        }
    });
    instance.use(githubAlerts);
    // Record pre-alert inline content BEFORE `github-alerts` strips the `[!TYPE]` header line,
    // then advance `firstContent.map[0]` AFTER `github-alerts` runs so formula error line ranges
    // inside GitHub alerts stay aligned with exact source lines (W7-10).
    instance.core.ruler.before('github-alerts', 'flux-alert-origin-before', state => {
        for (const token of state.tokens) {
            if (token.type === 'inline' && token.map) {
                token.meta = Object.assign(token.meta || {}, { preAlertContent: token.content });
            }
        }
    });
    instance.core.ruler.after('github-alerts', 'flux-alert-origin-after', state => {
        const tokens = state.tokens;
        for (let i = 0; i < tokens.length; i++) {
            if (tokens[i].type !== 'alert_open') continue;
            for (let j = i + 1; j < tokens.length && tokens[j].type !== 'alert_close'; j++) {
                const tok = tokens[j];
                if (tok.type !== 'inline') continue;
                const pre = (tok.meta as { preAlertContent?: string } | null)?.preAlertContent;
                if (typeof pre === 'string' && pre.length > tok.content.length && tok.map) {
                    const strippedPrefix = pre.slice(0, pre.length - tok.content.length);
                    let removedNewlines = 0;
                    for (let k = 0; k < strippedPrefix.length; k++) {
                        if (strippedPrefix.charCodeAt(k) === 10) removedNewlines++;
                    }
                    if (removedNewlines > 0) {
                        const shiftedStart = Math.min(tok.map[0] + removedNewlines, Math.max(tok.map[0], tok.map[1] - 1));
                        tok.map = [shiftedStart, Math.max(shiftedStart + 1, tok.map[1])];
                        if (j > i + 1 && tokens[j - 1].type === 'paragraph_open' && tokens[j - 1].map) {
                            tokens[j - 1].map = [shiftedStart, Math.max(shiftedStart + 1, tokens[j - 1].map![1])];
                        }
                    }
                }
                break;
            }
        }
    });
    instance.use(definitionLists);
    instance.use(abbreviations);
    instance.use(insertions);

    // Normalize definition list source maps from markdown-it-deflist (`dt_open` emits `[line, line]`
    // and subsequent `dd_open` can start at the preceding `dt` line) before line offsetting (W7-12).
    instance.core.ruler.push('normalize-deflist-maps', state => {
        let srcLines: string[] | null = null;
        let lastDtLine = -1;
        for (let i = 0; i < state.tokens.length; i++) {
            const tok = state.tokens[i];
            if (tok.type === 'dt_open' && tok.map && tok.map.length >= 2) {
                const dtStart = tok.map[0];
                tok.map = [dtStart, Math.max(dtStart + 1, tok.map[1])];
                lastDtLine = dtStart;
            } else if (tok.type === 'dd_open' && tok.map && tok.map.length >= 2) {
                let ddStart = tok.map[0];
                const ddEnd = Math.max(ddStart + 1, tok.map[1]);
                if (lastDtLine >= 0 && ddStart <= lastDtLine) {
                    if (!srcLines) srcLines = state.src.split(/\r\n|\r|\n/);
                    for (let probe = lastDtLine + 1; probe < ddEnd; probe++) {
                        if (/^[ \t]*[:~](?:[ \t]|$)/.test(srcLines[probe] ?? '')) {
                            ddStart = probe;
                            break;
                        }
                    }
                }
                tok.map = [ddStart, Math.max(ddStart + 1, ddEnd)];
                // Keep direct child inline/paragraph tokens aligned if deflist assigned them the term's line.
                for (let j = i + 1; j < state.tokens.length && state.tokens[j].type !== 'dd_close'; j++) {
                    const child = state.tokens[j];
                    if (child.map && child.map[0] < ddStart) {
                        child.map = [ddStart, Math.max(ddStart + 1, child.map[1])];
                    }
                }
            } else if (tok.type === 'dl_close') {
                lastDtLine = -1;
            }
        }
    });

    const defaultImageRender = instance.renderer.rules.image || ((tokens, idx, options, _env, self) => {
        return self.renderToken(tokens, idx, options);
    });

    instance.renderer.rules.image = function (tokens, idx, options, env, self) {
        const token = tokens[idx];
        const srcIndex = token.attrIndex('src');
        if (srcIndex >= 0 && token.attrs) {
            const originalSrc = token.attrs[srcIndex][1];
            const renderEnv = env as RenderOptions;
            const isLocalOrig = isAbsoluteLocalImageSource(originalSrc) || !!relativeImageSource(originalSrc);
            if (isLocalOrig) token.attrSet('data-image-provenance', 'local');
            else if (isRemoteImageSource(originalSrc)) token.attrSet('data-image-provenance', 'remote');
            if (renderEnv.canChooseImageFolder && isLocalOrig) token.attrSet('data-choose-image-folder', 'true');
            if (isRemoteImageSource(originalSrc)) token.attrSet('referrerpolicy', 'no-referrer');
            if (relativeImageSource(originalSrc)) token.attrSet('data-original-image-source', originalSrc);
            token.attrs[srcIndex][1] = resolveImageSource(originalSrc, renderEnv);
        }
        // Convert inline math AND inline code tokens inside image alt descriptions to plain text so
        // markdown-it's `renderInlineAsText` preserves expressions like `![Press `Enter` now](k.png)`
        // and `![area $\pi r^2$ in cm](x.png)` without dropping code spans (W8-07, W17-11).
        if (token.children && token.children.length > 0) {
            const convertAltTokensToText = (children: typeof token.children): void => {
                if (!children) return;
                for (const child of children) {
                    if (child.type === 'flux_math_inline' || child.type === 'flux_math_block') {
                        const raw = (child.meta as { raw?: string } | undefined)?.raw ?? child.content ?? '';
                        child.type = 'text';
                        child.tag = '';
                        child.content = raw;
                    } else if (child.type === 'code_inline') {
                        child.type = 'text';
                        child.tag = '';
                        child.content = child.content ?? '';
                    } else if (child.children && child.children.length > 0) {
                        convertAltTokensToText(child.children);
                    }
                }
            };
            convertAltTokensToText(token.children);
        }
        return defaultImageRender(tokens, idx, options, env, self);
    };

    // Compute full source line spans for definition footnotes and tag inline footnotes so
    // Markdown selection copy restores complete multi-block definitions without duplicating ^[...]. (W6-19)
    instance.core.ruler.push('footnote-source-ranges', state => {
        let srcLines: string[] | null = null;
        for (let i = 0; i < state.tokens.length; i++) {
            const tok = state.tokens[i];
            if (tok.type !== 'footnote_open' || !tok.meta || tok.meta.label === undefined) continue;
            let minStart = Number.POSITIVE_INFINITY;
            let maxEnd = 0;
            for (let j = i + 1; j < state.tokens.length && state.tokens[j].type !== 'footnote_close'; j++) {
                const child = state.tokens[j];
                if (child.map && child.map.length >= 2) {
                    if (child.map[0] < minStart) minStart = child.map[0];
                    if (child.map[1] > maxEnd) maxEnd = child.map[1];
                }
            }
            if (Number.isFinite(minStart) && maxEnd > minStart) {
                if (!srcLines) srcLines = state.src.split(/\r\n|\r|\n/);
                const label = String(tok.meta.label);
                const escapedLabel = label.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                const headerRe = new RegExp(`^ {0,3}\\[\\^${escapedLabel}\\]:`);
                if (!headerRe.test(srcLines[minStart] ?? '')) {
                    let probe = minStart - 1;
                    while (probe >= 0 && !(srcLines[probe] ?? '').trim()) probe--;
                    if (probe >= 0 && headerRe.test(srcLines[probe] ?? '')) {
                        minStart = probe;
                    }
                }
                tok.map = [minStart, maxEnd];
            }
        }
    });

    const originalFootnoteOpen = instance.renderer.rules.footnote_open;
    if (originalFootnoteOpen) {
        instance.renderer.rules.footnote_open = (tokens, idx, options, env, self) => {
            const html = originalFootnoteOpen(tokens, idx, options, env, self);
            const tok = tokens[idx];
            if (tok.meta && tok.meta.label === undefined) {
                return html.replace(/^<li(?=[\s>])/, '<li data-footnote-inline="true"');
            }
            const extraAttrs: string[] = [];
            if (tok.meta && tok.meta.label !== undefined) {
                extraAttrs.push(`data-footnote-label="${escapeHtml(String(tok.meta.label))}"`);
            }
            if (tok.map && tok.map.length >= 2) {
                extraAttrs.push(`data-source-line="${tok.map[0] + 1}"`, `data-source-line-end="${tok.map[1]}"`);
            }
            if (extraAttrs.length > 0) {
                return html.replace(/^<li(?=[\s>])/, `<li ${extraAttrs.join(' ')}`);
            }
            return html;
        };
    }

    instance.core.ruler.push('original-source-lines', state => {
        const offset = Number((state.env as { sourceLineOffset?: number }).sourceLineOffset || 0);
        if (offset === 0) return;
        for (const token of state.tokens) {
            if (token.map) token.map = [token.map[0] + offset, token.map[1] + offset];
        }
    });

    const defaultRenderToken = instance.renderer.renderToken.bind(instance.renderer);
    instance.renderer.renderToken = function (tokens, idx, options): string {
        const token = tokens[idx];
        if (token.map && token.map.length >= 2 && (token.nesting === 1 || token.nesting === 0)) {
            const startLine = token.map[0] + 1;
            const endLine = Math.max(startLine, token.map[1]);
            token.attrSet('data-source-line', String(startLine));
            token.attrSet('data-source-line-end', String(endLine));
        }
        return defaultRenderToken(tokens, idx, options);
    };

    return instance;
}

interface CachedSourceParser {
    parser: MarkdownIt;
    sources: ReturnType<typeof installMathSyntax>;
}
let sourceMdWithEmoji: CachedSourceParser | null = null;
let sourceMdWithoutEmoji: CachedSourceParser | null = null;
function getSourceParser(enableEmoji = true): CachedSourceParser {
    if (enableEmoji) {
        if (!sourceMdWithEmoji) {
            const parser = buildMd();
            parser.use(emoji);
            const sources = installMathSyntax(parser, 'source-outline');
            sourceMdWithEmoji = { parser, sources };
        }
        return sourceMdWithEmoji;
    }
    if (!sourceMdWithoutEmoji) {
        const parser = buildMd();
        const sources = installMathSyntax(parser, 'source-outline');
        sourceMdWithoutEmoji = { parser, sources };
    }
    return sourceMdWithoutEmoji;
}
function clearCachedSourceParserRetainedState(): void {
    if (sourceMdWithEmoji) sourceMdWithEmoji.sources.length = 0;
    if (sourceMdWithoutEmoji) sourceMdWithoutEmoji.sources.length = 0;
}

type DiagramThemeRefreshOptions = Pick<
    RenderOptions,
    'baseUrl' | 'canChooseImageFolder' | 'renderVersion' | 'imageData' | 'imageAssets' | 'imageAliases'
>;

let renderGeneration = 0;
let completedRenderGeneration = -1;
let feedbackEpoch = 0;
let themeRevision = 0;
let committedThemeRevision = 0;
let activeTheme: 'dark' | 'default' = 'default';
let currentThemeRefresh: Promise<void> = Promise.resolve();
let currentThemeRefreshGen = 0;
let diagramThemeRefreshOptions: DiagramThemeRefreshOptions = {};
let activeRenderAbort = new AbortController();
let activeThemeAbort = new AbortController();
let renderStatus: RenderLifecycleStatus = 'idle';
let renderMode: 'preview' | 'source' = 'preview';
let renderedViewMode: 'preview' | 'source' | undefined;
let followFile: FollowFile | undefined;
let renderedDocumentIdentity: string | undefined;
let followSnapshot: FollowSnapshot | undefined;

export function getRetainedDiagramRefreshOptionsForTesting(): Readonly<DiagramThemeRefreshOptions> {
    return diagramThemeRefreshOptions;
}

function updateDiagramThemeRefreshCache(options: RenderOptions, hasDiagrams: boolean): void {
    const next: DiagramThemeRefreshOptions = {};
    if (options.baseUrl !== undefined) next.baseUrl = options.baseUrl;
    if (options.canChooseImageFolder !== undefined) next.canChooseImageFolder = options.canChooseImageFolder;
    if (options.renderVersion !== undefined) next.renderVersion = options.renderVersion;
    if (hasDiagrams) {
        if (options.imageData !== undefined) next.imageData = options.imageData;
        if (options.imageAssets !== undefined) next.imageAssets = options.imageAssets;
        if (options.imageAliases !== undefined) next.imageAliases = options.imageAliases;
    }
    diagramThemeRefreshOptions = next;
}

function clearDiagramThemeRefreshCache(): void {
    diagramThemeRefreshOptions = {};
}

function abortActiveWork(includeRender: boolean): void {
    activeThemeAbort.abort();
    activeThemeAbort = new AbortController();
    if (includeRender) {
        activeRenderAbort.abort();
        activeRenderAbort = new AbortController();
    }
}

setExportRevisionProvider(() => ({
    generation: renderGeneration,
    themeRevision,
    themePending: committedThemeRevision !== themeRevision,
    status: renderStatus,
}));

function hashStringComplete(value: string): string {
    let h1 = 0x811c9dc5;
    let h2 = 0x9e3779b9;
    for (let i = 0; i < value.length; i++) {
        const code = value.charCodeAt(i);
        h1 = Math.imul(h1 ^ code, 0x01000193);
        h2 = Math.imul(h2 ^ ((code << 1) ^ (i & 0xff)), 0x85ebca6b);
    }
    return `${value.length}:${(h1 >>> 0).toString(16)}:${(h2 >>> 0).toString(16)}`;
}

export function computeImageSignature(options: RenderOptions): string {
    // Include BOTH imageAliases/imageAssets AND imageData so mixed-map callers invalidate Follow
    // reuse whenever fallback imageData bytes change (W9-02). Memoize each shared asset ID once
    // per invocation so N aliases to the same asset never rescan its payload N times (W12-13).
    const parts: string[] = [];
    if (options.imageAssets && options.imageAliases) {
        const assetHashCache = new Map<string, string>();
        for (const key of Object.keys(options.imageAliases).sort()) {
            const id = options.imageAliases[key];
            let hashed: string;
            if (id) {
                const cached = assetHashCache.get(id);
                if (cached !== undefined) {
                    hashed = cached;
                } else {
                    hashed = hashStringComplete(options.imageAssets[id] || '');
                    assetHashCache.set(id, hashed);
                }
            } else {
                hashed = hashStringComplete('');
            }
            parts.push(`a:${key}=${hashed}`);
        }
    }
    if (options.imageData) {
        for (const key of Object.keys(options.imageData).sort()) {
            const val = options.imageData[key] || '';
            parts.push(`d:${key}=${hashStringComplete(val)}`);
        }
    }
    return parts.join('|');
}

function rootHasSchemeImages(root: HTMLElement): boolean {
    const containers: Element[] = [root];
    // Include an active Diagram Focus host moved out of `root` during a delayed render (W19-06).
    const focusedHost = focusedDiagramHostForRoot(root);
    if (focusedHost && !root.contains(focusedHost)) {
        containers.push(focusedHost);
    }
    for (const container of containers) {
        const imgs = container.querySelectorAll('img[src], img[srcset], source[srcset], svg image');
        for (const el of Array.from(imgs)) {
            const src = el.getAttribute('src') || '';
            if (/^local-md:/i.test(src)) return true;
            const srcset = el.getAttribute('srcset') || '';
            if (srcset && parseSrcset(srcset).some(c => /^local-md:/i.test(c.url))) return true;
            const href = el.getAttribute('href') || '';
            if (/^local-md:/i.test(href)) return true;
            const xlinkHref = el.getAttributeNS('http://www.w3.org/1999/xlink', 'href') || '';
            if (/^local-md:/i.test(xlinkHref)) return true;
        }
    }
    return false;
}

function followKey(options: RenderOptions): string {
    const config: RenderOptions = { ...options };
    delete config.renderVersion;
    delete config.prevContent;
    delete config.imageData;
    delete config.imageAssets;
    delete config.imageAliases;
    delete config.followAppendBase;
    delete config.readingState;
    return JSON.stringify(config, Object.keys(config).sort());
}

function reusableSnapshot(
    text: string,
    key: string,
    prefix: string,
    imageSig: string,
    renderVersion: number | undefined,
    currentTheme: 'dark' | 'default',
    root: HTMLElement
): (FollowSnapshot & { restart: NonNullable<FollowSnapshot['restart']> }) | undefined {
    const snapshot = followSnapshot;
    const restart = snapshot?.restart;
    if (!snapshot || !restart || snapshot.key !== key || snapshot.hasDefinitions || snapshot.hasUnresolvedPrefixContext || snapshot.prefix !== prefix || !text.startsWith(snapshot.text)) return undefined;
    // Reject incremental reuse if kept diagrams were rendered under a different theme (W5-02).
    if (snapshot.renderedTheme !== undefined && snapshot.renderedTheme !== currentTheme) return undefined;
    // If image assets/bytes changed OR scheme-backed images changed renderVersion (in either direction:
    // defined->absent or absent->defined), fall back to a full render (W9-22).
    if ((snapshot.imageSignature ?? '') !== imageSig) return undefined;
    if (snapshot.hasSchemeImages && (snapshot.renderVersion ?? undefined) !== (renderVersion ?? undefined)) return undefined;
    if (snapshot.firstMathLine !== undefined && snapshot.firstMathLine <= restart.line) return undefined;
    return blockElement(root, restart.line + 1, true) ? { ...snapshot, restart } : undefined;
}

function hasDefinitions(environment: { references: Record<string, unknown>; abbreviations?: Record<string, string>; footnotes?: unknown }): boolean {
    return !!environment.footnotes || Object.keys(environment.references).length > 0 ||
        Object.keys(environment.abbreviations ?? {}).length > 0;
}

function progressiveSlices(nodes: ChildNode[], fromEnd: boolean, firstChars = 24_000, sliceChars = 96_000): ChildNode[][] {
    if (nodes.length === 0) return [[]];
    const slices: ChildNode[][] = [];
    let current: ChildNode[] = [];
    let size = 0;
    for (const node of fromEnd ? [...nodes].reverse() : nodes) {
        current.push(node);
        size += node.textContent?.length ?? 0;
        if (node instanceof Element && size >= (slices.length ? sliceChars : firstChars)) {
            slices.push(fromEnd ? current.reverse() : current);
            current = [];
            size = 0;
        }
    }
    if (current.length) slices.push(fromEnd ? current.reverse() : current);
    return slices.length ? slices : [[]];
}

const LARGE_DOCUMENT_CHARS = 400_000;
const nextTask = () => new Promise<void>(resolve => {
    if (document.visibilityState !== 'hidden' || typeof MessageChannel === 'undefined') { setTimeout(resolve, 0); return; }
    const channel = new MessageChannel();
    channel.port1.onmessage = () => { channel.port1.close(); resolve(); };
    channel.port2.postMessage(null);
});

let desiredQuickLookFollow: boolean | null = null;
Object.assign(window, {
    setQuickLookFollow: (enabled: boolean) => {
        desiredQuickLookFollow = enabled;
        readingStatus?.waiting(false);
        followFile?.set(enabled);
    },
    quickLookFollowWaiting: (on: boolean) => readingStatus?.waiting(on),
    quickLookFollowStatus: () => {
        if (followFile) return followFile.status();
        const root = shellElementById('markdown-preview');
        const selected = !!root && (documentSelection(root) || copyPending(root));
        return { active: desiredQuickLookFollow === true, paused: false, selected };
    },
});

let currentRender: Promise<RenderResult> = Promise.resolve();
let activeExportAbort = new AbortController();
let lastSearchedDocumentIdentity: string | undefined;

function abortStaleExportWaits(): void {
    activeExportAbort.abort();
    activeExportAbort = new AbortController();
}

let lastTsvLimited = false;
let lastTsvTruncated = false;

window.lastRenderStatus = (): RenderStatusSnapshot => ({
    status: renderStatus,
    generation: renderGeneration,
    mode: renderMode,
    tsvLimited: lastTsvLimited,
    tsvTruncated: lastTsvTruncated,
});

async function waitForExportReadyInternal(timeoutMs = 15000, requireCompletedRender = false): Promise<void> {
    const generation = renderGeneration;
    const expectedThemeRev = themeRevision;
    const signal = activeExportAbort.signal;
    const started = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let onAbort: (() => void) | undefined;
    let expectedFocusRev: number | null = null;
    const checkCurrent = () => {
        if (signal.aborted || generation !== renderGeneration || expectedThemeRev !== themeRevision || renderStatus === 'invalidated') {
            throw new Error('Document changed during export');
        }
        if (expectedFocusRev !== null && (isDiagramFocusOpen() || diagramFocusRevision() !== expectedFocusRev)) {
            closeDiagramFocus();
            throw new Error('Document changed during export');
        }
    };
    try {
        closeDiagramFocus();
        checkCurrent();
        const themeWork = currentThemeRefreshGen === generation ? currentThemeRefresh : Promise.resolve();
        const abortPromise = new Promise<never>((_, reject) => {
            if (signal.aborted) {
                reject(new Error('Document changed during export'));
                return;
            }
            onAbort = () => reject(new Error('Document changed during export'));
            signal.addEventListener('abort', onAbort, { once: true });
        });
        await Promise.race([
            Promise.all([currentRender, themeWork]),
            abortPromise,
            new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new ExportTimeoutError('Export rendering timed out')), timeoutMs); }),
        ]);
        checkCurrent();
        // Return any diagram host moved into #diagram-focus during render/theme waits before inspecting
        // `#markdown-preview` so theme-refresh errors inside focused hosts are never missed (W6-06).
        if (isDiagramFocusOpen()) {
            closeDiagramFocus();
        }
        expectedFocusRev = diagramFocusRevision();
        if (renderStatus === 'failed') {
            throw new Error('Cannot export: document rendering failed');
        }
        if (renderStatus === 'pending') {
            throw new Error('Cannot export: document rendering did not complete');
        }
        if (requireCompletedRender && (renderStatus !== 'completed' || completedRenderGeneration !== generation || completedRenderGeneration <= 0)) {
            throw new Error('Cannot export: document rendering did not complete');
        }
        const requireOwned = renderStatus === 'completed';
        await waitForExportReady(Math.max(1, timeoutMs - (Date.now() - started)), checkCurrent, requireOwned, signal);
        checkCurrent();
    } catch (err) {
        checkCurrent();
        throw err;
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        if (onAbort) signal.removeEventListener('abort', onAbort);
    }
}
window.waitForExportReady = (timeoutMs = 15000) => waitForExportReadyInternal(timeoutMs, false);
window.prepareExport = () => { closeDiagramFocus(); return prepareExport(() => waitForExportReadyInternal(15000, true)); };
window.waitForRenderComplete = async () => {
    const generation = renderGeneration;
    const signal = activeRenderAbort.signal;
    const capturedRender = currentRender;
    // Reject immediately if this generation is already invalidated, and race the captured render
    // against its render-generation abort signal so a hung obsolete engine promise can never strand
    // a completion waiter indefinitely (W20-02). Theme-only updates abort `activeThemeAbort` only.
    if (renderStatus === 'invalidated' || signal.aborted) {
        throw new Error('Document changed during export');
    }
    let onAbort: (() => void) | undefined;
    try {
        await Promise.race([
            capturedRender,
            new Promise<never>((_, reject) => {
                if (signal.aborted) {
                    reject(new Error('Document changed during export'));
                    return;
                }
                onAbort = () => reject(new Error('Document changed during export'));
                signal.addEventListener('abort', onAbort, { once: true });
            }),
        ]);
    } finally {
        if (onAbort) signal.removeEventListener('abort', onAbort);
    }
    const currentRenderStatus = (): RenderLifecycleStatus => renderStatus;
    if (generation !== renderGeneration || currentRenderStatus() === 'invalidated') {
        throw new Error('Document changed during export');
    }
    if (currentRenderStatus() === 'failed') {
        throw new Error('Document rendering failed');
    }
    if (currentRenderStatus() !== 'completed' || completedRenderGeneration !== generation) {
        throw new Error('Document rendering did not complete');
    }
};
function syncDocumentBaseUrl(baseUrl?: string): void {
    const existingManaged = document.head.querySelector<HTMLBaseElement>('base[data-flux-doc-base="true"]');
    if (baseUrl) {
        document.querySelectorAll<HTMLLinkElement>('link[rel="stylesheet"]').forEach(link => {
            link.setAttribute('href', link.href);
        });
        let base = existingManaged ?? document.head.querySelector<HTMLBaseElement>('base');
        if (!base) {
            base = document.createElement('base');
            document.head.insertBefore(base, document.head.firstChild);
        }
        base.setAttribute('data-flux-doc-base', 'true');
        base.setAttribute('href', filePathToBaseHref(baseUrl));
    } else if (existingManaged) {
        existingManaged.remove();
    }
}

interface DeferredSearchRefresh {
    generation: number;
    feedbackEpoch: number;
    themeRevision: number;
    protectSelection: boolean;
    preserveIndex?: number;
    searchRevision?: number;
}
let deferredSearchRefresh: DeferredSearchRefresh | null = null;
let selectionPendingSearchRefresh: DeferredSearchRefresh | null = null;
// Carry the last valid Find match index across overlapping same-document refreshes whose first
// render called `searchEngine.clear()` before settling, invalidated whenever the user changes
// query/options/visibility/navigation (`searchUI.getStateRevision()`) or switches documents (W20-03).
let pendingPreservedSearch: {
    documentIdentity: string;
    index: number;
    revision: number;
} | null = null;
let linkFailureNoticeEl: HTMLElement | null = null;
let disposeLinkFailureFeedback: (() => void) | null = null;

function capturePreservedSearchIndex(
    sameSearchDoc: boolean,
    documentIdentity: string
): { savedSearchIndex: number; savedSearchRevision: number } {
    const currentRev = searchUI?.getStateRevision() ?? 0;
    if (!sameSearchDoc || !searchUI?.isSearchVisible() || !searchEngine) {
        pendingPreservedSearch = null;
        return { savedSearchIndex: -1, savedSearchRevision: currentRev };
    }
    const liveIdx = searchEngine.getCurrentIndex() - 1;
    if (liveIdx >= 0) {
        pendingPreservedSearch = { documentIdentity, index: liveIdx, revision: currentRev };
        return { savedSearchIndex: liveIdx, savedSearchRevision: currentRev };
    }
    if (
        pendingPreservedSearch &&
        pendingPreservedSearch.documentIdentity === documentIdentity &&
        pendingPreservedSearch.revision === currentRev
    ) {
        return { savedSearchIndex: pendingPreservedSearch.index, savedSearchRevision: currentRev };
    }
    pendingPreservedSearch = null;
    return { savedSearchIndex: -1, savedSearchRevision: currentRev };
}

function scheduleFocusAwareSearchRefresh(
    outputDiv: HTMLElement,
    opts: {
        generation: number;
        feedbackEpoch: number;
        themeRevision: number;
        protectSelection: boolean;
        preserveIndex?: number;
        searchRevision?: number;
    }
): void {
    const isStillValid = () =>
        opts.generation === renderGeneration &&
        opts.feedbackEpoch === feedbackEpoch &&
        opts.themeRevision === themeRevision &&
        outputDiv.isConnected;
    if (!isStillValid() || !searchUI?.isSearchVisible()) return;
    const resolvePreserve = (): number | undefined => {
        if (!searchUI) return undefined;
        if (opts.searchRevision !== undefined && searchUI.getStateRevision() !== opts.searchRevision) {
            return undefined;
        }
        return opts.preserveIndex !== undefined && opts.preserveIndex >= 0 ? opts.preserveIndex : undefined;
    };
    if (isDiagramFocusOpen()) {
        // Keep the earliest preserved index when multiple refreshes coalesce during focus (W15-10).
        const preserveIndex = deferredSearchRefresh && deferredSearchRefresh.generation === opts.generation
            ? deferredSearchRefresh.preserveIndex
            : opts.preserveIndex;
        const searchRevision = deferredSearchRefresh && deferredSearchRefresh.generation === opts.generation
            ? deferredSearchRefresh.searchRevision
            : opts.searchRevision;
        selectionPendingSearchRefresh = null;
        deferredSearchRefresh = {
            generation: opts.generation,
            feedbackEpoch: opts.feedbackEpoch,
            themeRevision: opts.themeRevision,
            protectSelection: opts.protectSelection,
            preserveIndex,
            searchRevision,
        };
        return;
    }
    if (opts.protectSelection && (documentSelection(outputDiv) || copyPending(outputDiv))) {
        const pendingEntry: DeferredSearchRefresh = {
            generation: opts.generation,
            feedbackEpoch: opts.feedbackEpoch,
            themeRevision: opts.themeRevision,
            protectSelection: opts.protectSelection,
            preserveIndex: opts.preserveIndex,
            searchRevision: opts.searchRevision,
        };
        selectionPendingSearchRefresh = pendingEntry;
        void waitForSafeCommit(outputDiv, isStillValid).then(safe => {
            if (!safe || !isStillValid() || !searchUI?.isSearchVisible()) return;
            if (selectionPendingSearchRefresh === pendingEntry) {
                selectionPendingSearchRefresh = null;
            }
            if (documentSelection(outputDiv) || copyPending(outputDiv)) return;
            if (isDiagramFocusOpen()) {
                deferredSearchRefresh = {
                    generation: opts.generation,
                    feedbackEpoch: opts.feedbackEpoch,
                    themeRevision: opts.themeRevision,
                    protectSelection: opts.protectSelection,
                    preserveIndex: opts.preserveIndex,
                    searchRevision: opts.searchRevision,
                };
                return;
            }
            pendingPreservedSearch = null;
            searchUI.refresh({ scroll: false, preserveIndex: resolvePreserve() });
        });
        return;
    }
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    searchUI.refresh({ scroll: false, preserveIndex: resolvePreserve() });
}

let linkFailurePreviousFocus: HTMLElement | null = null;

function hideLinkOpenFailureNotice(options?: { restoreFocus?: boolean }): void {
    const previousFocus = linkFailurePreviousFocus;
    linkFailurePreviousFocus = null;
    disposeLinkFailureFeedback?.();
    disposeLinkFailureFeedback = null;
    if (linkFailureNoticeEl) {
        linkFailureNoticeEl.remove();
        linkFailureNoticeEl = null;
    }
    if (
        options?.restoreFocus
        && previousFocus
        && previousFocus.isConnected
        && !previousFocus.closest('[hidden], [aria-hidden="true"], [inert]')
    ) {
        previousFocus.focus({ preventScroll: true });
    }
}

function showLinkOpenFailureNotice(href: string): void {
    const previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    hideLinkOpenFailureNotice();
    linkFailurePreviousFocus = previousFocus;
    const labels = rendererLabels();
    const notice = document.createElement('div');
    notice.id = 'flux-link-open-failure-notice';
    notice.className = 'link-open-failure-notice';
    notice.setAttribute('role', 'alert');
    notice.style.cssText = 'position:fixed;left:16px;right:16px;bottom:16px;z-index:2147483000;display:flex;flex-wrap:wrap;align-items:center;gap:8px;padding:10px 12px;border-radius:8px;border:1px solid var(--borderColor-default,#d1d9e0);background:var(--bgColor-default,#ffffff);color:var(--fgColor-default,#1f2328);box-shadow:0 6px 24px rgba(0,0,0,0.18);font-size:13px;';
    markRendererOwned(notice, 'ui-control');

    const msg = document.createElement('span');
    msg.className = 'link-open-failure-message';
    msg.textContent = labels.linkOpenFailed;
    notice.appendChild(msg);

    const status = document.createElement('span');
    status.className = 'link-open-failure-status';
    status.setAttribute('role', 'status');
    status.setAttribute('aria-live', 'polite');

    const copyBtn = document.createElement('button');
    copyBtn.type = 'button';
    copyBtn.className = 'link-open-failure-copy';
    copyBtn.textContent = labels.copyLink;
    copyBtn.addEventListener('click', async ev => {
        ev.preventDefault();
        ev.stopPropagation();
        let copied = false;
        try {
            if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
                await navigator.clipboard.writeText(href);
                copied = true;
            }
        } catch {
            copied = false;
        }
        if (copied) {
            status.textContent = labels.linkCopied;
            return;
        }
        // Selectable fallback input when clipboard API is unavailable or denied.
        let fallback = notice.querySelector<HTMLInputElement>('.link-open-failure-fallback-url');
        if (!fallback) {
            fallback = document.createElement('input');
            fallback.type = 'text';
            fallback.readOnly = true;
            fallback.className = 'link-open-failure-fallback-url';
            fallback.style.cssText = 'flex:1 1 200px;min-width:140px;font-family:monospace;font-size:12px;padding:2px 6px;';
            notice.insertBefore(fallback, status);
        }
        fallback.value = href;
        fallback.focus();
        fallback.select();
    });
    notice.appendChild(copyBtn);

    const feedback = createLinkFailureFeedbackControls();
    disposeLinkFailureFeedback = feedback.dispose;
    notice.appendChild(feedback.controls);

    const dismissBtn = document.createElement('button');
    dismissBtn.type = 'button';
    dismissBtn.className = 'link-open-failure-dismiss';
    dismissBtn.setAttribute('aria-label', labels.dismiss);
    dismissBtn.textContent = '×';
    dismissBtn.addEventListener('click', ev => {
        ev.preventDefault();
        ev.stopPropagation();
        hideLinkOpenFailureNotice({ restoreFocus: true });
    });
    notice.appendChild(status);
    notice.appendChild(dismissBtn);

    // Host link-failure recovery inside the active modal (Help or Diagram Focus) when one owns
    // keyboard focus so Copy/Report/Review/Dismiss stay inside the modal's Tab loop (W21-13).
    const activeModal = document.querySelector<HTMLElement>('#help-overlay.help-overlay-visible')
        ?? document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]');
    (activeModal ?? document.body).appendChild(notice);
    linkFailureNoticeEl = notice;
    if (activeModal) {
        copyBtn.focus({ preventScroll: true });
    }
}

document.addEventListener('flux-overlay-changed', () => {
    if (!isDiagramFocusOpen() && deferredSearchRefresh) {
        const pending = deferredSearchRefresh;
        deferredSearchRefresh = null;
        const outputDiv = shellElementById('markdown-preview');
        if (outputDiv) {
            scheduleFocusAwareSearchRefresh(outputDiv, pending);
        }
    }
});

function clearAuxiliaryUIOnFailure(outputDiv: HTMLElement): void {
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    hideLinkOpenFailureNotice();
    clearDiagramThemeRefreshCache();
    clearCachedSourceParserRetainedState();
    disposeAllDiagramActions();
    disposeBlockCopy();
    disposeMathLayout?.(); disposeMathLayout = undefined;
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    clearMathStyles();
    clearRenderedSource(outputDiv);
    setActiveSourceSnapshot(null);
    followSnapshot = undefined;
    renderedDocumentIdentity = undefined;
    renderedViewMode = undefined;
    lastSearchedDocumentIdentity = undefined;
    searchEngine?.clear();
    searchUI?.hide();
    readingStatus?.clear();
    toc?.render([]);
    blockquoteCollapse?.reset();
    hideLinkStatusBar();
    pruneDisconnectedDiffMarks(outputDiv);
}

window.invalidateRender = () => {
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    hideLinkOpenFailureNotice();
    clearDiagramThemeRefreshCache();
    discardStalePrintRestores();
    cancelPendingReadingFrames();
    cancelPendingReadingZoom();
    hideLinkStatusBar();
    disposeBlockCopy();
    pruneDiagramActions();
    followSnapshot = undefined;
    renderedDocumentIdentity = undefined;
    renderedViewMode = undefined;
    lastSearchedDocumentIdentity = undefined;
    setActiveSourceSnapshot(null);
    beginPendingFeedbackGeneration('');
    renderStatus = 'invalidated';
    ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = renderGeneration;
    ++themeRevision;
    abortStaleExportWaits();
};
window.resetDocumentSurface = () => {
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    hideLinkOpenFailureNotice();
    clearDiagramThemeRefreshCache();
    clearCachedSourceParserRetainedState();
    discardStalePrintRestores();
    closeDiagramFocus({ restoreState: false });
    resetReadingHistory();
    hideLinkStatusBar();
    syncDocumentBaseUrl(undefined);
    helpOverlay?.hide();
    searchUI?.hide();
    searchEngine?.clear();
    followFile?.dispose();
    followFile = undefined;
    followSnapshot = undefined;
    disposeBlockCopy();
    disposeMathLayout?.(); disposeMathLayout = undefined;
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    clearMathStyles();
    renderedDocumentIdentity = undefined;
    renderedViewMode = undefined;
    lastSearchedDocumentIdentity = undefined;
    setActiveSourceSnapshot(null);
    beginPendingFeedbackGeneration('');
    readingStatus?.clear();
    toc?.render([]);
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv) {
        clearRenderedSource(outputDiv);
        outputDiv.innerHTML = '';
        outputDiv.classList.remove('source-mode');
        pruneDisconnectedDiffMarks(outputDiv);
    } else {
        pruneDisconnectedDiffMarks();
    }
    // Dispose all diagram action pending states and failure notices AFTER emptying #markdown-preview
    // so no disconnected Mermaid/diagram host remains retained (W16-15).
    disposeAllDiagramActions();
    blockquoteCollapse?.reset();
    renderStatus = 'invalidated';
    ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = renderGeneration;
    ++feedbackEpoch;
    ++themeRevision;
    abortStaleExportWaits();
};

const diffAnimator = new DiffAnimator();

let toc: TableOfContents | null = null;
let readingControls: ReadingControls | null = null;
let readingStatus: ReadingStatus | null = null;
let searchEngine: SearchEngine | null = null;
let searchUI: SearchUI | null = null;
let helpOverlay: HelpOverlay | null = null;
let blockCopy: CopyController | null = null;
let disposeSelectionCopy: (() => void) | undefined;
let blockquoteCollapse: BlockquoteCollapse | null = null;
let lastShowLineNumbers = false;
let currentContext: 'quicklook' | 'app' | 'finder' = 'app';

function disposeBlockCopy(): void {
    disposeSelectionCopy?.();
    disposeSelectionCopy = undefined;
    blockCopy?.dispose();
    blockCopy = null;
}

function clearMathStyles(): void {
    clearMathStylesheet();
}

function publishCommittedFeedbackGeneration(targetGen?: string, capturedPendingRev?: number): void {
    const effective = targetGen || pendingFeedbackGeneration() || feedbackGeneration();
    if (effective) {
        try {
            window.webkit?.messageHandlers.domCommitted?.postMessage({ generation: effective });
        } catch {
            // Ignore bridge errors in headless/test environments.
        }
    }
    commitFeedbackGeneration(targetGen, capturedPendingRev);
}

function setViewModeAttribute(mode: 'preview' | 'source'): void {
    renderMode = mode;
    document.documentElement.setAttribute('data-view-mode', mode);
    document.body?.classList.toggle('source-mode-active', mode === 'source');
}

function isLocalImageOrigin(value: string | undefined): boolean {
    return !!value && (isAbsoluteLocalImageSource(value) || !!relativeImageSource(value) || /^local-md:/i.test(value));
}

function imgZeroWidthProbeKey(img: HTMLImageElement): string {
    return `${img.currentSrc || ''}\0${img.getAttribute('src') || ''}\0${img.getAttribute('srcset') || ''}`;
}

/**
 * Attaches long-lived load/error/recovery listeners for a rendered `<img>` using ONLY extracted
 * primitive metadata and candidate maps — never capturing the per-render `RenderOptions` object
 * (which carries `prevContent` and image payload maps across Follow appends — W20-06).
 */
function attachRenderedImageLifecycle(
    img: HTMLImageElement,
    meta: {
        originalSrc: string | null;
        originalSrcset: string | null;
        presetAbsoluteLocal: boolean;
        presetLocalProvenance: boolean;
        presetOriginalPath: string;
        candidateOriginMap: Map<string, string>;
        imgOwnCandidates: string[];
        imgOwnHasLocal: boolean;
        canChooseImageFolder: boolean;
        attributeChanged: boolean;
        hasPicture: boolean;
    }
): void {
    const {
        originalSrc,
        originalSrcset,
        presetAbsoluteLocal,
        presetLocalProvenance,
        presetOriginalPath,
        candidateOriginMap,
        imgOwnCandidates,
        imgOwnHasLocal,
        canChooseImageFolder,
        attributeChanged,
        hasPicture,
    } = meta;

    const resolveFailingOriginal = (): string | undefined => {
        const failing = img.currentSrc || '';
        if (failing) {
            const mapped = candidateOriginMap.get(failing);
            if (mapped !== undefined) return mapped;
            try {
                const normalized = new URL(failing, window.location.href).href;
                const normMapped = candidateOriginMap.get(normalized);
                if (normMapped !== undefined) return normMapped;
            } catch { /* ignore */ }
            // If currentSrc is explicitly remote, do not misattribute it to an unused local candidate.
            if (isRemoteImageSource(failing)) return failing;
            if (isAbsoluteLocalImageSource(failing)) return failing;
            if (/^local-md:/i.test(failing)) return presetOriginalPath || originalSrc || '/local';
        }
        if (presetAbsoluteLocal || presetLocalProvenance) return presetOriginalPath || originalSrc || '/local';
        if (originalSrc) return originalSrc;
        if (originalSrcset) return imgOwnCandidates.find(c => isLocalImageOrigin(c)) ?? imgOwnCandidates[0];
        return undefined;
    };

    const syncFolderRecoveryAttr = () => {
        const failingOrig = resolveFailingOriginal();
        const failingIsLocal = isLocalImageOrigin(failingOrig)
            || ((presetAbsoluteLocal || presetLocalProvenance) && failingOrig === originalSrc);
        const activeSrc = img.currentSrc || img.getAttribute('src') || '';
        const failingIsEmbedded = !failingIsLocal
            && !(failingOrig && isRemoteImageSource(failingOrig))
            && ((!!failingOrig && /^data:/i.test(failingOrig)) || /^data:/i.test(activeSrc));
        if (failingIsLocal) {
            img.dataset.imageProvenance = 'local';
        } else if (failingOrig && isRemoteImageSource(failingOrig)) {
            img.dataset.imageProvenance = 'remote';
        } else if (failingIsEmbedded) {
            // Mark literal embedded data-URI payloads so broken embedded images expose a
            // source-oriented primary recovery action without offering folder access (W12-09).
            img.dataset.imageProvenance = 'embedded';
        } else {
            delete img.dataset.imageProvenance;
        }
        if (canChooseImageFolder && failingIsLocal) {
            img.dataset.chooseImageFolder = 'true';
        } else {
            delete img.dataset.chooseImageFolder;
        }
    };

    // Set initial attributes from Markdown provenance or img's own src/srcset (not unused <picture> <source> media rules).
    if (imgOwnHasLocal) {
        img.dataset.imageProvenance = 'local';
    } else if (imgOwnCandidates.some(c => isRemoteImageSource(c))) {
        img.dataset.imageProvenance = 'remote';
    } else if (imgOwnCandidates.some(c => /^data:/i.test(c))) {
        img.dataset.imageProvenance = 'embedded';
    } else {
        delete img.dataset.imageProvenance;
    }
    if (!canChooseImageFolder || !imgOwnHasLocal) {
        delete img.dataset.chooseImageFolder;
    } else {
        img.dataset.chooseImageFolder = 'true';
    }

    const markFailed = () => {
        syncFolderRecoveryAttr();
        img.setAttribute('data-missing-label', rendererLabels().imageNotFound);
        img.classList.add('image-load-failed');
        markRendererOwned(img, 'error-node');
    };
    const markLoaded = () => {
        img.removeAttribute('data-missing-label');
        img.classList.remove('image-load-failed');
        unmarkRendererOwned(img, 'error-node');
    };
    img.addEventListener('error', markFailed);
    img.addEventListener('load', markLoaded);
    // User-initiated retry for failed remote images keeps the existing incident until load
    // succeeds and never invokes local folder selection or automatic retry loops (W11-11).
    registerLocalRecoveryAction(img, () => {
        if (!img.isConnected) return;
        const hostPicture = img.closest('picture');
        if (hostPicture) {
            hostPicture.querySelectorAll<HTMLSourceElement>(':scope > source[srcset]').forEach(sourceNode => {
                const val = sourceNode.getAttribute('srcset');
                if (val !== null) {
                    sourceNode.removeAttribute('srcset');
                    sourceNode.setAttribute('srcset', val);
                }
            });
        }
        const curSrcset = img.getAttribute('srcset');
        if (curSrcset !== null) {
            img.removeAttribute('srcset');
            img.setAttribute('srcset', curSrcset);
        }
        const curSrc = img.getAttribute('src');
        if (curSrc !== null) {
            img.removeAttribute('src');
            img.setAttribute('src', curSrc);
        }
    });

    // Catch fast-failing loads (including srcset-only and <picture> images) that errored
    // before listeners attached and did not trigger a fresh fetch via attribute rewrite.
    // Verify via decode() when available and recheck candidate identity on settlement so a
    // stale rejection for an earlier candidate never marks a newer replacement failed (W20-07).
    if (!attributeChanged && (originalSrc || originalSrcset || hasPicture) && img.complete && img.naturalWidth === 0) {
        if (typeof img.decode === 'function') {
            const probeKey = imgZeroWidthProbeKey(img);
            void verifyCompletedZeroWidthImage(img).then(ok => {
                if (!ok && img.isConnected && img.complete && img.naturalWidth === 0 && imgZeroWidthProbeKey(img) === probeKey) {
                    markFailed();
                }
            });
        } else {
            markFailed();
        }
    }
}

function prepareRenderedImages(roots: readonly Element[], options: RenderOptions): void {
    // Capture folder capability once as a primitive boolean so retained image listeners never
    // close over `options` (`prevContent`, `imageData`, `imageAssets`) (W20-06).
    const canChooseImageFolder = options.canChooseImageFolder === true;
    // Map normalized candidate URLs back to their author-written source strings per <picture>/<img>
    // so failure recovery checks the actual failing `currentSrc` rather than an unused candidate.
    const pictureCandidateOrigins = new WeakMap<Element, Map<string, string>>();

    const registerCandidateOrigin = (map: Map<string, string>, rawUrl: string, resolvedUrl: string) => {
        map.set(resolvedUrl, rawUrl);
        map.set(rawUrl, rawUrl);
        try {
            map.set(new URL(resolvedUrl, window.location.href).href, rawUrl);
        } catch {
            // Keep literal mapping when base cannot resolve custom schemes in test envs.
        }
    };

    (queryRoots(roots, 'source[srcset]') as HTMLSourceElement[]).forEach(sourceEl => {
        const srcset = sourceEl.getAttribute('srcset');
        if (!srcset) return;
        const picture = sourceEl.closest('picture');
        const map = picture ? (pictureCandidateOrigins.get(picture) ?? new Map<string, string>()) : null;
        if (picture && map) pictureCandidateOrigins.set(picture, map);
        const rewrittenParts = parseSrcset(srcset).map(({ url, descriptor }) => {
            const resolved = resolveImageSource(url, options);
            if (map) registerCandidateOrigin(map, url, resolved);
            return descriptor ? `${resolved} ${descriptor}` : resolved;
        });
        const rewritten = rewrittenParts.join(', ');
        if (rewritten !== srcset) sourceEl.setAttribute('srcset', rewritten);
    });

    (queryRoots(roots, 'img[src], img[srcset], img[data-invalid-image-source="true"], picture img') as HTMLImageElement[]).forEach(img => {
        if (img.getAttribute('data-invalid-image-source') === 'true') {
            // Authored non-empty `srcset` was stripped as invalid by sanitizer (W14-06): mark
            // as an owned local image failure so inline recovery, Report controls, and export
            // readiness agree instead of silently blocking export without an inline incident.
            img.dataset.imageProvenance = 'local';
            delete img.dataset.chooseImageFolder;
            img.setAttribute('data-missing-label', rendererLabels().imageNotFound);
            img.classList.add('image-load-failed');
            markRendererOwned(img, 'error-node');
            return;
        }
        const picture = img.closest('picture');
        const originalSrc = img.getAttribute('src');
        const originalSrcset = img.getAttribute('srcset');
        const pictureHasSource = Boolean(picture && Array.from(picture.children).some(c =>
            c.tagName === 'SOURCE' && Boolean(c.getAttribute('srcset')?.trim())
        ));
        if (!originalSrc?.trim() && !originalSrcset?.trim() && !pictureHasSource) {
            return;
        }
        const candidateOriginMap = new Map<string, string>();
        if (picture) {
            const picMap = pictureCandidateOrigins.get(picture);
            if (picMap) {
                picMap.forEach((raw, key) => candidateOriginMap.set(key, raw));
            }
        }

        const originalCandidates: string[] = [];
        if (originalSrc) originalCandidates.push(originalSrc);
        if (originalSrcset) originalCandidates.push(...parseSrcset(originalSrcset).map(c => c.url));
        if (picture) {
            const picMap = pictureCandidateOrigins.get(picture);
            if (picMap) originalCandidates.push(...picMap.values());
        }

        const hasRemote = originalCandidates.some(c => isRemoteImageSource(c));
        if (hasRemote) {
            img.referrerPolicy = 'no-referrer';
        }

        let attributeChanged = false;
        if (originalSrcset) {
            const rewrittenParts = parseSrcset(originalSrcset).map(({ url, descriptor }) => {
                const resolved = resolveImageSource(url, options);
                registerCandidateOrigin(candidateOriginMap, url, resolved);
                return descriptor ? `${resolved} ${descriptor}` : resolved;
            });
            const rewrittenSrcset = rewrittenParts.join(', ');
            if (rewrittenSrcset !== originalSrcset) {
                img.setAttribute('srcset', rewrittenSrcset);
                attributeChanged = true;
            }
        }

        if (originalSrc) {
            if (relativeImageSource(originalSrc)) img.setAttribute('data-original-image-source', originalSrc);
            const resolvedSource = constrainSVGImage(img, resolveImageSource(originalSrc, options));
            registerCandidateOrigin(candidateOriginMap, originalSrc, resolvedSource);
            if (resolvedSource !== originalSrc) {
                img.setAttribute('src', resolvedSource);
                attributeChanged = true;
            }
        }

        const presetAbsoluteLocal = img.dataset.chooseImageFolder === 'true';
        const presetOriginalPath = img.getAttribute('data-original-image-source') || '';
        const presetLocalProvenance = img.dataset.imageProvenance === 'local'
            || !!presetOriginalPath;
        if (originalSrc && presetLocalProvenance) {
            // Retain local provenance for Markdown images already inlined to data: URLs before DOM pass (W8-06).
            registerCandidateOrigin(candidateOriginMap, presetOriginalPath || '/local', originalSrc);
            const currentResolved = img.getAttribute('src') || '';
            if (currentResolved && currentResolved !== originalSrc) {
                registerCandidateOrigin(candidateOriginMap, presetOriginalPath || '/local', currentResolved);
            }
        }
        const imgOwnCandidates: string[] = [];
        if (originalSrc) imgOwnCandidates.push(originalSrc);
        if (originalSrcset) imgOwnCandidates.push(...parseSrcset(originalSrcset).map(c => c.url));
        const imgOwnHasLocal = presetAbsoluteLocal || presetLocalProvenance || imgOwnCandidates.some(c => isLocalImageOrigin(c));

        attachRenderedImageLifecycle(img, {
            originalSrc,
            originalSrcset,
            presetAbsoluteLocal,
            presetLocalProvenance,
            presetOriginalPath,
            candidateOriginMap,
            imgOwnCandidates,
            imgOwnHasLocal,
            canChooseImageFolder,
            attributeChanged,
            hasPicture: Boolean(picture),
        });
    });

    prepareSVGImages(roots, options);
}

const preparedSVGImages = new WeakSet<Element>();
const svgImageRetryHandlers = new WeakMap<Element, () => void>();

/**
 * Rewrites and monitors inline and diagram-generated SVG `<image href / xlink:href>` references
 * through the same authorized pipeline, including `data:` URI load/error tracking (W14, W15),
 * dual-attribute normalization (W11-13), and folder/remote retry recovery (W16, W11-11).
 */
function prepareSVGImages(roots: readonly Element[], options: RenderOptions): void {
    queryRoots(roots, 'svg image').forEach(svgImg => {
        if (preparedSVGImages.has(svgImg)) return;
        preparedSVGImages.add(svgImg);
        // Match SVG 2 attribute-presence precedence and native MarkdownImageDataCollector (W11-13, Q13-17):
        // when `href` is present (even if blank), it supersedes `xlink:href` without falling back.
        const hasHref = svgImg.hasAttribute('href');
        const rawHref = hasHref
            ? (svgImg.getAttribute('href') ?? '').trim()
            : (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? svgImg.getAttribute('xlink:href') ?? '').trim();
        if (hasHref) {
            svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
            svgImg.removeAttribute('xlink:href');
            if (!rawHref) {
                svgImg.removeAttribute('href');
                return;
            }
        }
        if (!rawHref) return;
        if (relativeImageSource(rawHref)) svgImg.setAttribute('data-original-image-source', rawHref);
        const resolved = resolveImageSource(rawHref, options);

        const isLocalSvgHref = !!relativeImageSource(rawHref) || isAbsoluteLocalImageSource(rawHref);
        if (isLocalSvgHref) {
            svgImg.setAttribute('data-image-provenance', 'local');
        } else if (isRemoteImageSource(rawHref)) {
            svgImg.setAttribute('data-image-provenance', 'remote');
        } else if (/^data:/i.test(rawHref)) {
            svgImg.setAttribute('data-image-provenance', 'embedded');
        } else {
            svgImg.removeAttribute('data-image-provenance');
        }
        const canRecoverFolder = options.canChooseImageFolder === true && isLocalSvgHref;
        if (canRecoverFolder) {
            svgImg.setAttribute('data-choose-image-folder', 'true');
        } else {
            svgImg.removeAttribute('data-choose-image-folder');
        }

        const findOuterSVG = (): SVGSVGElement | null => {
            let outer = svgImg.closest('svg');
            while (outer?.parentElement?.closest('svg')) {
                outer = outer.parentElement.closest('svg');
            }
            return outer;
        };
        const syncOuterSVGError = () => {
            const outer = findOuterSVG();
            if (!outer) return;
            const failedImgs = outer.querySelectorAll('image.image-load-failed');
            if (failedImgs.length > 0) {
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
                } else {
                    outer.removeAttribute('data-image-provenance');
                }
                markRendererOwned(outer, 'error-node');
            } else {
                outer.classList.remove('svg-image-load-failed');
                outer.removeAttribute('data-choose-image-folder');
                outer.removeAttribute('data-image-provenance');
                unmarkRendererOwned(outer, 'error-node');
            }
        };

        const needsAsyncWait = /^(?:local-md|https?|blob|data):/i.test(resolved);
        let tracker = needsAsyncWait ? trackSVGImageLoad(svgImg) : null;

        svgImageRetryHandlers.set(svgImg, () => {
            if (!svgImg.isConnected) return;
            const cur = hasHref
                ? (svgImg.getAttribute('href') || '')
                : (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') || svgImg.getAttribute('xlink:href') || '');
            if (!cur) return;
            if (/^(?:local-md|https?|blob|data):/i.test(cur)) {
                tracker = trackSVGImageLoad(svgImg);
            }
            if (hasHref) {
                svgImg.removeAttribute('href');
                svgImg.setAttribute('href', cur);
            } else {
                svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                svgImg.removeAttribute('xlink:href');
                svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', cur);
            }
        });

        const initialOuter = findOuterSVG();
        if (initialOuter) {
            registerLocalRecoveryAction(initialOuter, () => {
                if (!initialOuter.isConnected) return;
                initialOuter.querySelectorAll('image.image-load-failed[data-image-provenance="remote"]').forEach(imgNode => {
                    svgImageRetryHandlers.get(imgNode)?.();
                });
            });
        }

        svgImg.addEventListener('error', () => {
            svgImg.classList.add('image-load-failed');
            markRendererOwned(svgImg, 'error-node');
            syncOuterSVGError();
            tracker?.markFailed();
        });
        svgImg.addEventListener('load', () => {
            svgImg.classList.remove('image-load-failed');
            unmarkRendererOwned(svgImg, 'error-node');
            syncOuterSVGError();
            tracker?.markLoaded();
        });

        // Attach listeners and tracking BEFORE mutating href so fast/cached loads are observed.
        if (resolved !== rawHref) {
            if (hasHref) svgImg.setAttribute('href', resolved);
            else svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', resolved);
        } else if (needsAsyncWait) {
            // Clear and re-assign unchanged href so WebKit dispatches load/error after listener attachment.
            if (hasHref) {
                svgImg.removeAttribute('href');
                svgImg.setAttribute('href', resolved);
            } else {
                svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                svgImg.removeAttribute('xlink:href');
                svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', resolved);
            }
        }
    });
}

window.exportHTML = exportDocumentHTML;
window.exportHTMLPackage = exportDocumentHTMLPackage;
window.setNativeToolbarWidth = setNativeToolbarWidth;

window.setContentsSide = function (side: string) {
    const normalized = side === 'left' ? 'left' : 'right';
    if (document.documentElement.dataset.tocSide === normalized) return;
    const anchor = captureReadingAnchor();
    document.documentElement.dataset.tocSide = normalized;
    if (toc?.isMounted()) toc.updateLayout();
    updateReadingControlsLayout();
    restoreReadingAnchor(anchor);
};

function applyInterfaceDirection(language?: string): boolean {
    const effective = currentRendererLanguage(language);
    const isRtl = effective === 'ar';
    document.documentElement.setAttribute('lang', effective);
    if (isRtl) document.documentElement.setAttribute('dir', 'rtl');
    else document.documentElement.removeAttribute('dir');
    return isRtl;
}

/** Shared shell initialization for both Preview and Source View so direct Source opens stay consistent. */
function initializeShell(options: RenderOptions, outputDiv: HTMLElement): boolean {
    if (options.fontSize) {
        outputDiv.style.fontSize = options.fontSize + 'px';
    }
    if (options.nativeToolbarWidth !== undefined) {
        setNativeToolbarWidth(options.nativeToolbarWidth);
    }

    currentContext = options.context ?? currentContext ?? 'app';
    window.__fluxContext = currentContext;
    document.documentElement.setAttribute('data-context', currentContext);
    document.documentElement.setAttribute('data-can-open-in-host-app', options.canOpenInHostApp === false ? 'false' : 'true');
    // Compact Finder panes force #search-container hidden in CSS; clear any prior Find session on entry (W21-18).
    if (currentContext === 'finder') {
        searchUI?.hide();
        searchEngine?.clear();
    }

    if (options.contentsSide !== undefined) window.setContentsSide(options.contentsSide);

    if (options.uiLanguage !== undefined) {
        window.__fluxLang = options.uiLanguage === 'system' ? undefined : options.uiLanguage;
    }
    const interfaceIsRtl = applyInterfaceDirection();

    const controlsElement = shellElementById('reading-controls');
    if (controlsElement && !readingControls?.isMounted()) {
        readingControls?.dispose();
        readingControls = new ReadingControls(controlsElement);
    }
    const statusElement = shellElementById('reading-status');
    if (statusElement && !readingStatus?.isMounted()) {
        readingStatus?.dispose();
        readingStatus = new ReadingStatus(statusElement);
    }
    if (!toc || !toc.isMounted()) {
        toc?.dispose();
        try { toc = new TableOfContents('toc-container'); } catch {
            logToSwift('JS Warning: TOC initialization failed');
        }
    }
    if (!searchEngine || !searchUI || !searchUI.isMounted()) {
        searchUI?.dispose();
        searchUI = null;
        searchEngine?.clear();
        try {
            searchEngine = new SearchEngine();
            searchUI = new SearchUI('search-container', searchEngine);
        } catch {
            logToSwift('JS Warning: Search initialization failed');
        }
    } else {
        searchUI.refreshLabels();
    }
    if (!helpOverlay) {
        try {
            helpOverlay = new HelpOverlay();
        } catch {
            logToSwift('JS Warning: HelpOverlay initialization failed');
        }
    } else {
        helpOverlay.refreshLanguage();
    }
    refreshErrorFeedbackLanguage();
    const collapseSlot = shellElementById('collapse-btn-container');
    if (!blockquoteCollapse || !collapseSlot?.contains(collapseSlot.querySelector('.blockquote-collapse-toggle'))) {
        blockquoteCollapse = null;
        try {
            blockquoteCollapse = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        } catch {
            logToSwift('JS Warning: BlockquoteCollapse initialization failed');
        }
    }
    return interfaceIsRtl;
}

window.verifyQuickLookProbe = (heading, boldText) => {
    const root = shellElementById('markdown-preview');
    if (renderStatus !== 'completed' || completedRenderGeneration !== renderGeneration || !root?.isConnected ||
        root.classList.contains('source-mode') || root.querySelector('.render-error')) return false;
    const title = root.querySelector('h1');
    const strong = root.querySelector('p strong');
    const visible = (element: Element | null): boolean => {
        if (!element) return false;
        const box = element.getBoundingClientRect();
        if (box.width <= 0 || box.height <= 0) return false;
        for (let node: Element | null = element; node; node = node.parentElement) {
            const style = getComputedStyle(node);
            if (style.display === 'none' || style.visibility === 'hidden' ||
                style.visibility === 'collapse' || style.opacity === '0') return false;
        }
        return true;
    };
    return title?.textContent === heading && strong?.textContent === boldText &&
        visible(root) && visible(title) && visible(strong);
};

function preflightFollowAppend(
    text: string,
    options: RenderOptions
): { accepted: true; text: string; options: RenderOptions; preflightImageSig?: string } | { accepted: false } {
    if (options.followAppendBase === undefined) {
        return { accepted: true, text, options };
    }
    const followCapable = options.context === 'quicklook' && options.followFile === true && options.format !== 'tsv';
    const documentIdentity = options.documentId || options.documentGeneration || `${options.context || ''}:${options.baseUrl || ''}/${options.filename || ''}`;
    const sameDocument = renderedDocumentIdentity !== undefined && renderedDocumentIdentity === documentIdentity && renderedViewMode === 'preview';
    const outputRoot = shellElementById('markdown-preview');
    const base = followSnapshot;
    if (!followCapable || !sameDocument || renderStatus !== 'completed' || isFeedbackCommitPending() ||
        (outputRoot && followFile && !followFile.owns(outputRoot)) ||
        followFile?.status().active !== true || !base ||
        base.text.length !== options.followAppendBase || base.key !== followKey(options) ||
        (base.hasSchemeImages && (base.renderVersion ?? undefined) !== (options.renderVersion ?? undefined)) ||
        base.hasUnresolvedPrefixContext) {
        return { accepted: false };
    }
    const preflightImageSig = computeImageSignature(options);
    if ((base.imageSignature ?? '') !== preflightImageSig) {
        return { accepted: false };
    }
    return {
        accepted: true,
        text: base.text + text,
        options: { ...options, prevContent: base.text, followAppendBase: undefined },
        preflightImageSig,
    };
}

async function renderMarkdownImpl(text: string, options: RenderOptions = {}, preflightImageSig?: string): Promise<RenderResult> {
    const followCapable = options.context === 'quicklook' && options.followFile === true && options.format !== 'tsv';
    document.documentElement.dataset.followControl = String(followCapable);
    const documentIdentity = options.documentId || options.documentGeneration || `${options.context || ''}:${options.baseUrl || ''}/${options.filename || ''}`;
    const sameDocument = renderedDocumentIdentity !== undefined && renderedDocumentIdentity === documentIdentity && renderedViewMode === 'preview';
    const protectSelection = options.context === 'quicklook' && currentContext === 'quicklook' &&
        sameDocument && options.format !== 'tsv';
    const outputRoot = shellElementById('markdown-preview');
    if (!followCapable || !sameDocument || (outputRoot && followFile && !followFile.owns(outputRoot))) {
        followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
    }
    discardStalePrintRestores();
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    hideLinkOpenFailureNotice();
    const wasFollowing = followSnapshot !== undefined;
    closeDiagramFocus({ restoreState: false });
    const followingAtStart = sameDocument && followCapable && followFile?.status().active === true;
    const preservedReading = beginReadingRender(options.documentId, { preserveScroll: followingAtStart, localIdentity: documentIdentity });
    const callId = ++renderGeneration;
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = callId;
    const startFeedbackEpoch = feedbackEpoch;
    let requestedTheme = options.theme || 'default';
    if (requestedTheme === 'system') {
        requestedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default';
    } else if (requestedTheme === 'light') {
        requestedTheme = 'default';
    }
    const startThemeRev = ++themeRevision;
    abortActiveWork(true);
    const renderSignal = activeRenderAbort.signal;
    abortStaleExportWaits();
    renderStatus = 'pending';
    clearDiagramThemeRefreshCache();
    setActiveSourceSnapshot(null);
    const isCurrent = () => callId === renderGeneration && startFeedbackEpoch === feedbackEpoch;

    // Hold new feedback generation pending until the new DOM commits so old errors cannot
    // be attributed to the next document during async MathJax/module imports.
    // For same-document reloads (in BOTH Host App and Quick Look), keep the previous generation's
    // live controls active until DOM commit instead of blanking them before replacement (W5-08, W11-03).
    const targetFeedbackGen = options.documentGeneration || pendingFeedbackGeneration() || feedbackGeneration();
    const stagedSameDocument = !!options.documentGeneration
        && options.documentGeneration === pendingFeedbackGeneration()
        && !isFeedbackCommitPending()
        && !!feedbackGeneration();
    const keepExistingFeedbackUntilCommit = (sameDocument || stagedSameDocument)
        && !isFeedbackCommitPending()
        && !!feedbackGeneration();
    if (!keepExistingFeedbackUntilCommit && options.documentGeneration && options.documentGeneration !== feedbackGeneration()) {
        beginPendingFeedbackGeneration(options.documentGeneration);
    } else if (keepExistingFeedbackUntilCommit && targetFeedbackGen && targetFeedbackGen !== feedbackGeneration() && targetFeedbackGen !== pendingFeedbackGeneration()) {
        stagePendingFeedbackGeneration(targetFeedbackGen);
    }
    const capturedPendingFeedbackRev = pendingFeedbackGenerationRevision();

    if (!keepExistingFeedbackUntilCommit && !protectSelection) {
        pruneDiagramActions(targetFeedbackGen);
    }
    if (protectSelection && outputRoot) {
        const safe = await waitForSafeCommit(outputRoot, isCurrent);
        if (!safe || !isCurrent()) return;
        pruneDiagramActions(targetFeedbackGen);
    }
    if (!keepExistingFeedbackUntilCommit && !protectSelection) {
        disposeBlockCopy();
        disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
        disposeSVGZoom?.(); disposeSVGZoom = undefined;
    }
    logToSwift(`[renderMarkdown:${callId}] START textLen=${text.length}`);
    const outputDiv = shellElementById('markdown-preview');
    const loadingDiv = shellElementById('loading-status');

    if (loadingDiv) loadingDiv.style.display = 'none';

    if (!outputDiv) {
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift('JS Error: markdown-preview element not found');
        return;
    }

    outputDiv.classList.remove('source-mode');
    setViewModeAttribute('preview');
    window.setDefaultCopyFormat(options.defaultCopyFormat ?? 'rich-text');
    document.documentElement.setAttribute('data-document-format', 'markdown');

    applyCodeTheme(options.codeHighlightTheme || 'default');
    syncDocumentBaseUrl(options.baseUrl);

    const interfaceIsRtl = initializeShell(options, outputDiv);

    // Adopt any updateTheme() that arrived during the initial selection wait rather than overwriting it (W09).
    let currentTheme: string;
    if (themeRevision === startThemeRev) {
        currentTheme = requestedTheme;
        activeTheme = currentTheme === 'dark' ? 'dark' : 'default';
    } else {
        currentTheme = activeTheme;
    }
    const mermaidTheme: 'dark' | 'default' = currentTheme === 'dark' ? 'dark' : 'default';
    let renderedDiagramThemeRev = themeRevision;
    document.documentElement.setAttribute('data-theme', currentTheme);

    let releaseFollowCommit: (() => void) | undefined;
    try {
        lastTsvLimited = false;
        lastTsvTruncated = false;
        document.documentElement.dataset.largeDocument = String(options.format !== 'tsv' && text.length > LARGE_DOCUMENT_CHARS);
        if (options.format === 'tsv') {
            if (keepExistingFeedbackUntilCommit && !protectSelection) {
                pruneDiagramActions(targetFeedbackGen);
            }
            disposeBlockCopy();
            disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
            disposeSVGZoom?.(); disposeSVGZoom = undefined;
            disposeMathLayout?.(); disposeMathLayout = undefined;
            clearMathStyles();
            clearRenderedSource(outputDiv);
            // Reset line-number attributes cleanly at TSV entry so TSV preview never inherits
            // a previous Markdown document's gutter or relative-line state (W11-15).
            document.documentElement.setAttribute('data-line-numbers', 'false');
            document.documentElement.setAttribute('data-line-numbers-relative', 'false');
            lastShowLineNumbers = false;
            const sameSearchDoc = lastSearchedDocumentIdentity === documentIdentity;
            const { savedSearchIndex } = capturePreservedSearchIndex(sameSearchDoc, documentIdentity);
            renderedDocumentIdentity = documentIdentity;
            renderedViewMode = 'preview';
            lastSearchedDocumentIdentity = documentIdentity;
            document.documentElement.setAttribute('data-document-format', 'tsv');
            searchEngine?.clear();
            const rendered = renderTSVTable(text, options.isTruncated === true);
            lastTsvLimited = rendered.result.limited;
            lastTsvTruncated = rendered.result.truncated;
            outputDiv.innerHTML = '';
            outputDiv.appendChild(rendered.element);
            outputDiv.setAttribute('dir', 'ltr');
            pruneDisconnectedDiffMarks(outputDiv);
            hideLinkStatusBar();
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.setInitialState(false);
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            readingStatus?.render(text, options.filename);
            updateReadingControlsLayout();
            toc?.render([]);
            finishReadingRender(options.readingState, preservedReading, sameDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            logToSwift(`[renderMarkdown:${callId}] TSV rendered rows=${rendered.result.rows.length} columns=${rendered.result.columns}`);
            return;
        }
        const windowLine = options.sourceLineStart ?? 0;
        const unknownLineOffset = options.sourceLineStartUnknown === true;
        document.documentElement.setAttribute('data-line-numbers-relative', unknownLineOffset ? 'true' : 'false');
        const suppressFrontMatter = windowLine > 0 || options.windowStartsAfterByteZero === true || unknownLineOffset;
        const fm = suppressFrontMatter ? { yaml: null, body: text, closingLine: undefined } : extractFrontMatter(text);
        const { yaml, body } = fm;
        const sourceLineOffset = windowLine + (body.length === 0 && fm.closingLine !== undefined
            ? fm.closingLine
            : text.slice(0, text.length - body.length).split(/\r\n|\r|\n/).length - 1);
        const frontMatterEndLine = fm.closingLine ?? sourceLineOffset;
        const frontMatterHtml = yaml ? `<div data-source-line="1" data-source-line-end="${frontMatterEndLine}">${renderFrontMatterHtml(yaml)}</div>` : '';

        const typstSources = new Map<string, string>();
        const parser = buildMd(options.enableTypst !== false, typstSources);
        const largePreview = options.context === 'quicklook' && body.length > LARGE_DOCUMENT_CHARS;
        if (options.enableEmoji !== false) parser.use(largePreview ? largePreviewEmoji : emoji);
        const enableTypst = options.enableTypst !== false;
        const mathNamespace = `fxeq-${callId}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}`;
        const mathSources = installMathSyntax(parser, mathNamespace);

        const renderBody = body;

        const showLineNumbers = options.showLineNumbers !== false;
        document.documentElement.setAttribute('data-line-numbers', showLineNumbers ? 'true' : 'false');
        lastShowLineNumbers = showLineNumbers;

        installSourceRuleWrappers(parser);
        const prefix = text.slice(0, text.length - body.length);
        const key = followKey(options);
        const following = followCapable && followFile?.status().active === true;
        // Skip scanning image payloads when Follow cannot compare or save a snapshot, and reuse
        // any signature already computed during followAppendBase preflight (W12-13).
        const imageSig = following ? (preflightImageSig ?? computeImageSignature(options)) : '';
        const parseEnvironment = (lineOffset: number, seed?: FollowSnapshot) => ({
            baseUrl: options.baseUrl,
            canChooseImageFolder: options.canChooseImageFolder,
            imageData: options.imageData,
            imageAssets: options.imageAssets,
            imageAliases: options.imageAliases,
            renderVersion: options.renderVersion,
            sourceLineOffset: lineOffset,
            references: {} as Record<string, unknown>,
            abbreviations: undefined as Record<string, string> | undefined,
            headingSlugs: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.slug ?? heading.id)),
            headingDomIds: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.id)),
            explicitHtmlIds: new Set(seed?.explicitIds?.filter(entry => entry.line < lineOffset).map(entry => entry.id)),
            scannedExplicitIds: [] as Array<{ line: number; id: string }>,
            footnotes: undefined as unknown,
            mathmlBlocks: [] as MathMLBlockEntry[],
        });
        let previous = following
            ? reusableSnapshot(text, key, prefix, imageSig, options.renderVersion, activeTheme, outputDiv)
            : undefined;
        let tailSource = '';
        let environment = parseEnvironment(sourceLineOffset);
        let tokens: ReturnType<typeof parser.parse> = [];
        if (previous) {
            tailSource = text.slice(previous.restart.offset);
            environment = parseEnvironment(previous.restart.line, previous);
            tokens = parser.parse(tailSource, environment);
            // Fall back to a fresh full parse if an authored HTML `id` in the appended tail
            // collides with any retained heading's DOM ID or original slug (W17-03).
            const retainedIds = new Set<string>();
            for (const heading of previous.headings) {
                if (heading.line < previous.restart.line) {
                    retainedIds.add(heading.id);
                    if (heading.slug) retainedIds.add(heading.slug);
                }
            }
            const tailAuthoredIdConflicts = (environment.scannedExplicitIds || []).some(
                entry => retainedIds.has(entry.id)
            );
            if (hasDefinitions(environment) || tailAuthoredIdConflicts) previous = undefined;
        }
        if (!previous) {
            environment = parseEnvironment(sourceLineOffset);
            tokens = parser.parse(renderBody, environment);
        }
        const headingLines: number[] = [];
        const headingSlugsList: Array<string | undefined> = [];
        for (const token of tokens) {
            if (token.type === 'heading_open') {
                headingLines.push(token.map?.[0] ?? 0);
                const rawHeadingSlug = (token.meta as { rawHeadingSlug?: string } | null)?.rawHeadingSlug;
                headingSlugsList.push(rawHeadingSlug ?? token.attrGet('data-heading-slug') ?? token.attrGet('id') ?? undefined);
            }
        }
        const parsedHeadings = extractHeadings(tokens).map((heading, index) => ({
            line: headingLines[index], level: heading.level, text: heading.text, id: heading.id, slug: headingSlugsList[index],
        }));
        const restartLine = previous?.restart.line;
        const headings = previous
            ? [...previous.headings.filter(heading => heading.line < restartLine!), ...parsedHeadings]
            : parsedHeadings;
        const parsedExplicitIds = (environment.scannedExplicitIds || []).map(entry => ({
            line: entry.line + (previous ? restartLine! : sourceLineOffset),
            id: entry.id,
        }));
        const explicitIds = previous
            ? [...(previous.explicitIds || []).filter(entry => entry.line < restartLine!), ...parsedExplicitIds]
            : parsedExplicitIds;
        const tempDiv = document.createElement('div');
        const canBatch = largePreview &&
            options.progressive !== false && !previous && !(following && wasFollowing) && !mathSources.length && !environment.footnotes;
        const batches = canBatch ? quickLookTokenBatches(tokens, following) : [];
        const renderBatch = (index: number) => {
            const { start, end } = batches[index];
            const html = parser.renderer.render(tokens.slice(start, end), parser.options, environment);
            return sanitizeDocumentFragment((start === 0 ? frontMatterHtml : '') + html);
        };
        if (batches.length && !outputDiv.firstElementChild) {
            await nextTask();
            if (!isCurrent()) return;
        }
        const documentFragment = batches.length ? renderBatch(0) :
            sanitizeDocumentFragment((previous ? '' : frontMatterHtml) + parser.renderer.render(tokens, parser.options, environment));

        // Reconcile suppressed heading aliases against actually surviving IDs after full-document
        // sanitization (e.g. if a split tag like `<form>` caused an inner explicit `id` to be stripped) (W18-06).
        // For incremental Follow updates, also include surviving IDs from the retained DOM prefix (W19-02).
        const suppressedSlugs = (environment as { suppressedHeadingSlugs?: Map<string, string> }).suppressedHeadingSlugs;
        if (!batches.length && suppressedSlugs && suppressedSlugs.size > 0) {
            const survivingIds = new Set<string>();
            if (previous) {
                const cut = blockElement(outputDiv, previous.restart.line + 1, true);
                if (cut) {
                    outputDiv.querySelectorAll<HTMLElement>('[id]').forEach(el => {
                        if (el.id && el !== cut && !cut.contains(el) && (el.compareDocumentPosition(cut) & Node.DOCUMENT_POSITION_FOLLOWING)) {
                            survivingIds.add(el.id);
                        }
                    });
                } else {
                    for (const h of previous.headings) {
                        if (h.line < restartLine! && h.id) survivingIds.add(h.id);
                    }
                    for (const e of previous.explicitIds || []) {
                        if (e.line < restartLine! && e.id) survivingIds.add(e.id);
                    }
                }
            }
            documentFragment.querySelectorAll<HTMLElement>('[id]').forEach(el => {
                if (el.id) survivingIds.add(el.id);
            });
            for (const [domId, rawSlug] of suppressedSlugs.entries()) {
                if (survivingIds.has(rawSlug)) continue;
                const headingEl = Array.from(documentFragment.querySelectorAll<HTMLElement>('h1[id],h2[id],h3[id],h4[id],h5[id],h6[id]'))
                    .find(h => h.id === domId);
                if (!headingEl) continue;
                const preferred = safeHeadingDomId(rawSlug);
                if (!survivingIds.has(preferred)) {
                    survivingIds.delete(domId);
                    headingEl.id = preferred;
                    survivingIds.add(preferred);
                    for (const h of headings) {
                        if (h.id === domId) h.id = preferred;
                    }
                    if (preferred !== rawSlug) {
                        headingEl.setAttribute('data-heading-slug', rawSlug);
                    }
                } else {
                    headingEl.setAttribute('data-heading-slug', rawSlug);
                }
            }
        }

        // Allocate collision-free footnote item/ref IDs whenever a heading or authored element
        // already uses `fn1` / `fnref1`, updating both link directions atomically (W9-13).
        const footnoteSection = documentFragment.querySelector('section.footnotes');
        if (footnoteSection) {
            const fnItems = Array.from(footnoteSection.querySelectorAll<HTMLElement>('li.footnote-item[id]'));
            const fnRefAnchors = Array.from(documentFragment.querySelectorAll<HTMLAnchorElement>('sup.footnote-ref > a[id]'));
            const fnOwnedSet = new Set<Element>([...fnItems, ...fnRefAnchors]);
            const usedIds = new Set<string>();
            documentFragment.querySelectorAll<HTMLElement>('[id], [data-heading-slug]').forEach(el => {
                if (fnOwnedSet.has(el)) return;
                const id = el.getAttribute('id');
                if (id) usedIds.add(id);
                const slug = el.getAttribute('data-heading-slug');
                if (slug) usedIds.add(slug);
            });
            const assignedFnIds = new Set<string>();
            const allocateUniqueFootnoteId = (base: string): string => {
                if (!usedIds.has(base) && !assignedFnIds.has(base) && !isShellReservedId(base)) {
                    assignedFnIds.add(base);
                    return base;
                }
                let candidate = `${base}-footnote`;
                let suffix = 2;
                while (usedIds.has(candidate) || assignedFnIds.has(candidate) || isShellReservedId(candidate)) {
                    candidate = `${base}-footnote-${suffix++}`;
                }
                assignedFnIds.add(candidate);
                return candidate;
            };
            const fnItemRemap = new Map<string, string>();
            for (const item of fnItems) {
                const oldId = item.id;
                const newId = allocateUniqueFootnoteId(oldId);
                if (newId !== oldId) {
                    item.id = newId;
                    fnItemRemap.set(oldId, newId);
                }
            }
            if (fnItemRemap.size > 0) {
                for (const refLink of Array.from(documentFragment.querySelectorAll<HTMLAnchorElement>('sup.footnote-ref > a[href^="#"]'))) {
                    const dest = (refLink.getAttribute('href') || '').slice(1);
                    const mapped = fnItemRemap.get(dest);
                    if (mapped) refLink.setAttribute('href', `#${mapped}`);
                }
            }
            const fnRefRemap = new Map<string, string>();
            for (const refAnchor of fnRefAnchors) {
                const oldId = refAnchor.id;
                const newId = allocateUniqueFootnoteId(oldId);
                if (newId !== oldId) {
                    refAnchor.id = newId;
                    fnRefRemap.set(oldId, newId);
                }
            }
            if (fnRefRemap.size > 0) {
                for (const backref of Array.from(footnoteSection.querySelectorAll<HTMLAnchorElement>('a.footnote-backref[href^="#"]'))) {
                    const dest = (backref.getAttribute('href') || '').slice(1);
                    const mapped = fnRefRemap.get(dest);
                    if (mapped) backref.setAttribute('href', `#${mapped}`);
                }
            }
        }

        if (options.enableKatex !== false) {
            documentFragment.querySelectorAll('math').forEach(math => {
                if (math.closest('pre, code, mjx-assistive-mml') || math.parentElement?.closest('math')) return;
                const mathmlHost = math.parentElement?.hasAttribute('data-flux-mathml-idx') && math.parentElement.children.length === 1
                    ? math.parentElement
                    : null;
                const hostIdx = mathmlHost ? Number(mathmlHost.getAttribute('data-flux-mathml-idx')) : -1;
                const recorded = hostIdx >= 0 ? environment.mathmlBlocks[hostIdx] : undefined;
                const raw = recorded ? recorded.raw : math.outerHTML;
                const payload = math.outerHTML;
                const display = math.getAttribute('display') === 'block';
                const sourceBlock = mathmlHost ?? math.closest('[data-source-line]');
                const firstLine = recorded ? recorded.firstLine : Number(sourceBlock?.getAttribute('data-source-line') || 1);
                const lastLine = recorded
                    ? recorded.lastLine
                    : Math.max(firstLine, Number(sourceBlock?.getAttribute('data-source-line-end') || firstLine));
                const id = `${mathNamespace}-mml-${mathSources.length}`;
                mathSources.push({ id, kind: 'mathml', raw, payload, display, firstLine, lastLine });
                const holder = document.createElement(display ? 'div' : 'span');
                holder.className = 'flux-math-source';
                holder.dataset.mathId = id;
                if (mathmlHost) {
                    holder.setAttribute('data-source-line', String(firstLine));
                    holder.setAttribute('data-source-line-end', String(lastLine));
                    mathmlHost.replaceWith(holder);
                } else {
                    math.replaceWith(holder);
                }
                holder.textContent = raw;
            });
            documentFragment.querySelectorAll('[data-flux-unregistered-math="true"]').forEach(el => {
                markRendererOwned(el, 'error-node');
            });
        } else {
            documentFragment.querySelectorAll('[data-flux-mathml-idx]').forEach(wrapper => {
                wrapper.replaceWith(...Array.from(wrapper.childNodes));
            });
        }
        tempDiv.appendChild(documentFragment);

        if (options.enableKatex !== false && mathSources.length) {
            // Filter out math sources whose placeholders never reached the DOM (e.g. unreferenced
            // footnote definitions pruned by markdown-it-footnote) BEFORE compiling with MathJax so
            // they neither consume equation numbers nor satisfy body `\eqref` links, and surface
            // ambiguous multi-match placeholders as explicit errors (W7-03).
            const placeholderCounts = new Map<string, HTMLElement[]>();
            for (const el of Array.from(tempDiv.querySelectorAll<HTMLElement>('[data-math-id]'))) {
                const mid = el.dataset.mathId;
                if (!mid) continue;
                const list = placeholderCounts.get(mid) ?? [];
                list.push(el);
                placeholderCounts.set(mid, list);
            }
            const placeholders = new Map<string, HTMLElement>();
            const activeMathSources: typeof mathSources = [];
            for (const source of mathSources) {
                const matches = placeholderCounts.get(source.id);
                if (!matches || matches.length === 0) {
                    continue;
                }
                if (matches.length > 1) {
                    for (const dup of matches) {
                        dup.classList.add('math-error');
                        markRendererOwned(dup, 'error-node');
                        dup.setAttribute('data-math-failure', 'output');
                        dup.setAttribute('data-math-first', String(source.firstLine));
                        dup.setAttribute('data-math-last', String(source.lastLine));
                    }
                    continue;
                }
                placeholders.set(source.id, matches[0]);
                activeMathSources.push(source);
            }
            const sourceById = new Map(activeMathSources.map(source => [source.id, source]));
            if (activeMathSources.length > 0) {
                try {
                    const { renderMathSources } = await import('./math-engine');
                    if (!isCurrent()) return;
                    const result = await renderMathSources(activeMathSources, mathNamespace, outputDiv, isCurrent);
                    if (!isCurrent()) return;
                    ensureMathStylesheet(result.css, true);
                    const errorById = new Map(result.errors.map(error => [error.sourceId, error]));
                    for (const item of result.items) {
                        const target = placeholders.get(item.id);
                        if (!target) continue;
                        target.innerHTML = item.html;
                        target.classList.add('flux-math');
                        separateMathLinks(target);
                        const failure = errorById.get(item.id);
                        if (failure) {
                            target.classList.add('math-error');
                            markRendererOwned(target, 'error-node');
                            target.setAttribute('data-math-failure', failure.code);
                            const failedSource = sourceById.get(item.id);
                            if (failedSource) {
                                target.setAttribute('data-math-first', String(failedSource.firstLine));
                                target.setAttribute('data-math-last', String(failedSource.lastLine));
                            }
                            if (failure.code === 'input-limit') {
                                target.classList.add('math-input-limit');
                                target.setAttribute('data-math-limit-kind', result.limitKinds?.[item.id] || 'expression');
                            }
                            if (failure.code === 'unsupported-resource') target.classList.add('math-resource-unsupported');
                        }
                    }
                    // Verify every rendered math reference link resolves to an actual surviving ID in tempDiv.
                    const survivingIds = new Set<string>();
                    tempDiv.querySelectorAll('[id]').forEach(el => { if (el.id) survivingIds.add(el.id); });
                    for (const [sourceId, target] of placeholders.entries()) {
                        if (target.classList.contains('math-error')) continue;
                        const refLinks = Array.from(target.querySelectorAll<HTMLAnchorElement>('a.math-reference-link[href^="#"], .math-reference-links a[href^="#"]'));
                        let broken = false;
                        for (const link of refLinks) {
                            let dest = '';
                            try { dest = decodeURIComponent((link.getAttribute('href') || '').slice(1)); } catch { broken = true; }
                            if (!dest || !survivingIds.has(dest)) {
                                link.removeAttribute('href');
                                broken = true;
                            }
                        }
                        if (broken) {
                            const failedSource = sourceById.get(sourceId);
                            target.textContent = failedSource?.raw ?? target.textContent ?? '';
                            target.classList.add('math-error');
                            markRendererOwned(target, 'error-node');
                            target.setAttribute('data-math-failure', 'unresolved-reference');
                            if (failedSource) {
                                target.setAttribute('data-math-first', String(failedSource.firstLine));
                                target.setAttribute('data-math-last', String(failedSource.lastLine));
                            }
                        }
                    }
                } catch {
                    if (!isCurrent()) return;
                    logToSwift('Math module/render failed');
                    for (const target of placeholders.values()) {
                        if (target) {
                            target.classList.add('math-error', 'module-load-error');
                            markRendererOwned(target, 'error-node');
                        }
                    }
                }
            } else if (!previous) {
                clearMathStyles();
            }
        } else if (!previous) {
            clearMathStyles();
        }

        const enableMermaid = options.enableMermaid !== false;
        const mermaidBlocks = enableMermaid
            ? Array.from(tempDiv.querySelectorAll('pre code.language-mermaid'))
            : [];

        mermaidBlocks.forEach((block, index) => {
            const pre = block.parentElement;
            if (pre) {
                const div = document.createElement('div');
                div.classList.add('mermaid');
                div.textContent = block.textContent || '';
                rememberDiagramSource(div, 'mermaid', div.textContent);
                // Keep internal Mermaid render identifiers out of the public `id` fragment namespace
                // so a Mermaid chart never steals a Markdown heading anchor like `#mermaid-1-0` (W20-13).
                div.dataset.mermaidRenderId = `flux-mermaid-${callId}-${index}`;
                copySourceRange(pre, div);
                pre.replaceWith(div);
            }
        });

        logToSwift(`[renderMarkdown:${callId}] UPDATING DOM innerHTML`);
        if (!isCurrent()) return;
        if (protectSelection) {
            const safe = await waitForSafeCommit(outputDiv, isCurrent);
            if (!safe || !isCurrent()) return;
        }
        // Close any Diagram Focus modal opened while waiting for selection/async renders BEFORE
        // tearing down controls or committing DOM, without restoring stale reading state (W6-08).
        closeDiagramFocus({ restoreState: false });
        hideLinkStatusBar();

        // Freeze paused Follow anchor across DOM replacement using an ownership token so a
        // superseded render's cleanup can never unfreeze the next render's commit (W13-01).
        followFile?.status();
        const commitFollowOwner = followFile;
        const commitFollowToken = commitFollowOwner?.beginCommit();
        let commitTokenActive = commitFollowToken !== undefined;
        releaseFollowCommit = () => {
            if (commitTokenActive && commitFollowOwner && commitFollowToken !== undefined) {
                commitFollowOwner.endCommit(commitFollowToken);
                commitTokenActive = false;
            }
        };

        rememberRenderedSource(outputDiv, text, windowLine, Object.keys(environment.references).length > 0);
        if (keepExistingFeedbackUntilCommit && !protectSelection) {
            pruneDiagramActions(targetFeedbackGen);
        }
        if (previous && blockCopy) { disposeSelectionCopy?.(); disposeSelectionCopy = undefined; }
        else disposeBlockCopy();
        // Retain surviving prefix diagram zoom controllers on incremental Follow appends so
        // zooming an unchanged Mermaid chart or standalone SVG is never reset by tail growth (W20-05).
        if (!previous) {
            disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
            disposeSVGZoom?.(); disposeSVGZoom = undefined;
        }
        // Preserve active match index across same-document re-renders (including overlapping calls)
        // ONLY if the user does not modify query, options, visibility, or navigation (W5-15, W14-12, W20-03).
        const sameSearchDoc = lastSearchedDocumentIdentity === documentIdentity;
        const { savedSearchIndex, savedSearchRevision } = capturePreservedSearchIndex(sameSearchDoc, documentIdentity);
        lastSearchedDocumentIdentity = documentIdentity;
        searchEngine?.clear();
        const newRestartLine = lastBlockLine(tokens);
        const restartNode = newRestartLine === undefined ? undefined : blockElement(tempDiv, newRestartLine + 1, true);
        const extractElementTypstSources = (el: Element | undefined): Array<[string, string]> | undefined => {
            if (!el) return undefined;
            const nodes: Element[] = [];
            if (el.matches('.typst-placeholder, [data-typst-id]')) nodes.push(el);
            el.querySelectorAll('.typst-placeholder, [data-typst-id]').forEach(n => nodes.push(n));
            if (nodes.length === 0) return undefined;
            return nodes.map(n => {
                const tid = n.getAttribute('data-typst-id') ?? '';
                const src = tid ? (typstSources.get(tid) ?? '') : (n.getAttribute('data-typst-source') ?? '');
                return [tid, src] as [string, string];
            });
        };
        const typstSourcesEqual = (
            a: Array<[string, string]> | undefined,
            b: Array<[string, string]> | undefined
        ): boolean => {
            if (!a && !b) return true;
            if (!a || !b || a.length !== b.length) return false;
            for (let i = 0; i < a.length; i++) {
                if (a[i][0] !== b[i][0] || a[i][1] !== b[i][1]) return false;
            }
            return true;
        };
        const stableRestartHtml = (el: Element | undefined): string | undefined => {
            if (!el) return undefined;
            const clone = el.cloneNode(true) as Element;
            if (clone.hasAttribute('data-mermaid-render-id')) {
                clone.removeAttribute('data-mermaid-render-id');
            }
            clone.querySelectorAll('[data-mermaid-render-id]').forEach(n => n.removeAttribute('data-mermaid-render-id'));
            return clone.outerHTML;
        };
        let restartHtml = stableRestartHtml(restartNode);
        let restartTypstSources = extractElementTypstSources(restartNode);
        let roots: Element[] = [outputDiv];
        let slices: ChildNode[][] = [];
        if (previous) {
            const cut = blockElement(outputDiv, previous.restart.line + 1, true);
            if (!cut) {
                releaseFollowCommit?.();
                followSnapshot = undefined;
                return window.renderMarkdown(text, options);
            }
            const cutHasError = (node: Element): boolean => {
                if (node.matches('.vega-error, .graphviz-error, .mermaid-error, .typst-error, .math-error') ||
                    !!node.querySelector('.vega-error, .graphviz-error, .mermaid-error, .typst-error, .math-error')) {
                    return true;
                }
                for (let sib = node.nextElementSibling; sib; sib = sib.nextElementSibling) {
                    if (sib.matches('.vega-error, .graphviz-error, .mermaid-error, .typst-error, .error-feedback-region')) return true;
                }
                return false;
            };
            const first = tempDiv.firstElementChild;
            const firstTypst = extractElementTypstSources(first ?? undefined);
            // Compare stable HTML (excluding per-call Mermaid render IDs, W21-05) and out-of-band
            // Typst placeholder sources (W16-01) so unchanged final fences keep their live host/zoom
            // while edited open fences still re-render.
            const keep = !!first
                && !cutHasError(cut)
                && first.getAttribute('data-source-line') === String(previous.restart.line + 1)
                && stableRestartHtml(first) === previous.restart.html
                && typstSourcesEqual(firstTypst, previous.restart.typstSources);
            const added = Array.from(tempDiv.childNodes);
            if (keep && first) {
                added.splice(0, added.indexOf(first) + 1);
                if (restartNode === first) {
                    restartHtml = previous.restart.html;
                    restartTypstSources = previous.restart.typstSources;
                }
            }
            // Remove any renderer-owned blockquote placeholder preceding `cut` so it does not dangle after replacement.
            if (!keep && cut.previousElementSibling && isRendererOwned(cut.previousElementSibling, 'blockquote-placeholder')) {
                cut.previousElementSibling.remove();
            }
            for (let node: ChildNode | null = keep ? cut.nextSibling : cut; node;) {
                const next: ChildNode | null = node.nextSibling;
                node.remove();
                node = next;
            }
            // Clear prior diff highlights and deletion markers on retained nodes before applying the
            // new update so unchanged blocks never keep stale diff marks across Follow appends (W15-08).
            clearOwnedDiffMarks(outputDiv);
            outputDiv.append(...added);
            roots = added.filter((node): node is Element => node instanceof Element);
        } else {
            slices = !batches.length && options.progressive !== false && mathSources.length === 0 && !(following && wasFollowing)
                ? progressiveSlices(Array.from(tempDiv.childNodes), following) : [Array.from(tempDiv.childNodes)];
            outputDiv.replaceChildren(...(slices[0] ?? []));
        }
        pruneDisconnectedDiffMarks(outputDiv);
        // Invalidate previous followSnapshot as soon as the DOM changes; only publish the new
        // snapshot after all asynchronous diagram/decoration passes finish for this exact generation.
        followSnapshot = undefined;
        let pendingFollowSnapshot: FollowSnapshot | undefined;
        if (following) {
            const restartOffset = newRestartLine === undefined ? -1 : previous
                ? (offset => offset < 0 ? -1 : previous!.restart.offset + offset)(lineStart(tailSource, newRestartLine - previous.restart.line))
                : lineStart(text, newRestartLine - windowLine);
            const firstMathLine = mathSources.reduce<number | undefined>((first, source) => first === undefined || source.firstLine < first ? source.firstLine : first, undefined);
            pendingFollowSnapshot = {
                text, key, prefix, headings, explicitIds,
                restart: newRestartLine !== undefined && restartHtml !== undefined && restartOffset >= 0
                    ? { line: newRestartLine, offset: restartOffset, html: restartHtml, typstSources: restartTypstSources }
                    : undefined,
                hasDefinitions: hasDefinitions(environment),
                firstMathLine,
                hasUnresolvedPrefixContext: detectUnresolvedPrefixContext(text, newRestartLine !== undefined ? newRestartLine - windowLine : undefined),
                imageSignature: imageSig,
                renderVersion: options.renderVersion,
                renderedTheme: activeTheme,
            };
        }
        renderedDocumentIdentity = documentIdentity;
        renderedViewMode = 'preview';
        if (followCapable && !followFile) {
            followFile = new FollowFile(outputDiv);
            // Apply any early Follow toggle requested before FollowFile was created.
            if (desiredQuickLookFollow !== null) {
                followFile.set(desiredQuickLookFollow);
            }
        }
        disposeMathLayout?.();
        const sourceTargets = uniqueMathTargets(outputDiv, mathSources.map(source => source.id));
        for (const source of mathSources) {
            const target = sourceTargets.get(source.id);
            if (target) rememberMathSource(target, source.raw);
        }
        disposeMathLayout = mathSources.length ? installMathLayout(outputDiv) : undefined;

        const batchCount = Math.max(batches.length, slices.length);
        if (toc && batchCount > 1) {
            const committed = new Set((slices[0] ?? []).flatMap(node => node instanceof Element
                ? [...(node.matches('h1, h2, h3, h4, h5, h6') ? [node] : []), ...Array.from(node.querySelectorAll('h1, h2, h3, h4, h5, h6'))].map(heading => heading.id) : []));
            let shown = headings.filter(heading => committed.has(heading.id));
            if (!shown.length && headings.length) shown = [following ? headings[headings.length - 1] : headings[0]];
            toc.render(buildHeadingTree(shown.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        } else if (toc) {
            toc.render(buildHeadingTree(headings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        }
        // Complete code line numbering (which records raw `<pre>` copy snapshots first) BEFORE
        // binding image listeners/recovery so `<pre class="hljs"><code><img ...>` nodes keep
        // listeners intact, while keeping `installBlockCopy` after `publishCommittedFeedbackGeneration`
        // so copy requests carry the newly committed generation (W14-07).
        if (showLineNumbers) {
            addLineNumbersToCodeBlocks(roots);
        }
        prepareRenderedImages(roots, options);
        // Commit feedback generation ONLY now that the new DOM is published.
        publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedPendingFeedbackRev);
        // Dispose any standalone diagram action error notices whose hosts were just replaced (W15-15).
        pruneDiagramActions(feedbackGeneration());
        if (previous && disposeSVGZoom) {
            disposeSVGZoom.prune();
            disposeSVGZoom.extend(roots);
        } else {
            disposeSVGZoom = installSVGZoom(outputDiv);
        }
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
        logToSwift(`[renderMarkdown:${callId}] DOM UPDATED successfully`);

        if (options.showCopyButtons === true && currentContext !== 'finder') {
            if (previous && blockCopy) blockCopy.extend(roots, feedbackGeneration());
            else blockCopy = installBlockCopy(outputDiv, feedbackGeneration());
        }

        for (let index = 1; index < batchCount; index++) {
            await nextTask();
            if (!isCurrent()) return;
            const slice = batches.length ? Array.from(renderBatch(index).childNodes) : slices[index];
            if (following) outputDiv.prepend(...slice); else outputDiv.append(...slice);
            const sliceRoots = slice.filter((node): node is Element => node instanceof Element);
            if (showLineNumbers) addLineNumbersToCodeBlocks(sliceRoots);
            prepareRenderedImages(sliceRoots, options);
            disposeSVGZoom?.extend(sliceRoots);
            blockCopy?.extend(sliceRoots);
        }
        if (batchCount > 1) {
            await (document.visibilityState === 'hidden' ? nextTask() : new Promise<void>(resolve => setTimeout(resolve, 16)));
            if (!isCurrent()) return;
            if (toc) toc.render(buildHeadingTree(headings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
            await nextTask();
            if (!isCurrent()) return;
            // Extend existing SVG zoom registration instead of tearing down active hosts (which would
            // remove an SVG currently opened in Diagram Focus from the document and export) (W8-01).
            if (disposeSVGZoom) disposeSVGZoom.extend([outputDiv]);
            else disposeSVGZoom = installSVGZoom(outputDiv);
            // Keep the single selection-copy controller installed at batch 0 so in-flight copy
            // receipts from the first batch are never cancelled when later batches finish (W10-01).
        }

        if (previous) {
            await nextTask();
            if (!isCurrent()) return;
        }

        const pendingDiffs = (options.prevContent && options.prevContent.length > 0)
            ? computeLineDiff(options.prevContent, text).map(diff => windowLine === 0 ? diff : {
                ...diff,
                oldLineNumber: diff.oldLineNumber === null ? null : diff.oldLineNumber + windowLine,
                newLineNumber: diff.newLineNumber === null ? null : diff.newLineNumber + windowLine,
            })
            : null;

        if (blockquoteCollapse) {
            if (previous) {
                blockquoteCollapse.syncIncremental(options.collapseBlockquotes === true);
            } else {
                blockquoteCollapse.setInitialState(options.collapseBlockquotes === true);
            }
        }

        // Detect RTL direction strictly from visible prose (link labels, headings, paragraphs) so
        // hidden ASCII URLs or code fences cannot flip an Arabic document to LTR (W16-11).
        const visibleProse = previous ? extractVisibleProseFromElement(outputDiv) : extractVisibleProseFromTokens(tokens);
        if (detectRtlContent(visibleProse)) {
            outputDiv.setAttribute('dir', 'rtl');
        } else if (interfaceIsRtl) {
            outputDiv.setAttribute('dir', 'ltr');
        } else {
            outputDiv.removeAttribute('dir');
        }

        const handleDiagramMounted = (el: Element) => {
            prepareSVGImages([el], options);
        };

        // Once this Quick Look preview DOM is live and interactive, protect active selections
        // against async diagram replacement even after switching from Source -> Preview (W10-02).
        const protectPostPublishSelection = options.context === 'quicklook';

        if (mermaidBlocks.length > 0) {
            await renderMermaidDiagrams(roots, outputDiv, mermaidTheme, protectPostPublishSelection, isCurrent, logToSwift, handleDiagramMounted);
            if (!isCurrent()) return;
        }
        if (previous && disposeMermaidLayout) {
            disposeMermaidLayout.sync();
        } else if (outputDiv.querySelector('.mermaid')) {
            disposeMermaidLayout = installMermaidLayout(outputDiv);
        }

        if (!isCurrent()) return;
        await renderVegaDiagrams(roots, currentTheme, isCurrent, logToSwift, outputDiv, protectPostPublishSelection, handleDiagramMounted, { signal: renderSignal });
        if (!isCurrent()) return;
        await renderGraphvizDiagrams(roots, isCurrent, logToSwift, outputDiv, protectPostPublishSelection, handleDiagramMounted);
        if (!isCurrent()) return;

        if (enableTypst) {
            await renderTypstDiagrams(roots, outputDiv, options.context || 'quicklook', protectPostPublishSelection, isCurrent, logToSwift, handleDiagramMounted, { signal: renderSignal, typstSources });
            if (!isCurrent()) return;
        }

        // Annotate block diffs AFTER diagram engines replace <pre> with final diagram containers
        // so modified Graphviz/Vega/Typst diagrams keep their diff highlight and no detached <pre>
        // lingers in diffStyledElements (W10-03).
        if (pendingDiffs) {
            diffAnimator.annotateRenderDOM(outputDiv, pendingDiffs);
        }

        // Reconcile mounted diagrams if `updateTheme()` arrived while async MathJax/Mermaid/Vega were still rendering.
        let themeReconcileFailed = false;
        while (isCurrent() && renderedDiagramThemeRev !== themeRevision) {
            const targetTheme = activeTheme;
            const reconcileThemeRev = themeRevision;
            abortActiveWork(false);
            const reconcileSignal = activeThemeAbort.signal;
            const outcome = await refreshThemeDependentDiagrams(
                outputDiv,
                targetTheme,
                () => isCurrent() && reconcileThemeRev === themeRevision,
                logToSwift,
                handleDiagramMounted,
                { protectSelection: protectPostPublishSelection, signal: reconcileSignal }
            );
            if (!isCurrent()) return;
            if (outcome === 'committed' && reconcileThemeRev === themeRevision) {
                renderedDiagramThemeRev = reconcileThemeRev;
                if (pendingFollowSnapshot) pendingFollowSnapshot.renderedTheme = targetTheme;
            } else if (outcome === 'failed') {
                // Exit deterministic failure cleanly without looping; error node blocks export (W5-03).
                renderedDiagramThemeRev = reconcileThemeRev;
                themeReconcileFailed = true;
                break;
            }
        }

        // Use focus- and selection-aware search refresh so completing a render while Diagram Focus
        // is open defers indexing until the host returns instead of dropping it from Find (W15-10).
        scheduleFocusAwareSearchRefresh(outputDiv, {
            generation: callId,
            feedbackEpoch: startFeedbackEpoch,
            themeRevision,
            protectSelection: protectPostPublishSelection,
            preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined,
            searchRevision: savedSearchRevision,
        });
        readingStatus?.render(text, options.filename, options.prevContent);
        followFile?.restoreAnchor();
        releaseFollowCommit?.();
        window.dispatchEvent(new Event('scroll'));
        // Force TOC -> ReadingStatus resync so reloading at the same section never leaves ReadingStatus on Section 1 (W10-12).
        toc?.syncActiveHeading();
        // Treat initialZoom strictly as a first-open fallback: never override manual zoom during
        // active same-document Follow updates (running or paused) (W15-17).
        finishReadingRender(
            followingAtStart ? undefined : options.readingState,
            preservedReading,
            (sameDocument || followingAtStart) ? undefined : options.initialZoom
        );
        followFile?.settle();
        if (pendingFollowSnapshot && isCurrent()) {
            pendingFollowSnapshot.hasSchemeImages = rootHasSchemeImages(outputDiv);
            followSnapshot = pendingFollowSnapshot;
        }
        if (isCurrent()) {
            const focusedHost = focusedDiagramHostForRoot(outputDiv);
            const hasThemeDiagrams = !!outputDiv.querySelector('.mermaid, .vega-diagram')
                || !!(focusedHost && (focusedHost.matches('.mermaid, .vega-diagram') || focusedHost.querySelector('.mermaid, .vega-diagram')));
            updateDiagramThemeRefreshCache(options, hasThemeDiagrams);
        }
        if (!themeReconcileFailed && renderedDiagramThemeRev === themeRevision) {
            committedThemeRevision = themeRevision;
        }
        completedRenderGeneration = callId;
        renderStatus = 'completed';
        logToSwift(`[renderMarkdown:${callId}] COMPLETE`);
    } catch (e) {
        releaseFollowCommit?.();
        if (!isCurrent()) return;
        renderStatus = 'failed';
        abortReadingRender();
        logToSwift(`[renderMarkdown:${callId}] ERROR`);
        clearAuxiliaryUIOnFailure(outputDiv);
        const labels = rendererLabels();
        outputDiv.innerHTML = `<div class="render-error"><h3>${escapeHtml(labels.renderingError)}</h3><p class="render-error-guidance">${escapeHtml(labels.renderingErrorGuidance)}</p><details class="render-error-details"><summary>${escapeHtml(labels.technicalDetails)}</summary><pre>${escapeHtml(String(e))}</pre></details></div>`;
        pruneDisconnectedDiffMarks(outputDiv);
        const errNode = outputDiv.querySelector('.render-error');
        if (errNode) markRendererOwned(errNode, 'error-node');
        publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedPendingFeedbackRev);
    } finally {
        releaseFollowCommit?.();
    }
}

window.renderMarkdown = (text, options = {}) => {
    // Preflight followAppendBase synchronously BEFORE publishing a new currentRender promise so
    // a rejected append never overwrites an accepted in-flight render (W15-06).
    const preflight = preflightFollowAppend(text, options);
    if (!preflight.accepted) {
        return Promise.resolve({ needsFullRender: true });
    }
    const nextRender = renderMarkdownImpl(preflight.text, preflight.options, preflight.preflightImageSig);
    currentRender = nextRender;
    return nextRender;
};

window.renderSource = function (text: string, theme: string, prevContent?: string, options: RenderOptions = {}): void | Promise<void> {
    const sourceDocIdentity = options.documentId || options.documentGeneration || `${options.context || ''}:${options.baseUrl || ''}/${options.filename || ''}`;
    const docFormat = options.format === 'tsv' ? 'tsv' : 'markdown';
    const sameSourceDocument = renderedDocumentIdentity !== undefined
        && renderedDocumentIdentity === sourceDocIdentity
        && renderedViewMode === 'source';
    const protectSourceSelection = options.context === 'quicklook'
        && currentContext === 'quicklook'
        && sameSourceDocument
        && docFormat !== 'tsv'
        && options.deferForSelection !== false;
    const outputDivAtStart = shellElementById('markdown-preview');
    const targetFeedbackGen = options.documentGeneration || pendingFeedbackGeneration() || feedbackGeneration();
    let capturedSourcePendingFeedbackRev = pendingFeedbackGenerationRevision();
    const normalizedTheme = (theme === 'light') ? 'default' : theme;

    const commitSourceRender = (callId: number, effectiveTheme: string): void => {
        deferredSearchRefresh = null;
        hideLinkOpenFailureNotice();
        discardStalePrintRestores();
        followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
        closeDiagramFocus({ restoreState: false });
        hideLinkStatusBar();
        const preservedReading = beginReadingRender(options.documentId, { localIdentity: sourceDocIdentity });
        disposeMathLayout?.(); disposeMathLayout = undefined;
        clearMathStyles();
        if (options.documentGeneration && options.documentGeneration !== feedbackGeneration()) {
            beginPendingFeedbackGeneration(options.documentGeneration);
            capturedSourcePendingFeedbackRev = pendingFeedbackGenerationRevision();
        }
        pruneDiagramActions(targetFeedbackGen);
        disposeBlockCopy();
        disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
        disposeSVGZoom?.(); disposeSVGZoom = undefined;
        clearDiagramThemeRefreshCache();
        const sameSearchDoc = !!sourceDocIdentity && lastSearchedDocumentIdentity === sourceDocIdentity;
        const { savedSearchIndex } = capturePreservedSearchIndex(sameSearchDoc, sourceDocIdentity);
        lastSearchedDocumentIdentity = sourceDocIdentity;
        searchEngine?.clear();
        logToSwift(`[renderSource:${callId}] START textLen=${text.length}`);

        const showLineNumbers = options.showLineNumbers !== undefined ? options.showLineNumbers : lastShowLineNumbers;
        lastShowLineNumbers = showLineNumbers;
        document.documentElement.setAttribute('data-line-numbers', showLineNumbers ? 'true' : 'false');

        activeTheme = effectiveTheme === 'dark' ? 'dark' : 'default';
        document.documentElement.setAttribute('data-theme', effectiveTheme);
        syncDocumentBaseUrl(options.baseUrl);
        const outputDiv = shellElementById('markdown-preview');
        const loadingDiv = shellElementById('loading-status');

        if (loadingDiv) loadingDiv.style.display = 'none';

        if (!outputDiv) {
            renderStatus = 'failed';
            abortReadingRender();
            logToSwift('JS Error: markdown-preview element not found');
            return;
        }

        initializeShell(options, outputDiv);
        // Clear prior Markdown renderedSource snapshot when switching to Source View or TSV (W5-21).
        clearRenderedSource(outputDiv);

        const windowLine = options.sourceLineStart ?? 0;
        const unknownLineOffset = options.sourceLineStartUnknown === true;
        document.documentElement.setAttribute('data-line-numbers-relative', unknownLineOffset ? 'true' : 'false');
        document.documentElement.dataset.documentFormat = docFormat;
        setViewModeAttribute('source');
        renderedDocumentIdentity = sourceDocIdentity;
        renderedViewMode = 'source';
        setActiveSourceSnapshot({
            text,
            theme: effectiveTheme,
            format: docFormat,
            isTruncated: options.isTruncated === true,
            sourceLineStart: windowLine,
            sourceLineStartUnknown: unknownLineOffset,
        });

        lastTsvLimited = false;
        lastTsvTruncated = false;
        if (docFormat === 'tsv') {
            document.documentElement.setAttribute('data-line-numbers', 'false');
            document.documentElement.setAttribute('data-line-numbers-relative', 'false');
            outputDiv.classList.add('source-mode');
            outputDiv.setAttribute('dir', 'ltr');
            const preview = renderTSVTable(text, options.isTruncated === true);
            lastTsvLimited = preview.result.limited;
            lastTsvTruncated = preview.result.truncated;
            outputDiv.replaceChildren();
            const notice = preview.element.querySelector('.tsv-truncated, .tsv-empty');
            if (notice) outputDiv.appendChild(notice);
            const pre = document.createElement('pre');
            pre.textContent = text;
            outputDiv.appendChild(pre);
            pruneDisconnectedDiffMarks(outputDiv);
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedSourcePendingFeedbackRev);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.reset();
            toc?.render([]);
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            readingStatus?.render(text, options.filename);
            finishReadingRender(options.readingState, preservedReading, sameSourceDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            return;
        }
        outputDiv.classList.add('source-mode');
        // Clear retained preview headings immediately on entry to Markdown source view (W15-23).
        readingStatus?.clear();
        toc?.render([]);

        try {
            const oldText = (prevContent && prevContent.length > 0) ? prevContent : '';
            const diffs = computeLineDiff(oldText, text, { sourceView: true }).map(diff => windowLine === 0 ? diff : {
                ...diff,
                oldLineNumber: diff.oldLineNumber === null ? null : diff.oldLineNumber + windowLine,
                newLineNumber: diff.newLineNumber === null ? null : diff.newLineNumber + windowLine,
            });
            outputDiv.innerHTML = diffAnimator.buildSourceHTML(diffs, effectiveTheme, unknownLineOffset);
            diffAnimator.attachSourceMarkListeners(outputDiv);
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedSourcePendingFeedbackRev);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.reset();
            updateReadingControlsLayout();
            const suppressFrontMatter = windowLine > 0 || options.windowStartsAfterByteZero === true || unknownLineOffset;
            const prefix = suppressFrontMatter ? { yaml: null, body: text, closingLine: undefined } : extractFrontMatter(text);
            const cachedSource = getSourceParser(options.enableEmoji !== false);
            let sourceTokens: ReturnType<MarkdownIt['parse']>;
            try {
                sourceTokens = cachedSource.parser.parse(prefix.body, {});
            } finally {
                // Release per-parse math sources immediately so cached outline parsers retain zero old document text (W10-06).
                cachedSource.sources.length = 0;
            }
            const offset = windowLine + (prefix.body.length === 0 && prefix.closingLine !== undefined
                ? prefix.closingLine
                : text.slice(0, text.length - prefix.body.length).split(/\r\n|\r|\n/).length - 1);
            // Index source rows by data-source-line in a single O(N) pass rather than querying the
            // entire DOM per heading (W13-14).
            const rowsBySourceLine = new Map<string, HTMLElement>();
            outputDiv.querySelectorAll<HTMLElement>('[data-source-line]').forEach(row => {
                const lineAttr = row.getAttribute('data-source-line');
                if (lineAttr && !rowsBySourceLine.has(lineAttr)) {
                    rowsBySourceLine.set(lineAttr, row);
                }
            });
            for (const token of sourceTokens) {
                if (token.type !== 'heading_open' || !token.map) continue;
                const id = token.attrGet('id');
                const slug = token.attrGet('data-heading-slug');
                const row = rowsBySourceLine.get(String(token.map[0] + offset + 1));
                if (row && id) {
                    row.id = id;
                    if (slug) row.dataset.headingSlug = slug;
                }
            }
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), options);
            finishReadingRender(options.readingState, preservedReading, sameSourceDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            logToSwift(`[Source View] Rendered ${text.length} characters`);
        } catch (e) {
            renderStatus = 'failed';
            abortReadingRender();
            logToSwift('JS Error during source rendering');
            clearAuxiliaryUIOnFailure(outputDiv);
            const labels = rendererLabels();
            outputDiv.innerHTML = `<div class="source-render-error"><h3>${escapeHtml(labels.sourceRenderingError)}</h3><p class="render-error-guidance">${escapeHtml(labels.sourceRenderingErrorGuidance)}</p><details class="render-error-details"><summary>${escapeHtml(labels.technicalDetails)}</summary><pre>${escapeHtml(String(e))}</pre></details></div>`;
            pruneDisconnectedDiffMarks(outputDiv);
            const errNode = outputDiv.querySelector('.source-render-error');
            if (errNode) markRendererOwned(errNode, 'error-node');
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined);
        }
    };

    // Initialize cancellation signal and theme revision ONCE at request entry for both immediate
    // and deferred Source renders so a waiting `prepareExport` is never aborted at commit time (W13-03).
    const callId = ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = callId;
    const startThemeRev = ++themeRevision;
    abortStaleExportWaits();
    renderStatus = 'pending';
    if (protectSourceSelection && outputDivAtStart && (documentSelection(outputDivAtStart) || copyPending(outputDivAtStart))) {
        // Defer same-file automatic Quick Look Source View refreshes before rotating copy or
        // feedback generations while the current root has an active selection or pending copy (W12-01).
        const startFeedbackEpoch = feedbackEpoch;
        const isCurrent = () => callId === renderGeneration && startFeedbackEpoch === feedbackEpoch;
        if (targetFeedbackGen && targetFeedbackGen !== feedbackGeneration()) {
            stagePendingFeedbackGeneration(targetFeedbackGen);
        }
        const deferred = (async () => {
            const safe = await waitForSafeCommit(outputDivAtStart, isCurrent);
            if (!safe || !isCurrent()) return;
            if (documentSelection(outputDivAtStart) || copyPending(outputDivAtStart)) return;
            const effectiveTheme = themeRevision !== startThemeRev ? activeTheme : normalizedTheme;
            commitSourceRender(callId, effectiveTheme);
        })();
        currentRender = deferred;
        return deferred;
    }

    currentRender = Promise.resolve();
    commitSourceRender(callId, normalizedTheme);
};

window.clearDiffMarks = function () {
    const outputDiv = shellElementById('markdown-preview');
    if (!outputDiv) return;
    // Defer diff-mark clearing while print temporarily parks the live tree in a fragment (W13-16).
    if (isPrintingActive && renderGeneration === activePrintGen && feedbackEpoch === activePrintEpoch) {
        pendingClearDiffDuringPrint = true;
        return;
    }
    const savedIndex = searchUI?.isSearchVisible() && searchEngine ? (searchEngine.getCurrentIndex() - 1) : -1;
    let removedSearchMarks = clearOwnedDiffMarks(outputDiv);
    // Also clear diff marks on a diagram host currently reparented into Diagram Focus (W21-15).
    const focusedHost = focusedDiagramHostForRoot(outputDiv);
    if (focusedHost && !outputDiv.contains(focusedHost)) {
        removedSearchMarks = clearOwnedDiffMarks(focusedHost) || removedSearchMarks;
        if (focusedHost.parentElement?.classList.contains('error-feedback-region') && isRendererOwned(focusedHost.parentElement, 'ui-wrapper')) {
            removedSearchMarks = clearOwnedDiffMarks(focusedHost.parentElement) || removedSearchMarks;
        }
    }
    if (removedSearchMarks && searchUI?.isSearchVisible()) {
        searchUI.refresh({ scroll: false, preserveIndex: savedIndex >= 0 ? savedIndex : undefined });
    }
};

window.updateTheme = function (theme: string) {
    let normalizedTheme = theme;
    if (theme === 'system') {
        normalizedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches
            ? 'dark' : 'default';
    } else if (theme === 'light') {
        normalizedTheme = 'default';
    }
    activeTheme = normalizedTheme === 'dark' ? 'dark' : 'default';
    document.documentElement.setAttribute('data-theme', normalizedTheme);
    const myThemeRev = ++themeRevision;
    abortActiveWork(false);
    const themeSignal = activeThemeAbort.signal;
    abortStaleExportWaits();
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv) {
        const gen = renderGeneration;
        const isCurrent = () => gen === renderGeneration && myThemeRev === themeRevision;
        currentThemeRefreshGen = gen;
        if (renderStatus === 'pending') {
            // Let the active render's reconciliation loop refresh newly mounted diagrams in order
            // and re-run search once at commit rather than racing a redundant Find refresh (W12-02).
            currentThemeRefresh = currentRender.then(() => {});
        } else {
            const focusedHost = focusedDiagramHostForRoot(outputDiv);
            const hasThemeDiagrams = !!outputDiv.querySelector('.mermaid, .vega-diagram')
                || !!(focusedHost && (focusedHost.matches('.mermaid, .vega-diagram') || focusedHost.querySelector('.mermaid, .vega-diagram')));
            if (!hasThemeDiagrams) {
                // Pure CSS-only theme change: keep existing text nodes, Find highlight spans,
                // active DOM selections, and pending copy receipts completely intact (W12-02),
                // while transferring any still-pending selection- or focus-deferred Find refresh
                // onto the new theme revision so it is never silently cancelled (W16-14).
                committedThemeRevision = myThemeRev;
                currentThemeRefresh = Promise.resolve();
                if (followSnapshot) followSnapshot.renderedTheme = activeTheme;
                if (deferredSearchRefresh && deferredSearchRefresh.generation === gen && deferredSearchRefresh.feedbackEpoch === feedbackEpoch) {
                    deferredSearchRefresh = { ...deferredSearchRefresh, themeRevision: myThemeRev };
                }
                if (selectionPendingSearchRefresh && selectionPendingSearchRefresh.generation === gen && selectionPendingSearchRefresh.feedbackEpoch === feedbackEpoch) {
                    const pendingRefresh = selectionPendingSearchRefresh;
                    selectionPendingSearchRefresh = null;
                    scheduleFocusAwareSearchRefresh(outputDiv, { ...pendingRefresh, themeRevision: myThemeRev });
                }
                return;
            }
            const refreshOptions = diagramThemeRefreshOptions;
            const startEpoch = feedbackEpoch;
            let savedThemeSearchIdx = searchUI?.isSearchVisible() && searchEngine
                ? (searchEngine.getCurrentIndex() - 1)
                : -1;
            let savedThemeSearchRev = searchUI?.getStateRevision() ?? 0;
            // Carry over any deferred Find index/revision from an earlier render completed while
            // Diagram Focus or selection held the refresh, and advance its themeRevision so closing
            // Focus mid-theme-refresh never drops the active match (W21-07).
            const pendingSearchForDoc =
                (deferredSearchRefresh && deferredSearchRefresh.generation === gen && deferredSearchRefresh.feedbackEpoch === startEpoch)
                    ? deferredSearchRefresh
                    : (selectionPendingSearchRefresh && selectionPendingSearchRefresh.generation === gen && selectionPendingSearchRefresh.feedbackEpoch === startEpoch)
                        ? selectionPendingSearchRefresh
                        : null;
            if (savedThemeSearchIdx < 0 && pendingSearchForDoc && pendingSearchForDoc.preserveIndex !== undefined && pendingSearchForDoc.preserveIndex >= 0) {
                if (pendingSearchForDoc.searchRevision === undefined || pendingSearchForDoc.searchRevision === savedThemeSearchRev) {
                    savedThemeSearchIdx = pendingSearchForDoc.preserveIndex;
                    if (pendingSearchForDoc.searchRevision !== undefined) {
                        savedThemeSearchRev = pendingSearchForDoc.searchRevision;
                    }
                }
            }
            if (deferredSearchRefresh && deferredSearchRefresh.generation === gen && deferredSearchRefresh.feedbackEpoch === startEpoch) {
                deferredSearchRefresh = { ...deferredSearchRefresh, themeRevision: myThemeRev };
            }
            currentThemeRefresh = refreshThemeDependentDiagrams(
                outputDiv,
                normalizedTheme,
                isCurrent,
                logToSwift,
                el => prepareSVGImages([el], refreshOptions),
                { protectSelection: currentContext === 'quicklook', signal: themeSignal }
            ).then((outcome) => {
                if (outcome === 'committed' && isCurrent()) {
                    if (!disposeMermaidLayout && outputDiv.querySelector('.mermaid svg')) {
                        disposeMermaidLayout = installMermaidLayout(outputDiv);
                    }
                    committedThemeRevision = myThemeRev;
                    if (followSnapshot) followSnapshot.renderedTheme = activeTheme;
                }
                // Run selection-sensitive Find refresh independently AFTER resolving currentThemeRefresh
                // so an unrelated text selection never blocks or times out export readiness (W15-09, W15-10).
                if (isCurrent()) {
                    scheduleFocusAwareSearchRefresh(outputDiv, {
                        generation: gen,
                        feedbackEpoch: startEpoch,
                        themeRevision: myThemeRev,
                        protectSelection: true,
                        preserveIndex: savedThemeSearchIdx >= 0 ? savedThemeSearchIdx : undefined,
                        searchRevision: savedThemeSearchRev,
                    });
                }
            });
        }
    } else {
        committedThemeRevision = myThemeRev;
        currentThemeRefresh = Promise.resolve();
        currentThemeRefreshGen = renderGeneration;
    }
};

function classifyClickScheme(href: string): string {
    if (href.startsWith('#')) return 'anchor';
    if (/^https:/i.test(href)) return 'https';
    if (/^http:/i.test(href)) return 'http';
    if (/^mailto:/i.test(href)) return 'mailto';
    if (/^file:/i.test(href)) return 'file';
    if (/^[a-z][a-z0-9+.-]*:/i.test(href)) return 'other-scheme';
    return 'relative';
}

function isMathReferenceAnchor(anchorEl: Element): boolean {
    return anchorEl.classList.contains('math-reference-link') || !!anchorEl.closest('.math-reference-links');
}

function handleAnchorClick(e: Event): void {
    const target = e.target as HTMLElement | null;
    // Never intercept renderer-owned feedback, copy, or diagram controls inside or adjacent to links.
    if (target?.closest('.error-feedback-controls, .block-copy-tools, .selection-copy-tools, .diagram-tools, .mermaid-tools')) return;
    const anchorEl = target?.closest('a');
    if (!anchorEl || anchorEl.closest('#toc-container .toc-nav')) return;
    const href = readAnchorHref(anchorEl);
    if (!href) return;

    logToSwift(`[Click] kind=${classifyClickScheme(href)}`);

    if (href.startsWith('#')) {
        e.preventDefault();
        e.stopPropagation();
        let targetId = href.substring(1);
        try { targetId = decodeURIComponent(targetId); } catch { /* keep literal */ }
        // Empty fragment `#` (e.g. `[Back to top](#)`) scrolls to top of the reading surface (W5-24).
        if (!targetId) {
            jumpToReadingTop();
            return;
        }
        const targetElement = findElementByAnchor(targetId);
        if (targetElement) {
            // Promote BOTH standalone (.math-reference-link) and compound (.math-reference-links a)
            // equation references to their complete enclosing formula (W9-25).
            const scrollTarget = isMathReferenceAnchor(anchorEl)
                ? targetElement.closest<HTMLElement>('.flux-math-source') || targetElement
                : targetElement;
            jumpToReadingTarget(scrollTarget);
        }
        return;
    }

    e.preventDefault();
    e.stopPropagation();

    const linkBridge = window.webkit?.messageHandlers.linkClicked;
    if (!linkBridge) {
        showLinkOpenFailureNotice(href);
        return;
    }
    saveReadingState();
    try {
        linkBridge.postMessage(href);
    } catch {
        logToSwift('[Click] bridge error');
        showLinkOpenFailureNotice(href);
    }
}

document.addEventListener('click', handleAnchorClick, { capture: true, passive: false });
document.addEventListener('toggle', event => {
    const preview = shellElementById('markdown-preview');
    if (event.target instanceof Element && event.target.tagName === 'DETAILS' && preview?.contains(event.target)) {
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
    }
}, true);
installLinkStatusBar();

window.setZoomLevel = function (level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    setReadingZoom(level, point);
};
window.requestZoomLevel = function (level: number, point?: ZoomPoint) {
    if (!Number.isFinite(level)) return;
    requestReadingZoom(level, point);
};

window.resetZoomAt = point => {
    if (helpOverlay?.isOpen()) {
        clearPinchSession();
        return null;
    }
    return resetZoomAt(point, isDiagramFocusOpen() ? { diagramOnly: true } : undefined);
};

window.applyPinchZoom = (base, delta, point) => {
    if (helpOverlay?.isOpen()) {
        clearPinchSession();
        return null;
    }
    return applyPinchZoom(base, delta, point, isDiagramFocusOpen() ? { diagramOnly: true } : undefined);
};
window.requestPinchZoom = (base, delta, point) => {
    if (helpOverlay?.isOpen()) {
        clearPinchSession();
        return null;
    }
    const effectiveBase = Number.isFinite(base) && base > 0 ? base : getCurrentReadingZoom();
    return requestPinchZoom(effectiveBase, delta, point, isDiagramFocusOpen() ? { diagramOnly: true } : undefined);
};

function applyZoomLevel(level: number): void {
    window.setZoomLevel(Math.max(0.5, Math.min(3.0, level)));
}

document.addEventListener('keydown', (e: KeyboardEvent) => {
    if (isCommandOrControlOnly(e) && e.key.toLowerCase() === 'f') {
        e.preventDefault();
        // Do not move focus into the aria-hidden background while a modal dialog owns keyboard focus.
        if (helpOverlay?.isOpen() || isDiagramFocusOpen()) return;
        window.showSearch();
    }
    else if (isCommandOrControlOnly(e) && e.key === '0') {
        e.preventDefault();
        if (helpOverlay?.isOpen()) return;
        if (isDiagramFocusOpen()) { stepFocusedDiagram(null); return; }
        applyZoomLevel(1.0);
    }
    else if (isCommandOrControlOnly(e, { allowShift: true }) && (e.key === '+' || e.key === '=')) {
        e.preventDefault();
        if (helpOverlay?.isOpen()) return;
        if (isDiagramFocusOpen()) { stepFocusedDiagram(0.25); return; }
        applyZoomLevel(getCurrentReadingZoom() + 0.1);
    }
    else if (isCommandOrControlOnly(e, { allowShift: true }) && (e.key === '-' || e.key === '_')) {
        e.preventDefault();
        if (helpOverlay?.isOpen()) return;
        if (isDiagramFocusOpen()) { stepFocusedDiagram(-0.25); return; }
        applyZoomLevel(getCurrentReadingZoom() - 0.1);
    }
});

let currentDefaultCopyFormat: DefaultCopyFormat = 'rich-text';
window.setDefaultCopyFormat = function (format: string) {
    currentDefaultCopyFormat = format === 'markdown' || format === 'plain-text' ? format : 'rich-text';
};

document.addEventListener('copy', (e: ClipboardEvent) => {
    const { context, documentFormat } = document.documentElement.dataset;
    const usePreference = documentFormat === 'markdown' && (context === 'app' || context === 'quicklook');
    copySelectionWithFormat(e, shellElementById('markdown-preview'), usePreference ? currentDefaultCopyFormat : 'rich-text');
});

window.setFontSize = function (px: number) {
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv && Number.isFinite(px)) {
        const clamped = Math.max(8, Math.min(48, px));
        outputDiv.style.fontSize = clamped + 'px';
    }
};

window.adjustFontSize = function (delta: number) {
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv && Number.isFinite(delta)) {
        const current = parseFloat(getComputedStyle(outputDiv).fontSize) || 16;
        const newSize = Math.max(8, Math.min(48, current + delta));
        outputDiv.style.fontSize = newSize + 'px';
    }
};

window.isSearchBlockedByOverlay = function (): boolean {
    return !!(helpOverlay?.isOpen() || isDiagramFocusOpen());
};

window.waitForSearchAvailable = function (timeoutMs = 60_000): Promise<boolean> {
    if (!window.isSearchBlockedByOverlay()) return Promise.resolve(true);
    const boundedMs = Math.max(0, Math.min(timeoutMs, 120_000));
    return new Promise<boolean>(resolve => {
        let settled = false;
        let microtaskPending = false;
        let timer: ReturnType<typeof setTimeout> | undefined;
        const finish = (available: boolean) => {
            if (settled) return;
            settled = true;
            if (timer !== undefined) clearTimeout(timer);
            document.removeEventListener('flux-overlay-changed', onOverlayChange);
            resolve(available);
        };
        const onOverlayChange = () => {
            // Recheck in a microtask so synchronous modal-to-modal handoffs (e.g. Diagram Focus -> Help)
            // do not wake Find during the transient gap between closing the old modal and opening the new one (W9-17).
            if (settled || microtaskPending || window.isSearchBlockedByOverlay()) return;
            microtaskPending = true;
            Promise.resolve().then(() => {
                microtaskPending = false;
                if (!settled && !window.isSearchBlockedByOverlay()) {
                    finish(true);
                }
            });
        };
        document.addEventListener('flux-overlay-changed', onOverlayChange);
        timer = setTimeout(() => finish(!window.isSearchBlockedByOverlay()), boundedMs);
    });
};

window.showSearch = function (): boolean {
    // Finder preview panes hide #search-container in CSS; report unavailable instead of leaving
    // a stale invisible Find session open (W21-18).
    if (currentContext === 'finder' || document.documentElement.getAttribute('data-context') === 'finder') {
        searchUI?.hide();
        return false;
    }
    // Do not move focus behind an open modal dialog (Help or Diagram Focus); return false
    // so native callers know the search handoff was deferred rather than silently consumed (H7-08).
    if (window.isSearchBlockedByOverlay()) return false;
    if (!searchEngine || !searchUI || !searchUI.isMounted()) {
        searchUI?.dispose();
        searchUI = null;
        searchEngine?.clear();
        searchEngine = new SearchEngine();
        searchUI = new SearchUI('search-container', searchEngine);
    }
    searchUI.show();
    return true;
};
window.hideSearch = function () { if (searchUI) searchUI.hide(); };
window.toggleSearch = function () {
    if (searchUI?.isSearchVisible()) {
        searchUI.hide();
        return;
    }
    window.showSearch();
};

window.showHelp = function (): boolean {
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return false; }
    }
    try {
        helpOverlay.show();
        return true;
    } catch {
        return false;
    }
};
window.hideHelp = function () { if (helpOverlay) helpOverlay.hide(); };
window.toggleHelp = function (): boolean {
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return false; }
    }
    try {
        helpOverlay.toggle();
        return true;
    } catch {
        return false;
    }
};

window.addEventListener('afterprint', () => {
    document.documentElement.style.removeProperty('--print-font-size');
});

logToSwift('rendererReady');

window.navigateDocumentPosition = function (position: DocumentPosition): boolean {
    const root = shellElementById('markdown-preview');
    if (!root) return false;
    const target = position.line !== undefined ? findSourceLineTarget(root, position.line)
        : position.anchor ? findElementByAnchor(position.anchor) : null;
    if (!target || !root.contains(target)) return false;
    revealCollapsedAncestors(target, { focus: false });
    if (typeof getComputedStyle === 'function') {
        const computed = getComputedStyle(target);
        if (computed.display === 'none' || computed.visibility === 'hidden' || computed.visibility === 'collapse') {
            return false;
        }
    }
    const hasLayout = root.getBoundingClientRect().height > 0;
    if (hasLayout && typeof target.getClientRects === 'function' && target.getClientRects().length === 0) {
        return false;
    }
    target.scrollIntoView({ behavior: 'auto', block: 'start' });
    return true;
};

const windowBridgeExports: Pick<
    Window,
    | 'stepReadingZoom'
    | 'closeDiagramFocus'
    | 'scrollReadingSurface'
    | 'diagramActionResult'
    | 'captureReadingState'
    | 'restoreReadingState'
    | 'resyncScrollPosition'
    | 'navigateReadingHistory'
    | 'updateReadingNavigation'
    | 'blockCopyResult'
    | 'setFeedbackGeneration'
> = {
    stepReadingZoom: (delta: number | null) => {
        // Enforce modal ownership in the exported Swift-facing command as well as DOM keydown (W18-04).
        if (helpOverlay?.isOpen()) return null;
        if (stepFocusedDiagram(delta)) return null;
        const level = delta === null ? 1 : Math.max(0.5, Math.min(3, getCurrentReadingZoom() + delta));
        window.requestZoomLevel(level);
        return level;
    },
    closeDiagramFocus,
    scrollReadingSurface: (x: number, y: number) => {
        // Explicit native Ctrl+wheel document scrolling must pause active Follow mode (S5-12).
        if (!isDiagramFocusOpen()) {
            followFile?.notifyUserScroll();
        }
        scrollReadingSurface(x, y);
    },
    diagramActionResult,
    captureReadingState,
    restoreReadingState,
    resyncScrollPosition,
    navigateReadingHistory: (direction: number) => {
        // Suppress background document history navigation while Help or Diagram Focus owns focus (W18-04).
        if (helpOverlay?.isOpen() || isDiagramFocusOpen()) return;
        navigateReadingHistory(direction);
    },
    updateReadingNavigation: updateNavigation,
    blockCopyResult,
    setFeedbackGeneration: (value: string, opts?: { sameDocument?: boolean }) => {
        const effectiveCurrent = pendingFeedbackGeneration() ?? feedbackGeneration();
        if (value !== effectiveCurrent) {
            const outputRoot = shellElementById('markdown-preview');
            const deferForSelection = opts?.sameDocument === true
                || (opts?.sameDocument !== false && currentContext === 'quicklook' && !!outputRoot && (documentSelection(outputRoot) || copyPending(outputRoot)));
            if (deferForSelection) {
                stagePendingFeedbackGeneration(value);
            } else {
                // Synchronously retire Follow baseline and previous rendered document identity on
                // different-document announcements so a late Follow append can never publish the
                // previous file's text under the new generation (W21-01).
                deferredSearchRefresh = null;
                selectionPendingSearchRefresh = null;
                pendingPreservedSearch = null;
                hideLinkOpenFailureNotice();
                followFile?.dispose();
                followFile = undefined;
                followSnapshot = undefined;
                renderedDocumentIdentity = undefined;
                renderedViewMode = undefined;
                lastSearchedDocumentIdentity = undefined;
                setActiveSourceSnapshot(null);
                ++feedbackEpoch;
                ++renderGeneration;
                abortActiveWork(true);
                clearDiagramThemeRefreshCache();
                renderStatus = 'invalidated';
                currentThemeRefresh = Promise.resolve();
                currentThemeRefreshGen = renderGeneration;
                abortStaleExportWaits();
                disposeBlockCopy();
                pruneDiagramActions();
                beginPendingFeedbackGeneration(value);
            }
        }
    },
};
Object.assign(window, windowBridgeExports);

if (document.body) installErrorFeedback(document.body, { requireOwned: true });
else document.addEventListener('DOMContentLoaded', () => installErrorFeedback(document.body, { requireOwned: true }), { once: true });
