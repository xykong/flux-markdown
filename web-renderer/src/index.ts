import {
    FollowFile,
    type FollowSnapshot,
    blockElement,
    copyPending,
    detectUnresolvedPrefixContext,
    documentSelection,
    hasUnaccountedFollowDomOrder,
    hasUnclosedHtmlTagInPrefix,
    lastBlockLine,
    lineStart,
    queryRoots,
    uniqueHeadingSlug,
    waitForSafeCommit,
} from './follow-file';
import { isAuthorHiddenElement } from './authored-visibility';
import { resetWorkflowStatus } from './reading-workflow-ui';
import { isCommandOrControlOnly } from './keyboard-shortcuts';
import { installSelectionCopy } from './selection-copy';
import {
    clearRenderedSource,
    copySelectionWithFormat,
    type DefaultCopyFormat,
    type RelocatedFootnoteSpan,
    rememberRenderedSource,
} from './selection-content';
import {
    eligiblePrecedingPictureSources,
    filePathToBaseHref,
    isAbsoluteLocalImageSource,
    isLocalFileURL,
    isProvablyInactivePictureSource,
    isRemoteImageSource,
    isValidSrcsetWidthDescriptor,
    parseSrcset,
    parseSrcsetDensityDescriptor,
    relativeImageSource,
    resolveImageSource,
    rewriteSrcset,
} from './image-source';
import './styles/selection-copy.css';
import { diagramActionResult, disposeAllDiagramActions, pruneDiagramActions } from './diagram-actions';
import {
    beginReadingRender,
    commitReadingSurface,
    finishReadingRender,
    abortReadingRender,
    cancelDeferredReadingRender,
    cancelPendingReadingFrames,
    captureReadingState,
    getReadingNavigationRevision,
    markCommittedViewportNavigation,
    markExplicitReadingNavigation,
    recordProgrammaticJumpScroll,
    type ReadingState,
    refreshPreCommitReadingAnchor,
    restoreLegacyScrollOffset,
    restoreReadingState,
    restoreReadingStateWithResult,
    bindReadingDocumentIdentityWithResult,
    type BindReadingDocumentIdentityResult,
    resyncScrollPosition,
    navigateReadingHistory,
    updateNavigation,
    isHistorySurfaceCommitted,
    jumpToReadingTarget,
    jumpToReadingTop,
    saveReadingState,
    resetReadingHistory,
} from './reading-state';
import { captureContainerSelectionRestore, captureRootSelectionRestore } from './selection-preserve';
import {
    activeDiagramFocusReadingState,
    closeDiagramFocus,
    diagramFocusRevision,
    focusedDiagramHostForRoot,
    isDiagramFocusOpen,
    reconcileDiagramFocusReturnState,
    READING_ZOOM_STEP_DELTA,
    stepFocusedDiagram,
    scrollReadingSurface,
    suspendDiagramFocusForPrint,
} from './diagram-focus';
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
import { installBlockCopy, blockCopyResult, recordPreSnapshot, soleCodeChild, type CopyController } from './block-copy';
import './styles/block-copy.css';
import {
    installErrorFeedback,
    beginPendingFeedbackGeneration,
    clearStagedFeedbackGeneration,
    commitFeedbackGeneration,
    createLinkFailureFeedbackControls,
    quickLookRecoveryTitle,
    isFeedbackCommitPending,
    refreshErrorFeedbackLanguage,
    registerLocalRecoveryAction,
    stagePendingFeedbackGeneration,
    feedbackGeneration,
    pendingFeedbackGeneration,
    pendingFeedbackGenerationRevision,
} from './error-feedback';
import { DiagramExportError, ExportTimeoutError, FrontMatterTruncatedExportError, waitForExportReady, prepareExport, trackSVGImageLoad, verifyCompletedZeroWidthImage } from './export-readiness';
import { readAnchorHref, sanitizeDocumentFragment } from './safe-html';
import { createTSVSourceNotice, renderTSVTable } from './tsv';
import { installMathSyntax } from './math-syntax';
import { rememberMathSource, uniqueMathTargets } from './math-source-store';
import { originalDiagramSource, rememberDiagramSource } from './diagram-source-store';
import { prepareMathPrint } from './math-print';
import { separateMathLinks } from './math-reference-links';
import { installMathLayout } from './math-layout';
import { isRendererOwned, markOwnedGitHubAlert, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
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
/**
 * R61 W-F04 & W-F05: Linear-time, pre-inline GFM task-list plugin replacing `markdown-it-task-lists`.
 * Strips `[ ]` / `[x]` / `[X]` plus its space or tab separator BEFORE inline link resolution so
 * shortcut reference definitions like `[x]: doc.md` never leak into checked task items, and tracks
 * enclosing list tokens on a stack in O(n) instead of quadratic backward scans.
 */
function fluxTaskLists(md: MarkdownIt): void {
    md.core.ruler.before('inline', 'flux-task-lists-pre', state => {
        const tokens = state.tokens;
        const listStack: typeof tokens = [];
        const markedLists = new WeakSet<object>();
        for (let i = 0; i < tokens.length; i++) {
            const tok = tokens[i];
            if (tok.type === 'bullet_list_open' || tok.type === 'ordered_list_open') {
                listStack.push(tok);
                continue;
            }
            if (tok.type === 'bullet_list_close' || tok.type === 'ordered_list_close') {
                listStack.pop();
                continue;
            }
            if (
                i >= 2
                && tok.type === 'inline'
                && tokens[i - 1].type === 'paragraph_open'
                && tokens[i - 2].type === 'list_item_open'
            ) {
                // R62 W-F05: Accept the full GFM §5.3 whitespace set ([ \t\n\v\f\r]) inside and
                // after the task-list marker in normalized input, preserving line breaks and
                // offsets while stripping the marker before inline link parsing runs.
                const match = /^\[([ \t\n\v\f\rxX])\]([ \t\n\v\f\r])/.exec(tok.content);
                if (!match) continue;
                const checked = match[1] === 'x' || match[1] === 'X';
                const consumedLines = (match[1] === '\n' || match[1] === '\r') ? 1 : 0;
                const sep = (match[2] === '\n' || match[2] === '\r') ? match[2] : ' ';
                tok.content = sep + tok.content.slice(match[0].length);
                tok.meta = Object.assign(tok.meta || {}, {
                    taskListChecked: checked,
                    ...(consumedLines > 0 ? { taskListConsumedLines: consumedLines } : {}),
                });
                const listItem = tokens[i - 2];
                const existingItemClass = listItem.attrGet('class') || '';
                if (!existingItemClass.split(/\s+/).includes('task-list-item')) {
                    listItem.attrJoin('class', 'task-list-item');
                }
                const parentList = listStack.length > 0 ? listStack[listStack.length - 1] : undefined;
                if (parentList && !markedLists.has(parentList)) {
                    markedLists.add(parentList);
                    const existingListClass = parentList.attrGet('class') || '';
                    if (!existingListClass.split(/\s+/).includes('contains-task-list')) {
                        parentList.attrJoin('class', 'contains-task-list');
                    }
                }
            }
        }
    });

    md.core.ruler.after('inline', 'flux-task-lists-post', state => {
        for (const tok of state.tokens) {
            if (tok.type !== 'inline') continue;
            const checked = (tok.meta as { taskListChecked?: boolean } | null)?.taskListChecked;
            if (typeof checked !== 'boolean') continue;
            const checkbox = new state.Token('html_inline', '', 0);
            checkbox.content = checked
                ? '<input class="task-list-item-checkbox" checked="" disabled="" type="checkbox">'
                : '<input class="task-list-item-checkbox" disabled="" type="checkbox">';
            if (!tok.children) tok.children = [];
            tok.children.unshift(checkbox);
        }
    });
}
import mark from 'markdown-it-mark';
import sub from 'markdown-it-sub';
import sup from 'markdown-it-sup';
import anchor from 'markdown-it-anchor';
import githubAlerts from 'markdown-it-github-alerts';
import definitionLists from 'markdown-it-deflist';
import abbreviations from 'markdown-it-abbr';
import insertions from 'markdown-it-ins';

import {
    buildTextRangeForOffsets,
    findSourceLineTarget,
    resolveTSVSourceLineSpan,
    type DocumentPosition,
} from './position-navigation';
import { extractHeadings, buildHeadingTree, headingSlug, headingUnicodeSlug, isShellReservedId, safeHeadingDomId, type HeadingNode } from './outline';
import { TableOfContents } from './table-of-contents';
import { ReadingStatus, extractVisibleHeadingText } from './reading-status';
import {
    ReadingControls,
    setNativeToolbarWidth,
    updateReadingControlsLayout,
    captureReadingAnchor,
    restoreReadingAnchor,
    shellElementById,
} from './reading-controls';
import { SearchEngine, setActiveFindRevealListener } from './search';
import { SearchUI } from './search-ui';
import { HelpOverlay } from './help-overlay';
import { BlockquoteCollapse, getBlockquoteManualToggleRevision, revealCollapsedAncestors } from './blockquote-collapse';
import {
    detectRtlContent,
    extractVisibleImageAltProseFromTokens,
    extractVisibleProseFromElement,
    extractVisibleProseFromTokens,
    rememberImageAltProse,
} from './rtl';
import { DiffAnimator, buildPrintableSourceHTML, clearOwnedDiffMarks, pruneDisconnectedDiffMarks, suspendStaticDiffTintForPrint } from './diff-animator';
import { computeLineDiff } from './diff-engine';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';
import { hljs, resolveLanguage, applyCodeTheme, addLineNumbersToCodeBlocks } from './code-highlight';
import { escapeHtml, extractFrontMatter, MAX_EXPORT_FRONTMATTER_YAML_CHARS, renderFrontMatterHtmlDetailed } from './frontmatter';
import { findElementByAnchor, findElementByAnchorInRoot, findElementByExactId } from './anchor-navigation';
import { hideLinkStatusBar, installLinkStatusBar } from './link-status-bar';
import {
    buildTSVSourceFragment,
    exportDocumentHTML,
    exportDocumentHTMLPackage,
    getActiveFrontMatterSnapshot,
    getActiveSourceSnapshot,
    setActiveFrontMatterSnapshot,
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
    extractCodeElementText,
    isExplicitlyHiddenDiagramSource,
    transferAuthoredDiagramAttributes,
} from './diagram-engines';
import { readingRect } from './reading-geometry';
import type { RenderLifecycleStatus, RenderOptions, RenderResult, RenderStatusSnapshot } from './render-types';

export { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';

let restoreMathPrint: (() => void) | undefined;
let restoreFrontMatterPrint: (() => void) | undefined;
let restoreSourcePrint: (() => void) | undefined;
let restoreSearchPrint: (() => void) | undefined;
let restoreDiffPrint: (() => void) | undefined;
let restoreSelectionPrint: (() => void) | undefined;
let restoreFocusPrint: (() => void) | undefined;
let restoreUiControlsPrint: (() => void) | undefined;
let isPrintingActive = false;
let pendingClearDiffDuringPrint = false;
let publishedSurfaceId = 0;
let activePrintSurfaceId = 0;
let activePrintEpoch = 0;
let disposeMathLayout: (() => void) | undefined;
let disposeSVGZoom: SVGZoomHandle | undefined;
let disposeMermaidLayout: MermaidLayoutHandle | undefined;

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

const onPrintSelectionChange = () => {
    if (isPrintingActive && !isMutatingForPrint) {
        const current = captureSelectionFingerprint();
        // Ignore asynchronous `selectionchange` events emitted by `beforeprint`'s own DOM mutations
        // (matching `postBeforePrintSelection`) while honoring genuine new user selections (W14-11, W17-08).
        if (!sameSelectionFingerprint(current, postBeforePrintSelection)) {
            userChangedSelectionDuringPrint = true;
        }
    }
};

function discardStalePrintRestores(): void {
    restoreMathPrint = undefined;
    restoreFrontMatterPrint = undefined;
    restoreSourcePrint = undefined;
    restoreSearchPrint = undefined;
    restoreDiffPrint = undefined;
    restoreUiControlsPrint = undefined;
    restoreSelectionPrint = undefined;
    restoreFocusPrint = undefined;
    isPrintingActive = false;
    isMutatingForPrint = false;
    userChangedSelectionDuringPrint = false;
    postBeforePrintSelection = null;
    pendingClearDiffDuringPrint = false;
}

function restoreActivePrintMutations(): void {
    // W29-18 & W32-03: Use the exact same ordered restoration for BOTH repeated `beforeprint`
    // and `afterprint` (restoring math, front-matter, source subtree, then UI controls & diff
    // markers/static tints, applying any queued `clearDiffMarks()`, then search/focus/selection).
    const applyPendingClear = pendingClearDiffDuringPrint
        && isPrintingActive
        && publishedSurfaceId === activePrintSurfaceId
        && feedbackEpoch === activePrintEpoch;
    restoreMathPrint?.(); restoreMathPrint = undefined;
    restoreFrontMatterPrint?.(); restoreFrontMatterPrint = undefined;
    restoreSourcePrint?.(); restoreSourcePrint = undefined;
    restoreUiControlsPrint?.(); restoreUiControlsPrint = undefined;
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
}

const onBeforePrint = () => {
    isMutatingForPrint = true;
    try {
    restoreActivePrintMutations();
    discardStalePrintRestores();

    const root = shellElementById('markdown-preview');
    if (!root) return;
    const printSurfaceId = publishedSurfaceId;
    const printEpoch = feedbackEpoch;
    isPrintingActive = true;
    userChangedSelectionDuringPrint = false;
    pendingClearDiffDuringPrint = false;
    activePrintSurfaceId = printSurfaceId;
    activePrintEpoch = printEpoch;
    const isSamePrintDoc = () =>
        publishedSurfaceId === printSurfaceId &&
        feedbackEpoch === printEpoch &&
        root.isConnected &&
        shellElementById('markdown-preview') === root;

    // Capture any active selection inside Diagram Focus BEFORE suspending Focus moves the host
    // out of `#diagram-focus` and detaches live SVG selection endpoints (W22-25).
    const focusDialogBeforePrint = document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]');
    const focusedHostBeforePrint = focusedDiagramHostForRoot(root);
    let capturedFocusSelectionRestore: (() => boolean) | null = null;
    if (focusDialogBeforePrint) {
        const focusScope = focusedHostBeforePrint && focusDialogBeforePrint.contains(focusedHostBeforePrint)
            ? focusedHostBeforePrint
            : focusDialogBeforePrint;
        capturedFocusSelectionRestore = captureContainerSelectionRestore(focusScope);
    }

    // Temporarily return any diagram currently parked in #diagram-focus back into #markdown-preview
    // so direct print events include the chart exactly once, restoring focus on afterprint (W15-11).
    const undoFocus = suspendDiagramFocusForPrint();
    if (undoFocus) {
        restoreFocusPrint = () => {
            if (!isSamePrintDoc()) return;
            undoFocus();
        };
    }

    // Capture Source View or Preview selection endpoints & direction BEFORE search cleanup /
    // prepareMathPrint() heading grouping mutates the DOM, supporting root-boundary, direct text,
    // top-level SVG, block, Markdown row, TSV `<pre>`, and Diagram Focus selections (W13-17,
    // W15-12, W16-10, W17-08, W18-09, W22-24, W22-25).
    const sourceSnap = getActiveSourceSnapshot();
    if (capturedFocusSelectionRestore) {
        const restoreFocusSel = capturedFocusSelectionRestore;
        restoreSelectionPrint = () => {
            if (!isSamePrintDoc() || userChangedSelectionDuringPrint) return;
            if (!focusDialogBeforePrint?.isConnected) return;
            restoreFocusSel();
        };
    } else {
        const willStripSearchMarks = !!searchUI?.isSearchVisible();
        const restoreRootSel = captureRootSelectionRestore(root, {
            preferDirectNodes: !willStripSearchMarks,
            tsvSource: sourceSnap?.format === 'tsv',
        });
        if (restoreRootSel) {
            restoreSelectionPrint = () => {
                if (!isSamePrintDoc() || userChangedSelectionDuringPrint) return;
                restoreRootSel();
            };
        }
    }

    // Temporarily detach ONLY renderer-owned diff deleted markers AND suspend inline
    // `.diff-static-tint` backgrounds (>40 block preview diffs) during print so author-authored
    // backgrounds and elements remain visible while edit tint never prints (W8-09, W32-07).
    const detachedDiffMarkers: Array<{ marker: Element; placeholder: Comment }> = [];
    root.querySelectorAll('.render-diff-deleted-marker').forEach(marker => {
        if (isRendererOwned(marker, 'diff-marker') && marker.parentNode) {
            const placeholder = document.createComment('flux-print-diff-marker');
            marker.before(placeholder);
            marker.remove();
            detachedDiffMarkers.push({ marker, placeholder });
        }
    });
    const restoreStaticDiffTint = suspendStaticDiffTintForPrint(root);
    restoreDiffPrint = () => {
        if (!isSamePrintDoc()) return;
        for (const { marker, placeholder } of detachedDiffMarkers) {
            if (pendingClearDiffDuringPrint) {
                placeholder.remove();
            } else if (placeholder.isConnected) {
                placeholder.replaceWith(marker);
            }
        }
        if (!pendingClearDiffDuringPrint) {
            restoreStaticDiffTint();
        }
    };

    // W31-08: Temporarily detach ONLY renderer-owned UI controls and collapsed-blockquote
    // placeholders during print so authored elements sharing class names like `.mermaid-tools`
    // remain visible in print/PDF while genuine renderer chrome stays hidden.
    const detachedUiControls: Array<{ control: Element; placeholder: Comment }> = [];
    const detachOwnedUiCandidate = (el: Element) => {
        if (!el.isConnected || !el.parentNode) return;
        if (!isRendererOwned(el, 'ui-control') && !isRendererOwned(el, 'blockquote-placeholder')) return;
        const placeholder = document.createComment('flux-print-ui-control');
        el.before(placeholder);
        el.remove();
        detachedUiControls.push({ control: el, placeholder });
    };
    root.querySelectorAll('*').forEach(detachOwnedUiCandidate);
    if (linkFailureNoticeEl && !root.contains(linkFailureNoticeEl)) {
        detachOwnedUiCandidate(linkFailureNoticeEl);
    }
    if (detachedUiControls.length > 0) {
        restoreUiControlsPrint = () => {
            if (!isSamePrintDoc()) return;
            for (let i = detachedUiControls.length - 1; i >= 0; i--) {
                const { control, placeholder } = detachedUiControls[i];
                if (placeholder.isConnected) {
                    placeholder.replaceWith(control);
                }
            }
        };
    }

    // Temporarily strip renderer-owned search highlights during print and re-apply on afterprint
    // without resetting the active match index or scrolling away. Also record the index in
    // `pendingPreservedSearch` so a same-file reload during printing keeps the active match (W28-13).
    if (searchUI?.isSearchVisible()) {
        const savedZeroBasedIndex = (searchEngine?.getCurrentIndex() ?? 0) - 1;
        if (savedZeroBasedIndex >= 0 && renderedDocumentIdentity) {
            pendingPreservedSearch = {
                documentIdentity: renderedDocumentIdentity,
                index: savedZeroBasedIndex,
                revision: searchUI.getStateRevision(),
            };
        }
        searchEngine?.clear();
        restoreSearchPrint = () => {
            if (!isSamePrintDoc()) return;
            pendingPreservedSearch = null;
            searchUI?.refresh({
                scroll: false,
                preserveIndex: savedZeroBasedIndex >= 0 ? savedZeroBasedIndex : undefined,
                revealCollapsed: false,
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

    // Expand bounded truncated preview YAML frontmatter to complete escaped YAML for PDF/print
    // and restore the preview slice on afterprint (W24-03).
    const fmSnapshotForPrint = getActiveFrontMatterSnapshot();
    if (
        fmSnapshotForPrint
        && fmSnapshotForPrint.truncated
        && fmSnapshotForPrint.generation === committedDomGeneration
        && fmSnapshotForPrint.rawYaml.length <= MAX_EXPORT_FRONTMATTER_YAML_CHARS
    ) {
        const truncatedPres = Array.from(root.querySelectorAll<HTMLElement>('pre[data-frontmatter-truncated="true"]'))
            .filter(pre => isRendererOwned(pre, 'frontmatter-truncated'));
        if (truncatedPres.length > 0) {
            const savedEntries: Array<{ pre: HTMLElement; code: HTMLElement; savedNodes: DocumentFragment; hadLineNumbers: boolean }> = [];
            for (const pre of truncatedPres) {
                const code = pre.querySelector<HTMLElement>('code.language-yaml') ?? pre.querySelector<HTMLElement>('code');
                if (!code) continue;
                const savedNodes = document.createDocumentFragment();
                while (code.firstChild) savedNodes.appendChild(code.firstChild);
                const hadLineNumbers = pre.classList.contains('line-numbers');
                code.textContent = fmSnapshotForPrint.rawYaml;
                pre.removeAttribute('data-frontmatter-truncated');
                pre.classList.remove('line-numbers');
                savedEntries.push({ pre, code, savedNodes, hadLineNumbers });
            }
            if (savedEntries.length > 0) {
                restoreFrontMatterPrint = () => {
                    if (!isSamePrintDoc()) return;
                    for (const entry of savedEntries) {
                        if (!entry.pre.isConnected || !entry.code.isConnected) continue;
                        entry.code.replaceChildren(entry.savedNodes);
                        entry.pre.setAttribute('data-frontmatter-truncated', 'true');
                        if (entry.hadLineNumbers) entry.pre.classList.add('line-numbers');
                    }
                };
            }
        }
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
};
const onAfterPrintRestore = () => {
    isMutatingForPrint = true;
    try {
        restoreActivePrintMutations();
    } finally {
        isMutatingForPrint = false;
    }
};

function logToSwift(message: string): void {
    try {
        const logger = window.webkit?.messageHandlers?.logger;
        if (logger) {
            logger.postMessage(message);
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

const DEFAULT_MATH_STAGE_TIMEOUT_MS = 15_000;
let mathStageTimeoutOverrideMs: number | null = null;
let mathEngineLoaderForTesting: (() => Promise<typeof import('./math-engine')>) | null = null;

/** Test-only override for the lazy math-engine import + render stage timeout (R56 F-01). */
export function setMathStageTimeoutForTesting(ms: number | null): void {
    mathStageTimeoutOverrideMs = (ms !== null && Number.isFinite(ms) && ms > 0) ? ms : null;
}

/** Test-only override for the dynamic `import('./math-engine')` chunk loader (R56 F-01). */
export function setMathModuleLoaderForTesting(
    loader: (() => Promise<typeof import('./math-engine')>) | null
): void {
    mathEngineLoaderForTesting = loader;
}

function makeMathNamedError(name: 'MathCancelledError' | 'MathTimeoutError', message: string): Error {
    const err = new Error(message);
    err.name = name;
    return err;
}

function raceWithMathStageDeadline<T>(
    operation: () => Promise<T>,
    isCurrent: () => boolean,
    signal: AbortSignal | undefined,
    timeoutMs: number,
    budgetMs: number
): Promise<T> {
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) {
        return Promise.reject(makeMathNamedError('MathCancelledError', 'Mathematical render superseded'));
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return Promise.reject(makeMathNamedError('MathTimeoutError', `Mathematical rendering timed out after ${Math.round(budgetMs)}ms`));
    }
    let opPromise: Promise<T>;
    try {
        opPromise = Promise.resolve(operation());
    } catch (syncErr) {
        return Promise.reject(syncErr);
    }
    opPromise.catch(() => {});

    let timer: ReturnType<typeof setTimeout> | undefined;
    let livenessPoll: ReturnType<typeof setInterval> | undefined;
    let onAbort: (() => void) | undefined;
    const cleanup = (): void => {
        if (timer !== undefined) { clearTimeout(timer); timer = undefined; }
        if (livenessPoll !== undefined) { clearInterval(livenessPoll); livenessPoll = undefined; }
        if (onAbort && signal) { signal.removeEventListener('abort', onAbort); onAbort = undefined; }
    };

    return new Promise<T>((resolve, reject) => {
        let settled = false;
        const finishResolve = (value: T): void => {
            if (settled) return;
            settled = true;
            cleanup();
            resolve(value);
        };
        const fail = (err: Error): void => {
            if (settled) return;
            settled = true;
            cleanup();
            reject(err);
        };
        onAbort = () => fail(makeMathNamedError('MathCancelledError', 'Mathematical render superseded'));
        if (signal) {
            if (signal.aborted) {
                fail(makeMathNamedError('MathCancelledError', 'Mathematical render superseded'));
                return;
            }
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(
            () => fail(makeMathNamedError('MathTimeoutError', `Mathematical rendering timed out after ${Math.round(budgetMs)}ms`)),
            timeoutMs
        );
        livenessPoll = setInterval(() => {
            if (!isStillActive()) fail(makeMathNamedError('MathCancelledError', 'Mathematical render superseded'));
        }, 25);
        opPromise.then(finishResolve, err => fail(err instanceof Error ? err : new Error(String(err))));
    });
}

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
    // W31-07: Use a quote- and comment-aware HTML tag scanner so `>` or `/>` inside attribute
    // values (e.g. `<div title="use /> here">Notes</div>`) never prematurely ends tag scanning.
    let depth = 0;
    const len = trimmed.length;
    const lowerTag = tagName.toLowerCase();
    for (let i = 0; i < len;) {
        if (trimmed[i] !== '<') {
            i++;
            continue;
        }
        if (trimmed.startsWith('<!--', i)) {
            const endComment = trimmed.indexOf('-->', i + 4);
            i = endComment >= 0 ? endComment + 3 : len;
            continue;
        }
        let j = i + 1;
        const isClosing = j < len && trimmed[j] === '/';
        if (isClosing) j++;
        const nameStart = j;
        while (j < len && /[A-Za-z0-9-]/.test(trimmed[j])) j++;
        const scannedName = trimmed.slice(nameStart, j).toLowerCase();
        if (scannedName !== lowerTag || (j < len && !/[\s/>]/.test(trimmed[j]))) {
            i++;
            continue;
        }
        let quote: '"' | "'" | null = null;
        let k = j;
        while (k < len) {
            const ch = trimmed[k];
            if (quote) {
                if (ch === quote) quote = null;
            } else if (ch === '"' || ch === "'") {
                quote = ch;
            } else if (ch === '>') {
                break;
            }
            k++;
        }
        if (k >= len) return false;
        if (isClosing) {
            depth--;
        } else {
            let tail = k - 1;
            while (tail >= j && /\s/.test(trimmed[tail])) tail--;
            const selfClosing = tail >= j && trimmed[tail] === '/';
            if (!selfClosing) depth++;
        }
        if (depth < 0) return false;
        i = k + 1;
    }
    return depth === 0;
}

interface MathMLBlockEntry {
    raw: string;
    firstLine: number;
    lastLine: number;
    isInline?: boolean;
}

/**
 * WR-11: Annotates multi-root HTML blocks with navigation-only source line mappings (`data-nav-only-source-line="true"`)
 * so jumping to any sibling line works without attributing whole multi-root source text to a single
 * sibling during Copy as Markdown. Returns `null` for unclosed wrapper fragments (e.g. `<div>\n`)
 * that wrap subsequent Markdown blocks.
 */
function annotateMultiRootHtmlBlock(html: string, startLine: number, endLine: number): string | null {
    const trimmed = html.trim();
    if (!trimmed.startsWith('<') && !/<[a-z]/i.test(trimmed)) return null;
    const len = html.length;
    const segments: Array<{
        start: number;
        end: number;
        tagOpenEnd: number;
        startLine: number;
        endLine: number;
        hasClosingOrVoid: boolean;
    }> = [];
    let currentLine = startLine;
    let i = 0;
    let depth = 0;
    let currentTopTag = '';
    let topStart = -1;
    let topOpenEnd = -1;
    let topStartLine = startLine;
    let sawLeadingNonSpaceText = false;
    let sawInterleavedText = false;

    const advanceTo = (target: number) => {
        for (let p = i; p < target; p++) {
            if (html[p] === '\n') currentLine++;
        }
        i = target;
    };

    while (i < len) {
        if (html[i] !== '<') {
            if (depth === 0 && /\S/.test(html[i])) {
                if (segments.length === 0) sawLeadingNonSpaceText = true;
                else sawInterleavedText = true;
            }
            if (html[i] === '\n') currentLine++;
            i++;
            continue;
        }
        if (html.startsWith('<!--', i)) {
            const endComment = html.indexOf('-->', i + 4);
            if (endComment < 0) return null;
            advanceTo(endComment + 3);
            continue;
        }
        let j = i + 1;
        const isClosing = j < len && html[j] === '/';
        if (isClosing) j++;
        const nameStart = j;
        while (j < len && /[A-Za-z0-9-]/.test(html[j])) j++;
        const tagName = html.slice(nameStart, j).toLowerCase();
        if (!tagName || (j < len && !/[\s/>]/.test(html[j]))) {
            if (depth === 0) sawInterleavedText = true;
            i++;
            continue;
        }
        let quote: '"' | "'" | null = null;
        let k = j;
        while (k < len) {
            const ch = html[k];
            if (quote) {
                if (ch === quote) quote = null;
            } else if (ch === '"' || ch === "'") {
                quote = ch;
            } else if (ch === '>') {
                break;
            }
            k++;
        }
        if (k >= len) return null;
        let tail = k - 1;
        while (tail >= j && /\s/.test(html[tail])) tail--;
        const selfClosing = !isClosing && tail >= j && html[tail] === '/';
        const isVoid = !isClosing && HTML_VOID_ELEMENTS.has(tagName);
        if (depth === 0) {
            if (isClosing) {
                // Closing tag without matching opener inside this block (belongs to an earlier block).
                return null;
            }
            if (selfClosing || isVoid) {
                const segStartLine = currentLine;
                const openStart = i;
                advanceTo(k + 1);
                segments.push({
                    start: openStart,
                    end: k + 1,
                    tagOpenEnd: j,
                    startLine: segStartLine,
                    endLine: currentLine,
                    hasClosingOrVoid: true,
                });
            } else {
                currentTopTag = tagName;
                topStart = i;
                topOpenEnd = j;
                topStartLine = currentLine;
                depth = 1;
                advanceTo(k + 1);
            }
        } else {
            if (tagName === currentTopTag) {
                if (isClosing) {
                    depth--;
                    advanceTo(k + 1);
                    if (depth === 0) {
                        segments.push({
                            start: topStart,
                            end: k + 1,
                            tagOpenEnd: topOpenEnd,
                            startLine: topStartLine,
                            endLine: currentLine,
                            hasClosingOrVoid: true,
                        });
                        currentTopTag = '';
                        topStart = -1;
                    }
                } else if (!selfClosing && !isVoid) {
                    depth++;
                    advanceTo(k + 1);
                } else {
                    advanceTo(k + 1);
                }
            } else {
                advanceTo(k + 1);
            }
        }
    }

    // Unclosed top-level tag (e.g. `<div>\n` wrapping subsequent Markdown blocks): do not annotate.
    if (depth !== 0 || segments.length === 0) return null;

    const cleanTopLevelSiblings = !sawLeadingNonSpaceText && !sawInterleavedText;
    if (cleanTopLevelSiblings) {
        let out = '';
        let cursor = 0;
        for (const seg of segments) {
            const insertAt = seg.tagOpenEnd;
            const sLine = Math.min(endLine, Math.max(startLine, seg.startLine));
            const eLine = Math.min(endLine, Math.max(sLine, seg.endLine));
            out += html.slice(cursor, insertAt);
            out += ` data-source-line="${sLine}" data-source-line-end="${eLine}" data-nav-only-source-line="true"`;
            cursor = insertAt;
        }
        out += html.slice(cursor);
        return out;
    }

    // Inseparable multi-root fragment with mixed text: anchor the block's full navigable range
    // onto the first surviving top-level element without exposing it to blockSource copy.
    const first = segments[0];
    return html.slice(0, first.tagOpenEnd)
        + ` data-source-line="${startLine}" data-source-line-end="${endLine}" data-nav-only-source-line="true"`
        + html.slice(first.tagOpenEnd);
}

/**
 * R45 F-05: Strips imported internal source-line attributes (`data-source-line`,
 * `data-source-line-end`, `data-nav-only-source-line`, `data-flux-src-token`) from authored raw
 * HTML tags so the current parser's token map and renderer-owned metadata remain authoritative.
 */
function stripImportedSourceLineAttrs(rawHtml: string): string {
    if (!/data-(?:source-line(?:-end)?|nav-only-source-line|flux-src-token)\b/i.test(rawHtml)) {
        return rawHtml;
    }
    const len = rawHtml.length;
    let out = '';
    let i = 0;
    while (i < len) {
        const lt = rawHtml.indexOf('<', i);
        if (lt < 0) {
            out += rawHtml.slice(i);
            break;
        }
        out += rawHtml.slice(i, lt);
        if (rawHtml.startsWith('<!--', lt)) {
            const endComment = rawHtml.indexOf('-->', lt + 4);
            const next = endComment >= 0 ? endComment + 3 : len;
            out += rawHtml.slice(lt, next);
            i = next;
            continue;
        }
        // Only rewrite opening tags `<tag ...>`.
        if (lt + 1 >= len || !/[A-Za-z]/.test(rawHtml[lt + 1])) {
            out += '<';
            i = lt + 1;
            continue;
        }
        let j = lt + 1;
        while (j < len && /[A-Za-z0-9:-]/.test(rawHtml[j])) j++;
        let tagOut = rawHtml.slice(lt, j);
        let k = j;
        let closed = false;
        while (k < len) {
            const wsStart = k;
            while (k < len && /[\s]/.test(rawHtml[k])) k++;
            const ws = rawHtml.slice(wsStart, k);
            if (k >= len) {
                tagOut += ws;
                break;
            }
            if (rawHtml[k] === '>') {
                tagOut += ws + '>';
                k++;
                closed = true;
                break;
            }
            if (rawHtml[k] === '/' && k + 1 < len && rawHtml[k + 1] === '>') {
                tagOut += ws + '/>';
                k += 2;
                closed = true;
                break;
            }
            const nameStart = k;
            while (k < len && !/[\s=/>]/.test(rawHtml[k])) k++;
            const attrName = rawHtml.slice(nameStart, k);
            if (!attrName) {
                tagOut += ws + rawHtml[k];
                k++;
                continue;
            }
            const afterName = k;
            while (k < len && /[\s]/.test(rawHtml[k])) k++;
            let valEnd = afterName;
            if (k < len && rawHtml[k] === '=') {
                k++;
                while (k < len && /[\s]/.test(rawHtml[k])) k++;
                if (k < len && (rawHtml[k] === '"' || rawHtml[k] === '\'')) {
                    const q = rawHtml[k++];
                    while (k < len && rawHtml[k] !== q) k++;
                    if (k < len) k++;
                } else {
                    while (k < len && !/[\s>]/.test(rawHtml[k])) k++;
                }
                valEnd = k;
            } else {
                k = afterName;
            }
            const lower = attrName.toLowerCase();
            if (
                lower === 'data-source-line'
                || lower === 'data-source-line-end'
                || lower === 'data-nav-only-source-line'
                || lower === 'data-flux-src-token'
            ) {
                continue;
            }
            tagOut += ws + rawHtml.slice(nameStart, valEnd);
        }
        out += closed ? tagOut : rawHtml.slice(lt);
        i = closed ? k : len;
    }
    return out;
}

const sourceWrappedRules = new WeakSet<object>();
function installSourceRuleWrappers(instance: MarkdownIt): void {
    for (const name of Object.keys(instance.renderer.rules)) {
        const original = instance.renderer.rules[name];
        if (!original || sourceWrappedRules.has(original)) continue;
        const wrapped: typeof original = (tokens, index, options, env, renderer) => {
            const rawHtml = original(tokens, index, options, env, renderer);
            const html = (name === 'html_block' || name === 'html_inline')
                ? stripImportedSourceLineAttrs(rawHtml)
                : rawHtml;
            const token = tokens[index];
            if (!token.block || !token.map || token.nesting < 0 || name === 'inline' || /^[ \t]*<[a-z][\w-]*[^>]*data-source-line=/i.test(html)) return html;
            const srcToken = (env as { sourceOwnerToken?: string } | undefined)?.sourceOwnerToken;
            const srcTokenAttr = srcToken ? ` data-flux-src-token="${escapeHtml(srcToken)}"` : '';
            if (name === 'html_block') {
                if (!isSingleRootHtmlBlock(html)) {
                    const annotated = annotateMultiRootHtmlBlock(html, token.map[0] + 1, Math.max(token.map[0] + 1, token.map[1]));
                    return annotated ?? html;
                }
                // Keep standalone `<math>` blocks free of renderer `data-source-line` attributes
                // so copied Markdown preserves exact author markup and full line ranges (W6-21).
                if (/^<math(?=[\s>])/i.test(html.trimStart())) {
                    const mathEnv = env as { mathmlBlocks?: MathMLBlockEntry[] };
                    const blocks = mathEnv.mathmlBlocks ?? (mathEnv.mathmlBlocks = []);
                    const idx = blocks.length;
                    const originalRaw = (token.meta as { rawOriginalHtmlBlock?: string } | null)?.rawOriginalHtmlBlock;
                    blocks.push({
                        raw: originalRaw ?? token.content.replace(/(?:\r\n|\r|\n)$/, ''),
                        firstLine: token.map[0] + 1,
                        lastLine: token.map[1],
                        isInline: false,
                    });
                    return `<div data-flux-mathml-idx="${idx}" data-source-line="${token.map[0] + 1}" data-source-line-end="${token.map[1]}"${srcTokenAttr}>${html}</div>`;
                }
            }
            // Preserve leading indentation (0-3 spaces on CommonMark HTML blocks) while attaching
            // exact source-line attributes and renderer-owned token to the single root element (W26-10, R45 F-05).
            return html.replace(/^([ \t]*)<([a-z][\w-]*)(?=[\s/>])/i,
                `$1<$2 data-source-line="${token.map[0] + 1}" data-source-line-end="${token.map[1]}"${srcTokenAttr}`);
        };
        sourceWrappedRules.add(wrapped);
        instance.renderer.rules[name] = wrapped;
    }
}

function extractMathMLAltText(rawMathML: string): string {
    // R45 F-08: Parse the full MathML fragment via an inert `<template>` first so quoted
    // comparison operators (`alttext="x > 0"`), named HTML entities (`&ge;`), and lookalike
    // attributes (`data-alttext="..."`) are all handled accurately by the HTML parser.
    if (typeof document !== 'undefined') {
        const tpl = document.createElement('template');
        tpl.innerHTML = rawMathML;
        const mathRoot = tpl.content.querySelector('math');
        if (mathRoot) {
            const authored = (mathRoot.getAttribute('alttext') || mathRoot.getAttribute('aria-label') || '')
                .replace(/\s+/g, ' ')
                .trim();
            if (authored) return authored;
        }
        tpl.content.querySelectorAll('annotation, annotation-xml').forEach(el => el.remove());
        const visibleText = (tpl.content.textContent || '').replace(/\s+/g, ' ').trim();
        if (visibleText) return visibleText;
    }
    const decodeEntities = (value: string): string => value
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"')
        .replace(/&#39;|&apos;/g, "'")
        .replace(/&#x([0-9a-fA-F]+);/g, (_m, hex: string) => {
            const cp = parseInt(hex, 16);
            return Number.isInteger(cp) && cp >= 0 && cp <= 0x10FFFF ? String.fromCodePoint(cp) : '';
        })
        .replace(/&#(\d+);/g, (_m, dec: string) => {
            const cp = parseInt(dec, 10);
            return Number.isInteger(cp) && cp >= 0 && cp <= 0x10FFFF ? String.fromCodePoint(cp) : '';
        })
        .replace(/&amp;/g, '&');

    let openEnd = -1;
    let quote: '"' | '\'' | null = null;
    for (let i = 0; i < rawMathML.length; i++) {
        const c = rawMathML[i];
        if (quote) {
            if (c === quote) quote = null;
        } else if (c === '"' || c === '\'') {
            quote = c;
        } else if (c === '>') {
            openEnd = i;
            break;
        }
    }
    const openTag = openEnd > 0 ? rawMathML.slice(0, openEnd + 1) : rawMathML;
    const authoredAttr = /(?:^|[\s<])(?:alttext|aria-label)\s*=\s*(?:"([^"]*)"|'([^']*)')/i.exec(openTag);
    const authoredText = authoredAttr ? decodeEntities((authoredAttr[1] ?? authoredAttr[2] ?? '')).replace(/\s+/g, ' ').trim() : '';
    if (authoredText) return authoredText;
    return decodeEntities(rawMathML.replace(/<[^>]+>/g, ' ')).replace(/\s+/g, ' ').trim();
}

function buildMd(
    enableTypst = true,
    typstSources?: Map<string, string>,
    typstTokenPrefix = 't-',
    alertTitleIds?: Map<string, { type: string; customTitle?: string }>,
    alertTokenPrefix = 'a-',
    footnoteToken?: string,
    imageAltProseIds?: Map<string, string>,
    imageAltTokenPrefix = 'ialt-',
    sourceOwnerToken?: string
): MarkdownIt {
    const instance = new MarkdownIt({
        html: true,
        breaks: false,
        linkify: true,
        typographer: true,
        highlight: function (str: string, lang: string): string {
            const resolvedLang = resolveLanguage(lang);

            // Typst math blocks — keep raw fence text in a render-local table keyed by an opaque
            // per-render placeholder ID so DOMPurify never strips arrows (`-->`) from HTML attributes
            // and raw author HTML cannot collide with genuine fenced placeholders (W15-02, W25-11).
            if (enableTypst && (lang === 'typst' || lang === 'typst-math')) {
                const rawFence = str.replace(/(?:\r\n|\r|\n)$/, '');
                if (typstSources) {
                    const tokenId = `${typstTokenPrefix}${typstSources.size + 1}`;
                    typstSources.set(tokenId, rawFence);
                    return '<div class="typst-placeholder" data-typst-lang="' + escapeHtml(lang) + '" data-typst-id="' + tokenId +
                        '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
                }
                return '<div class="typst-placeholder" data-typst-lang="' + escapeHtml(lang) + '" data-typst-source="' +
                    escapeHtml(rawFence).replace(/\n/g, '&#10;') +
                    '"><div class="typst-loading">' + rendererLabels().typstLoading + '</div></div>';
            }

            const codeClass = lang ? 'language-' + escapeHtml(lang) : '';
            if (resolvedLang) {
                try {
                    if (hljs.getLanguage(resolvedLang)) {
                        const classAttr = codeClass ? ' class="' + codeClass + '"' : '';
                        return '<pre class="hljs"><code' + classAttr + '>' +
                            hljs.highlight(str, { language: resolvedLang, ignoreIllegals: true }).value +
                            '</code></pre>';
                    }
                } catch {
                    // Fallback to unhighlighted code block if highlight.js lookup or highlight fails.
                }
            }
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
    // R61 W-F03: Capture original source line spans of every parsed footnote definition BEFORE
    // `footnote_tail` relocates or discards unreferenced definitions so containers (blockquotes,
    // lists) never reuse raw lines covering a relocated footnote definition.
    instance.core.ruler.before('footnote_tail', 'flux-record-footnote-defs', state => {
        const env = state.env as {
            relocatedFootnoteDefSpans?: RelocatedFootnoteSpan[];
        };
        const spans = env.relocatedFootnoteDefSpans ?? (env.relocatedFootnoteDefSpans = []);
        let srcLines: string[] | null = null;
        for (let i = 0; i < state.tokens.length; i++) {
            const tok = state.tokens[i];
            if (tok.type !== 'footnote_reference_open') continue;
            let minStart = Number.POSITIVE_INFINITY;
            let maxEnd = 0;
            for (let j = i + 1; j < state.tokens.length && state.tokens[j].type !== 'footnote_reference_close'; j++) {
                const child = state.tokens[j];
                if (child.map && child.map.length >= 2) {
                    if (child.map[0] < minStart) minStart = child.map[0];
                    if (child.map[1] > maxEnd) maxEnd = child.map[1];
                }
            }
            if (Number.isFinite(minStart) && maxEnd > minStart) {
                const label = tok.meta?.label !== undefined ? String(tok.meta.label) : '';
                if (label) {
                    if (!srcLines) srcLines = state.src.split(/\r\n|\r|\n/);
                    const escapedLabel = label.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                    const headerRe = new RegExp(`^[ \\t>*-]*(?:\\d+[.)][ \\t]+)?\\[\\^${escapedLabel}\\]:`);
                    if (!headerRe.test(srcLines[minStart] ?? '')) {
                        let probe = minStart - 1;
                        while (probe >= 0 && !(srcLines[probe] ?? '').replace(/^[ \t>]+/, '').trim()) probe--;
                        if (probe >= 0 && headerRe.test(srcLines[probe] ?? '')) {
                            minStart = probe;
                        }
                    }
                }
                spans.push({ start: minStart, end: maxEnd, nestedInContainer: tok.level > 0 });
            }
        }
    });
    instance.use(fluxTaskLists);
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
            headingUnicodeSlugs?: Set<string>;
            headingUnicodeSlugCounters?: Map<string, number>;
            explicitHtmlIds?: Set<string>;
            scannedExplicitIds?: Array<{ line: number; id: string }>;
            suppressedHeadingSlugs?: Map<string, string>;
        };
        const usedDomIds = env.headingDomIds ?? (env.headingDomIds = new Set<string>());
        const domIdCounters = env.headingDomIdCounters ?? (env.headingDomIdCounters = new Map<string, number>());
        const usedUnicodeSlugs = env.headingUnicodeSlugs ?? (env.headingUnicodeSlugs = new Set<string>());
        const unicodeSlugCounters = env.headingUnicodeSlugCounters ?? (env.headingUnicodeSlugCounters = new Map<string, number>());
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
        const stripAuthoredHeadingSlugAttrs = (html: string): string => {
            if (!html || !/data-heading(?:-unicode)?-slug/i.test(html)) return html;
            let cleaned = html;
            let prev = '';
            while (cleaned !== prev) {
                prev = cleaned;
                cleaned = cleaned.replace(
                    /(<[a-zA-Z][^>]*?)\s+data-heading(?:-unicode)?-slug(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?/gi,
                    '$1'
                );
            }
            return cleaned;
        };
        for (const token of state.tokens) {
            const line = token.map?.[0] ?? 0;
            if (token.type === 'html_block' && token.content) {
                token.content = stripAuthoredHeadingSlugAttrs(token.content);
                extractHtmlIds(token.content, line);
            } else if (token.type === 'inline' && Array.isArray(token.children)) {
                for (const child of token.children) {
                    if ((child.type === 'html_inline' || child.type === 'flux_mathml_inline') && child.content) {
                        child.content = stripAuthoredHeadingSlugAttrs(child.content);
                        extractHtmlIds(child.content, line);
                    }
                }
            }
        }
        for (const id of explicitIds) {
            usedDomIds.add(id);
        }
        for (let tokIdx = 0; tokIdx < state.tokens.length; tokIdx++) {
            const token = state.tokens[tokIdx];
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
            // R45 F-09: Register a unique Unicode-aware heading alias (`#café` -> `# Café`,
            // `#глава-1` -> `# Глава 1`) whenever accented or mixed-script characters were dropped
            // by the legacy slug, without changing existing DOM `id` values or overriding author IDs.
            const inlineTok = state.tokens[tokIdx + 1];
            if (inlineTok && inlineTok.type === 'inline' && Array.isArray(inlineTok.children)) {
                const headingText = inlineTok.children
                    .filter(child => ['text', 'code_inline', 'flux_math_inline'].includes(child.type))
                    .map(child => child.content)
                    .join('');
                const baseUnicode = headingUnicodeSlug(headingText);
                if (baseUnicode) {
                    // R59 W-F01: O(1) amortized counter cache per base Unicode slug so repeated
                    // headings never degenerate into O(n^2) set probing before first paint.
                    let unicodeAlias = baseUnicode;
                    if (!usedUnicodeSlugs.has(baseUnicode)) {
                        if (!unicodeSlugCounters.has(baseUnicode)) unicodeSlugCounters.set(baseUnicode, 1);
                    } else {
                        let suffix = unicodeSlugCounters.get(baseUnicode) ?? 1;
                        unicodeAlias = `${baseUnicode}-${suffix}`;
                        while (usedUnicodeSlugs.has(unicodeAlias)) {
                            suffix++;
                            unicodeAlias = `${baseUnicode}-${suffix}`;
                        }
                        unicodeSlugCounters.set(baseUnicode, suffix + 1);
                    }
                    usedUnicodeSlugs.add(unicodeAlias);
                    // R46 F-07: Always record consumed Unicode aliases (even when equal to domId/rawSlug
                    // or suppressed by explicit IDs) so incremental Follow seeds identical alias state.
                    token.meta = Object.assign(token.meta || {}, { consumedUnicodeSlug: unicodeAlias });
                    if (unicodeAlias !== domId && unicodeAlias !== rawSlug && !explicitIds.has(unicodeAlias)) {
                        token.attrSet('data-heading-unicode-slug', unicodeAlias);
                        token.meta = Object.assign(token.meta || {}, { unicodeHeadingSlug: unicodeAlias });
                    }
                }
            }
        }
    });
    instance.use(githubAlerts);
    // F-02 & F-07: Replace markdown-it-github-alerts' depth-unaware token scan with a nesting-aware
    // rule that pairs each `blockquote_open` with its exact depth-matched `blockquote_close` (so
    // nested blockquotes inside alerts never close the alert early or duplicate following paragraphs)
    // and records whether the author supplied a custom title separately from the default label.
    const DEFAULT_ALERT_ICONS: Record<string, string> = {
        note: '<svg class="octicon octicon-info mr-2" viewBox="0 0 16 16" version="1.1" width="16" height="16" aria-hidden="true"><path d="M0 8a8 8 0 1 1 16 0A8 8 0 0 1 0 8Zm8-6.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13ZM6.5 7.75A.75.75 0 0 1 7.25 7h1a.75.75 0 0 1 .75.75v2.75h.25a.75.75 0 0 1 0 1.5h-2a.75.75 0 0 1 0-1.5h.25v-2h-.25a.75.75 0 0 1-.75-.75ZM8 6a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z"></path></svg>',
        tip: '<svg class="octicon octicon-light-bulb mr-2" viewBox="0 0 16 16" version="1.1" width="16" height="16" aria-hidden="true"><path d="M8 1.5c-2.363 0-4 1.69-4 3.75 0 .984.424 1.625.984 2.304l.214.253c.223.264.47.556.673.848.284.411.537.896.621 1.49a.75.75 0 0 1-1.484.211c-.04-.282-.163-.547-.37-.847a8.456 8.456 0 0 0-.542-.68c-.084-.1-.173-.205-.268-.32C3.201 7.75 2.5 6.766 2.5 5.25 2.5 2.31 4.863 0 8 0s5.5 2.31 5.5 5.25c0 1.516-.701 2.5-1.328 3.259-.095.115-.184.22-.268.319-.207.245-.383.453-.541.681-.208.3-.33.565-.37.847a.751.751 0 0 1-1.485-.212c.084-.593.337-1.078.621-1.489.203-.292.45-.584.673-.848.075-.088.147-.173.213-.253.561-.679.985-1.32.985-2.304 0-2.06-1.637-3.75-4-3.75ZM5.75 12h4.5a.75.75 0 0 1 0 1.5h-4.5a.75.75 0 0 1 0-1.5ZM6 15.25a.75.75 0 0 1 .75-.75h2.5a.75.75 0 0 1 0 1.5h-2.5a.75.75 0 0 1-.75-.75Z"></path></svg>',
        important: '<svg class="octicon octicon-report mr-2" viewBox="0 0 16 16" version="1.1" width="16" height="16" aria-hidden="true"><path d="M0 1.75C0 .784.784 0 1.75 0h12.5C15.216 0 16 .784 16 1.75v9.5A1.75 1.75 0 0 1 14.25 13H8.06l-2.573 2.573A1.458 1.458 0 0 1 3 14.543V13H1.75A1.75 1.75 0 0 1 0 11.25Zm1.75-.25a.25.25 0 0 0-.25.25v9.5c0 .138.112.25.25.25h2a.75.75 0 0 1 .75.75v2.19l2.72-2.72a.749.749 0 0 1 .53-.22h6.5a.25.25 0 0 0 .25-.25v-9.5a.25.25 0 0 0-.25-.25Zm7 2.25v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 9a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z"></path></svg>',
        warning: '<svg class="octicon octicon-alert mr-2" viewBox="0 0 16 16" version="1.1" width="16" height="16" aria-hidden="true"><path d="M6.457 1.047c.659-1.234 2.427-1.234 3.086 0l6.082 11.378A1.75 1.75 0 0 1 14.082 15H1.918a1.75 1.75 0 0 1-1.543-2.575Zm1.763.707a.25.25 0 0 0-.44 0L1.698 13.132a.25.25 0 0 0 .22.368h12.164a.25.25 0 0 0 .22-.368Zm.53 3.996v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 11a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z"></path></svg>',
        caution: '<svg class="octicon octicon-stop mr-2" viewBox="0 0 16 16" version="1.1" width="16" height="16" aria-hidden="true"><path d="M4.47.22A.749.749 0 0 1 5 0h6c.199 0 .389.079.53.22l4.25 4.25c.141.14.22.331.22.53v6a.749.749 0 0 1-.22.53l-4.25 4.25A.749.749 0 0 1 11 16H5a.749.749 0 0 1-.53-.22L.22 11.53A.749.749 0 0 1 0 11V5c0-.199.079-.389.22-.53Zm.84 1.28L1.5 5.31v5.38l3.81 3.81h5.38l3.81-3.81V5.31L10.69 1.5ZM8 4a.75.75 0 0 1 .75.75v3.5a.75.75 0 0 1-1.5 0v-3.5A.75.75 0 0 1 8 4Zm0 8a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z"></path></svg>',
    };
    // R44 F-12: Require whitespace or end-of-line after `[!TYPE]` so Markdown links at the start
    // of a blockquote (`> [!NOTE](url)` or `> [!TIP][id]`) remain links rather than alert headings.
    const ALERT_MARKER_RE = /^\\?\[!(TIP|NOTE|IMPORTANT|WARNING|CAUTION)\](?:[ \t]+([^\n\r]*)|[ \t]*(?=\r?\n|$))/i;
    instance.core.ruler.at('github-alerts', state => {
        const tokens = state.tokens;
        for (let i = 0; i < tokens.length; i++) {
            if (tokens[i].type !== 'blockquote_open') continue;
            const open = tokens[i];
            let depth = 1;
            let endIndex = -1;
            for (let j = i + 1; j < tokens.length; j++) {
                if (tokens[j].type === 'blockquote_open') depth++;
                else if (tokens[j].type === 'blockquote_close') {
                    depth--;
                    if (depth === 0) {
                        endIndex = j;
                        break;
                    }
                }
            }
            if (endIndex < 0) continue;
            // Inspect only the alert's own first direct paragraph, never an inline inside a nested blockquote.
            if (i + 2 >= endIndex || tokens[i + 1].type !== 'paragraph_open' || tokens[i + 2].type !== 'inline') {
                continue;
            }
            const firstContent = tokens[i + 2];
            const match = firstContent.content.match(ALERT_MARKER_RE);
            if (!match) continue;
            const type = match[1].toLowerCase();
            const customTitle = (match[2] ?? '').trim() || undefined;
            const title = customTitle ?? (type.charAt(0).toUpperCase() + type.slice(1));
            const icon = DEFAULT_ALERT_ICONS[type] ?? '';
            firstContent.content = firstContent.content.slice(match[0].length).trimStart();
            open.type = 'alert_open';
            open.tag = 'div';
            open.meta = { title, customTitle, type, icon };
            const close = tokens[endIndex];
            close.type = 'alert_close';
            close.tag = 'div';
        }
    });
    // Tag generated GitHub alert title elements with a per-render opaque token so DOM RTL
    // scanning excludes only renderer-generated titles and keeps authored `.markdown-alert-title`
    // prose aligned with token-based detection across Follow appends (W28-11, F-07).
    if (alertTitleIds) {
        const origAlertOpen = instance.renderer.rules.alert_open;
        if (origAlertOpen) {
            instance.renderer.rules.alert_open = (tokens, idx, options, env, self) => {
                const html = origAlertOpen(tokens, idx, options, env, self);
                const meta = tokens[idx].meta as { type?: string; customTitle?: string } | null;
                const tokenId = `${alertTokenPrefix}${alertTitleIds.size + 1}`;
                alertTitleIds.set(tokenId, {
                    type: (meta?.type || 'note').toUpperCase(),
                    customTitle: meta?.customTitle,
                });
                return html.replace(
                    '<p class="markdown-alert-title">',
                    `<p class="markdown-alert-title" data-flux-alert-id="${tokenId}">`
                );
            };
        }
    }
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
            if (!originalSrc.trim()) {
                // R43 F-12: Leave an empty Markdown image destination (`![empty]()`) as an
                // alt-only placeholder instead of resolving against `baseUrl` into the document directory.
                token.attrs.splice(srcIndex, 1);
            } else {
                const renderEnv = env as RenderOptions;
                const isLocalOrig = isAbsoluteLocalImageSource(originalSrc) || !!relativeImageSource(originalSrc);
                if (isLocalOrig) token.attrSet('data-image-provenance', 'local');
                else if (isRemoteImageSource(originalSrc)) token.attrSet('data-image-provenance', 'remote');
                if (renderEnv.canChooseImageFolder && isLocalOrig) token.attrSet('data-choose-image-folder', 'true');
                if (isRemoteImageSource(originalSrc)) token.attrSet('referrerpolicy', 'no-referrer');
                if (relativeImageSource(originalSrc)) token.attrSet('data-original-image-source', originalSrc);
                token.attrs[srcIndex][1] = resolveImageSource(originalSrc, renderEnv);
            }
        }
        // R44 F-16: Derive visible prose contribution of Markdown image labels once (before
        // converting math/code tokens into alt text) and bind it to the mounted `<img>` via a
        // render-local opaque token so full-render token RTL detection and incremental Follow DOM
        // RTL detection agree identically even when the label contains inline HTML tags.
        if (imageAltProseIds) {
            const altProse = (token.children && token.children.length > 0)
                ? extractVisibleImageAltProseFromTokens(token.children)
                : (token.content || '');
            const altTokenId = `${imageAltTokenPrefix}${imageAltProseIds.size + 1}`;
            imageAltProseIds.set(altTokenId, altProse);
            token.attrSet('data-flux-img-alt-id', altTokenId);
        }
        // Convert inline math, inline MathML, inline code, and decoded `text_special` entities/escapes
        // inside image alt descriptions to plain text so markdown-it's `renderInlineAsText` preserves
        // `![A &lt; B](pic.png)`, `![A \$5 &amp; \#1](pic.png)`, code spans, and math (W8-07, W17-11, R43 F-08, R44 F-17).
        if (token.children && token.children.length > 0) {
            const convertAltTokensToText = (children: typeof token.children): void => {
                if (!children) return;
                for (const child of children) {
                    if (child.type === 'flux_math_inline' || child.type === 'flux_math_block') {
                        const raw = (child.meta as { raw?: string } | undefined)?.raw ?? child.content ?? '';
                        child.type = 'text';
                        child.tag = '';
                        child.content = raw;
                    } else if (child.type === 'flux_mathml_inline') {
                        const raw = (child.meta as { raw?: string } | undefined)?.raw ?? child.content ?? '';
                        child.type = 'text';
                        child.tag = '';
                        child.content = extractMathMLAltText(raw);
                    } else if (child.type === 'code_inline' || child.type === 'text_special') {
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
                const headerRe = new RegExp(`^[ \\t>*-]*(?:\\d+[.)][ \\t]+)?\\[\\^${escapedLabel}\\]:`);
                if (!headerRe.test(srcLines[minStart] ?? '')) {
                    let probe = minStart - 1;
                    while (probe >= 0 && !(srcLines[probe] ?? '').replace(/^[ \t>]+/, '').trim()) probe--;
                    if (probe >= 0 && headerRe.test(srcLines[probe] ?? '')) {
                        minStart = probe;
                    }
                }
                tok.map = [minStart, maxEnd];
            }
        }
    });

    const fnTokenAttr = footnoteToken ? ` data-flux-fn-token="${escapeHtml(footnoteToken)}"` : '';
    const originalFootnoteBlockOpen = instance.renderer.rules.footnote_block_open;
    if (originalFootnoteBlockOpen && fnTokenAttr) {
        instance.renderer.rules.footnote_block_open = (tokens, idx, options, env, self) => {
            const html = originalFootnoteBlockOpen(tokens, idx, options, env, self);
            return html
                .replace(/<hr(?=[\s>])/, `<hr${fnTokenAttr}`)
                .replace(/<section(?=[\s>])/, `<section${fnTokenAttr}`);
        };
    }
    const originalFootnoteRef = instance.renderer.rules.footnote_ref;
    if (originalFootnoteRef && fnTokenAttr) {
        instance.renderer.rules.footnote_ref = (tokens, idx, options, env, self) => {
            const html = originalFootnoteRef(tokens, idx, options, env, self);
            return html.replace(/^<sup(?=[\s>])/, `<sup${fnTokenAttr}`);
        };
    }
    const originalFootnoteAnchor = instance.renderer.rules.footnote_anchor;
    if (originalFootnoteAnchor && fnTokenAttr) {
        instance.renderer.rules.footnote_anchor = (tokens, idx, options, env, self) => {
            const html = originalFootnoteAnchor(tokens, idx, options, env, self);
            return html.replace(/<a(?=[\s>])/, `<a${fnTokenAttr}`);
        };
    }
    const originalFootnoteOpen = instance.renderer.rules.footnote_open;
    if (originalFootnoteOpen) {
        instance.renderer.rules.footnote_open = (tokens, idx, options, env, self) => {
            const html = originalFootnoteOpen(tokens, idx, options, env, self);
            const tok = tokens[idx];
            const extraAttrs: string[] = [];
            if (fnTokenAttr) {
                extraAttrs.push(`data-flux-fn-token="${escapeHtml(footnoteToken!)}"`);
            }
            if (tok.meta && tok.meta.label === undefined) {
                extraAttrs.push('data-footnote-inline="true"');
            } else {
                if (tok.meta && tok.meta.label !== undefined) {
                    extraAttrs.push(`data-footnote-label="${escapeHtml(String(tok.meta.label))}"`);
                }
                if (tok.map && tok.map.length >= 2) {
                    extraAttrs.push(`data-source-line="${tok.map[0] + 1}"`, `data-source-line-end="${tok.map[1]}"`);
                }
            }
            if (extraAttrs.length > 0) {
                return html.replace(/^<li(?=[\s>])/, `<li ${extraAttrs.join(' ')}`);
            }
            return html;
        };
    }

    const LIST_NAV_TRIM_TOKENS = new Set([
        'bullet_list_open',
        'ordered_list_open',
        'list_item_open',
        'dl_open',
        'dt_open',
        'dd_open',
    ]);
    instance.core.ruler.push('original-source-lines', state => {
        const offset = Number((state.env as { sourceLineOffset?: number }).sourceLineOffset || 0);
        const srcLines = state.src.split(/\r\n|\r|\n/);
        for (const token of state.tokens) {
            if (!token.map || token.map.length < 2) continue;
            // WR-10: Exclude trailing blank separator lines from navigable extents of list
            // containers and items while keeping parser structural `token.map` intact (and never
            // touching significant blank lines inside fenced/indented code blocks).
            if (LIST_NAV_TRIM_TOKENS.has(token.type)) {
                const start0 = token.map[0];
                let trimmedEnd0 = token.map[1];
                while (trimmedEnd0 > start0 + 1 && !(srcLines[trimmedEnd0 - 1] ?? '').trim()) {
                    trimmedEnd0--;
                }
                if (trimmedEnd0 < token.map[1]) {
                    token.meta = Object.assign({}, token.meta, { navEndLine: trimmedEnd0 + offset });
                }
            }
            if (offset !== 0) {
                token.map = [token.map[0] + offset, token.map[1] + offset];
            }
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
            if (sourceOwnerToken) {
                token.attrSet('data-flux-src-token', sourceOwnerToken);
            }
            const navEnd = (token.meta as { navEndLine?: number } | null)?.navEndLine;
            if (typeof navEnd === 'number' && Number.isInteger(navEnd) && navEnd >= startLine && navEnd < endLine) {
                token.attrSet('data-nav-line-end', String(navEnd));
            }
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
let requestedThemeMode: 'system' | 'light' | 'dark' = 'system';
let systemColorSchemeListenerInstalled = false;

function ensureSystemColorSchemeListener(): void {
    if (systemColorSchemeListenerInstalled || typeof window === 'undefined' || typeof window.matchMedia !== 'function') {
        return;
    }
    const mq = window.matchMedia('(prefers-color-scheme: dark)');
    if (!mq) return;
    const onSchemeChange = (event?: MediaQueryListEvent): void => {
        if (requestedThemeMode !== 'system') return;
        const isDark = typeof event?.matches === 'boolean'
            ? event.matches
            : (window.matchMedia?.('(prefers-color-scheme: dark)')?.matches ?? mq.matches);
        const resolved: 'dark' | 'default' = isDark ? 'dark' : 'default';
        if (resolved !== activeTheme || document.documentElement.getAttribute('data-theme') !== resolved) {
            window.updateTheme('system');
        }
    };
    if (typeof mq.addEventListener === 'function') {
        mq.addEventListener('change', onSchemeChange);
        systemColorSchemeListenerInstalled = true;
    } else if (typeof mq.addListener === 'function') {
        mq.addListener(onSchemeChange);
        systemColorSchemeListenerInstalled = true;
    }
}
ensureSystemColorSchemeListener();
let currentThemeRefresh: Promise<void> = Promise.resolve();
let currentThemeRefreshGen = 0;
let currentThemeRefreshOwnerRender: Promise<RenderResult> | null = null;
let diagramThemeRefreshOptions: DiagramThemeRefreshOptions = {};
let activeRenderAbort = new AbortController();
let activeThemeAbort = new AbortController();
let renderStatus: RenderLifecycleStatus = 'idle';
let renderStatusDocumentGeneration: string | undefined = undefined;
let renderStatusRenderVersion: number | undefined = undefined;
let committedDomGeneration = 0;
let pendingProgressiveDirection: 'none' | 'append' | 'prepend' = 'none';
let pendingProgressiveSpansByBatch: Array<Array<[number, number]>> = [];
let pendingProgressiveNextBatch = 0;
interface PendingProgressiveAnchorEntry {
    id: string;
    slug?: string;
    unicodeSlug?: string;
}
interface PendingProgressiveAnchorClick {
    targetId: string;
    isMathRef: boolean;
    fromFocusDialog: boolean;
    focusReturnState?: ReadingState;
    fromToc?: boolean;
    onTocResolved?: (target: HTMLElement) => void;
    generation: number;
    documentIdentity?: string;
    navRevision: number;
}
let pendingProgressiveAnchors: PendingProgressiveAnchorEntry[] = [];
let pendingProgressiveAnchorClick: PendingProgressiveAnchorClick | null = null;
let lastRevealedProgressiveAnchorTarget: {
    target: Element;
    generation: number;
    navRevision: number;
    manualCollapseRevision: number;
} | null = null;

function clearProgressiveAnchorState(): void {
    pendingProgressiveAnchors = [];
    pendingProgressiveAnchorClick = null;
    lastRevealedProgressiveAnchorTarget = null;
}

function recordEarlyJumpRevealTarget(target: Element): void {
    // W30-03 & R44 F-06: Preserve any successful early jump (direct bridge jumps, immediate
    // anchor/TOC clicks, deferred progressive clicks, and explicit Find activations) made before
    // initial blockquote collapse runs for the currently published generation, while respecting
    // any later user navigation or manual blockquote collapse toggle.
    if (renderStatus !== 'pending' || committedDomGeneration !== renderGeneration || renderGeneration <= 0) {
        return;
    }
    lastRevealedProgressiveAnchorTarget = {
        target,
        generation: renderGeneration,
        navRevision: getReadingNavigationRevision(),
        manualCollapseRevision: getBlockquoteManualToggleRevision(),
    };
}
setActiveFindRevealListener(target => recordEarlyJumpRevealTarget(target));

/**
 * Resolves an anchor target consistently with the full parsed heading/explicit-ID inventory for the
 * current generation while progressive slices are still mounting (W27-03, W29-06). Defers any
 * provisional match that a not-yet-mounted exact slug/ID target can supersede so neither link clicks
 * nor native `navigateDocumentPosition` jump to the wrong heading, indexing mounted IDs in a single
 * O(N) pass rather than scanning the DOM per pending anchor.
 */
function resolveAnchorForCurrentGeneration(anchorId: string): { element: HTMLElement | null; deferred: boolean } {
    const root = shellElementById('markdown-preview');
    if (!root || !anchorId) return { element: null, deferred: false };
    if (pendingProgressiveDirection === 'none') {
        return { element: findElementByAnchorInRoot(anchorId, root), deferred: false };
    }
    const mountedAnchors = Array.from(root.querySelectorAll<HTMLElement>('[id], [data-heading-slug], [data-heading-unicode-slug]'));
    const mountedIdCounts = new Map<string, number>();
    let mountedSlugEl: HTMLElement | null = null;
    let mountedIdEl: HTMLElement | null = null;
    let mountedUnicodeEl: HTMLElement | null = null;
    const normalizedAnchorId = anchorId.normalize('NFC');
    for (const el of mountedAnchors) {
        const id = el.getAttribute('id');
        if (id) {
            mountedIdCounts.set(id, (mountedIdCounts.get(id) ?? 0) + 1);
            if (!mountedIdEl && id === anchorId) mountedIdEl = el;
        }
        if (!mountedSlugEl && el.getAttribute('data-heading-slug') === anchorId) {
            mountedSlugEl = el;
        }
        const uSlug = el.getAttribute('data-heading-unicode-slug');
        if (!mountedUnicodeEl && uSlug !== null && (uSlug === anchorId || uSlug.normalize('NFC') === normalizedAnchorId)) {
            mountedUnicodeEl = el;
        }
    }

    let hasUnmountedSlugMatch = false;
    let hasUnmountedIdMatch = false;
    let hasUnmountedUnicodeMatch = false;
    const matchedIdSeenCounts = new Map<string, number>();
    for (const entry of pendingProgressiveAnchors) {
        const matchesSlug = entry.slug === anchorId;
        const matchesId = entry.id === anchorId;
        const matchesUnicode = !!entry.unicodeSlug && (entry.unicodeSlug === anchorId || entry.unicodeSlug.normalize('NFC') === normalizedAnchorId);
        if (!matchesSlug && !matchesId && !matchesUnicode) continue;
        if (entry.id) {
            const seenCount = (matchedIdSeenCounts.get(entry.id) ?? 0) + 1;
            matchedIdSeenCounts.set(entry.id, seenCount);
            if (seenCount <= (mountedIdCounts.get(entry.id) ?? 0)) continue;
        }
        if (matchesSlug) hasUnmountedSlugMatch = true;
        if (matchesId) hasUnmountedIdMatch = true;
        if (matchesUnicode) hasUnmountedUnicodeMatch = true;
        if (hasUnmountedSlugMatch && hasUnmountedIdMatch && hasUnmountedUnicodeMatch) break;
    }

    if (mountedSlugEl) {
        if (pendingProgressiveDirection === 'prepend' && hasUnmountedSlugMatch) {
            return { element: null, deferred: true };
        }
        return { element: mountedSlugEl, deferred: false };
    }
    if (hasUnmountedSlugMatch) {
        return { element: null, deferred: true };
    }
    if (mountedIdEl) {
        if (pendingProgressiveDirection === 'prepend' && hasUnmountedIdMatch) {
            return { element: null, deferred: true };
        }
        return { element: mountedIdEl, deferred: false };
    }
    if (hasUnmountedIdMatch) {
        return { element: null, deferred: true };
    }
    if (mountedUnicodeEl) {
        if (pendingProgressiveDirection === 'prepend' && hasUnmountedUnicodeMatch) {
            return { element: null, deferred: true };
        }
        return { element: mountedUnicodeEl, deferred: false };
    }
    // No exact mounted match yet while progressive slices are pending: defer fuzzy matching and
    // unmounted targets until subsequent slices mount.
    return { element: null, deferred: true };
}

function findMountedHeadingByExactId(root: HTMLElement, targetId: string): HTMLElement | null {
    if (!targetId) return null;
    const escaped = typeof CSS !== 'undefined' && typeof CSS.escape === 'function' ? CSS.escape(targetId) : targetId;
    try {
        const heading = root.querySelector<HTMLElement>(
            `h1#${escaped}, h2#${escaped}, h3#${escaped}, h4#${escaped}, h5#${escaped}, h6#${escaped}`
        );
        if (heading) return heading;
    } catch { /* fallback below */ }
    for (const h of Array.from(root.querySelectorAll<HTMLElement>('h1[id], h2[id], h3[id], h4[id], h5[id], h6[id]'))) {
        if (h.id === targetId) return h;
    }
    return null;
}

function navigateTocTarget(targetId: string, finishJump: (target: HTMLElement) => void): void {
    const root = shellElementById('markdown-preview');
    if (!root || !targetId) return;
    const exactHeading = findMountedHeadingByExactId(root, targetId);
    if (exactHeading) {
        pendingProgressiveAnchorClick = null;
        finishJump(exactHeading);
        recordEarlyJumpRevealTarget(exactHeading);
        return;
    }
    // While progressive slices are still mounting, defer provisional TOC clicks until their exact
    // heading mounts rather than falling back to tolerant fuzzy matching (W28-10).
    if (pendingProgressiveDirection !== 'none') {
        pendingProgressiveAnchorClick = {
            targetId,
            isMathRef: false,
            fromFocusDialog: false,
            fromToc: true,
            onTocResolved: finishJump,
            generation: renderGeneration,
            documentIdentity: renderedDocumentIdentity,
            navRevision: getReadingNavigationRevision(),
        };
        return;
    }
    pendingProgressiveAnchorClick = null;
    const resolved = findElementByExactId(targetId);
    const target = (resolved && root.contains(resolved) ? resolved : null) ?? findElementByAnchorInRoot(targetId, root);
    if (target) {
        finishJump(target);
        recordEarlyJumpRevealTarget(target);
    }
}

function flushPendingProgressiveAnchorClick(): void {
    const req = pendingProgressiveAnchorClick;
    if (!req) return;
    if (
        req.generation !== renderGeneration
        || req.documentIdentity !== renderedDocumentIdentity
        || req.navRevision !== getReadingNavigationRevision()
    ) {
        pendingProgressiveAnchorClick = null;
        return;
    }
    const root = shellElementById('markdown-preview');
    if (req.fromToc) {
        if (!root) {
            pendingProgressiveAnchorClick = null;
            return;
        }
        const exactHeading = findMountedHeadingByExactId(root, req.targetId);
        if (exactHeading) {
            pendingProgressiveAnchorClick = null;
            req.onTocResolved?.(exactHeading);
            recordEarlyJumpRevealTarget(exactHeading);
            return;
        }
        if (pendingProgressiveDirection !== 'none') return;
        pendingProgressiveAnchorClick = null;
        const resolved = findElementByExactId(req.targetId);
        const fallback = (resolved && root.contains(resolved) ? resolved : null) ?? findElementByAnchorInRoot(req.targetId, root);
        if (fallback) {
            req.onTocResolved?.(fallback);
            recordEarlyJumpRevealTarget(fallback);
        }
        return;
    }
    const { element, deferred } = resolveAnchorForCurrentGeneration(req.targetId);
    if (deferred) return;
    pendingProgressiveAnchorClick = null;
    if (!element || !root?.contains(element)) {
        showMissingSectionNotice(req.targetId);
        return;
    }
    const scrollTarget = req.isMathRef
        ? element.closest<HTMLElement>('.flux-math-source') || element
        : element;
    if (req.fromFocusDialog) closeDiagramFocus({ restoreState: false });
    if (jumpToReadingTarget(scrollTarget, req.focusReturnState)) {
        recordEarlyJumpRevealTarget(scrollTarget);
    } else if (isHistorySurfaceCommitted() && scrollTarget.isConnected) {
        showMissingSectionNotice(req.targetId, 'hidden');
    }
}
let defaultCopyFormatRevision = 0;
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

function followKey(options: RenderOptions, resolvedContext?: 'quicklook' | 'app' | 'finder'): string {
    const config: RenderOptions = { ...options };
    config.context = resolvedContext ?? options.context ?? currentContext ?? 'app';
    delete config.renderVersion;
    delete config.prevContent;
    delete config.imageData;
    delete config.imageAssets;
    delete config.imageAliases;
    delete config.followAppendBase;
    delete config.followAutomaticUpdate;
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
    const cut = blockElement(root, restart.line + 1, true);
    if (!cut || hasUnaccountedFollowDomOrder(cut, restart.line + 1)) return undefined;
    return { ...snapshot, restart };
}

function hasDefinitions(environment: { references: Record<string, unknown>; abbreviations?: Record<string, string>; footnotes?: unknown }): boolean {
    return !!environment.footnotes || Object.keys(environment.references).length > 0 ||
        Object.keys(environment.abbreviations ?? {}).length > 0;
}

/** Returns the first direct child element via O(1) child/sibling pointers without instantiating a live HTMLCollection. */
function firstElementChildFast(parent: ParentNode): Element | null {
    for (let node = parent.firstChild; node; node = node.nextSibling) {
        if (node.nodeType === 1) return node as Element;
    }
    return null;
}

/** Collects direct child nodes via O(1) sibling pointers without instantiating a live NodeList. */
function childNodesArray(parent: ParentNode): ChildNode[] {
    const out: ChildNode[] = [];
    for (let node = parent.firstChild; node; node = node.nextSibling) {
        out.push(node);
    }
    return out;
}

/** Inserts a potentially large node list via a single DocumentFragment to avoid JS argument limits (W22-03). */
function insertNodesViaFragment(parent: ParentNode, nodes: readonly Node[], mode: 'append' | 'prepend' | 'replace'): void {
    const fragment = document.createDocumentFragment();
    for (let i = 0; i < nodes.length; i++) {
        fragment.appendChild(nodes[i]);
    }
    if (mode === 'replace') {
        parent.replaceChildren(fragment);
    } else if (mode === 'prepend') {
        parent.prepend(fragment);
    } else {
        parent.append(fragment);
    }
}

function progressiveSlices(
    nodes: ChildNode[],
    fromEnd: boolean,
    firstChars = 24_000,
    sliceChars = 96_000,
    firstMaxNodes = 1_500,
    sliceMaxNodes = 4_000
): ChildNode[][] {
    if (nodes.length === 0) return [[]];
    const slices: ChildNode[][] = [];
    let current: ChildNode[] = [];
    let size = 0;
    for (const node of fromEnd ? [...nodes].reverse() : nodes) {
        current.push(node);
        size += node.textContent?.length ?? 0;
        const charLimit = slices.length ? sliceChars : firstChars;
        const nodeLimit = slices.length ? sliceMaxNodes : firstMaxNodes;
        if (node instanceof Element && (size >= charLimit || current.length >= nodeLimit)) {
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

// W34-03: Scope early Quick Look Follow requests to the active document epoch and consume them
// once mounted so an earlier file's Follow toggle never leaks into a later document after a
// different-document announcement or direct identity switch.
let pendingQuickLookFollow: { enabled: boolean; feedbackEpoch: number } | null = null;
function isQuickLookFollowExplicitlyDisabled(epoch = feedbackEpoch): boolean {
    return (pendingQuickLookFollow !== null && pendingQuickLookFollow.feedbackEpoch === epoch && pendingQuickLookFollow.enabled === false)
        || (followFile != null && !followFile.status().active);
}
Object.assign(window, {
    setQuickLookFollow: (enabled: boolean) => {
        readingStatus?.waiting(false);
        if (followFile) {
            pendingQuickLookFollow = null;
            followFile.set(enabled);
        } else {
            pendingQuickLookFollow = { enabled, feedbackEpoch };
        }
    },
    quickLookFollowWaiting: (on: boolean) => readingStatus?.waiting(on),
    quickLookFollowStatus: () => {
        if (followFile) return followFile.status();
        const root = shellElementById('markdown-preview');
        const selected = !!root && documentSelection(root);
        const copying = !!root && copyPending(root);
        const active = pendingQuickLookFollow !== null
            && pendingQuickLookFollow.feedbackEpoch === feedbackEpoch
            && pendingQuickLookFollow.enabled === true;
        return { active, paused: false, selected, copying };
    },
});

interface PublishedSurfaceState {
    renderStatus: RenderLifecycleStatus;
    renderGeneration: number;
    completedGeneration: number;
    committedDomGeneration: number;
    documentGeneration?: string;
    renderVersion?: number;
    committedTheme: 'dark' | 'default';
    diagramRefreshOptions: DiagramThemeRefreshOptions;
    pendingDeferredSearch: DeferredSearchRefresh | null;
    pendingSelectionSearch: DeferredSearchRefresh | null;
}

interface PendingDeferredRender {
    callId: number;
    targetFeedbackGen: string;
    previousSurface: PublishedSurfaceState;
    cancelled: boolean;
    committed: boolean;
    abortWait: AbortController;
    restoreReading: boolean;
    /** False while waiting on selection without having aborted a still-running published render A (W26-02). */
    supersededLiveRender?: boolean;
    expectedLiveGen?: number;
    /** R44 F-05: Generation, theme revision, and abort signals assigned when this deferred render promotes. */
    promotedGeneration?: number;
    promotedThemeRev?: number;
    promotedRenderSignal?: AbortSignal;
    promotedExportSignal?: AbortSignal;
    onPromoted?: Array<() => void>;
    previousActiveRender?: Promise<RenderResult>;
    renderPromise?: Promise<RenderResult>;
}

let activePendingDeferredRender: PendingDeferredRender | null = null;
let nextRenderPrepSeq = 0;
let lastCommittedTheme: 'dark' | 'default' = 'default';
let lastCommittedFeedbackGeneration = '';
let currentRender: Promise<RenderResult> = Promise.resolve();
let activeExportAbort = new AbortController();
let lastSearchedDocumentIdentity: string | undefined;

function capturePublishedSurfaceBeforePreCommit(): PublishedSurfaceState {
    // Carry the last fully published surface through chains of superseding pre-commit deferred
    // renders that already superseded the live generation (W25-04), while taking a fresh snapshot
    // when the predecessor left the live generation running (`supersededLiveRender === false`)
    // because that live generation may have settled in the meantime (W31-01).
    if (
        activePendingDeferredRender
        && !activePendingDeferredRender.committed
        && activePendingDeferredRender.supersededLiveRender !== false
    ) {
        return activePendingDeferredRender.previousSurface;
    }
    return {
        renderStatus,
        renderGeneration,
        completedGeneration: completedRenderGeneration,
        committedDomGeneration,
        documentGeneration: renderStatusDocumentGeneration,
        renderVersion: renderStatusRenderVersion,
        committedTheme: lastCommittedTheme,
        diagramRefreshOptions: { ...diagramThemeRefreshOptions },
        pendingDeferredSearch: deferredSearchRefresh ? { ...deferredSearchRefresh } : null,
        pendingSelectionSearch: selectionPendingSearchRefresh ? { ...selectionPendingSearchRefresh } : null,
    };
}

function restorePublishedSurface(
    previousSurface: PublishedSurfaceState,
    targetFeedbackGen: string,
    opts: { restoreReading: boolean }
): void {
    clearStagedFeedbackGeneration(targetFeedbackGen || undefined);
    if (opts.restoreReading) {
        cancelDeferredReadingRender();
    }
    ++renderGeneration;
    abortActiveWork(true);
    // Invalidate any in-flight export wait tied to the cancelled/rolled-back generation
    // immediately instead of letting it hang on an abandoned render promise until timeout (W28-06).
    abortStaleExportWaits();
    diagramThemeRefreshOptions = { ...previousSurface.diagramRefreshOptions };
    const restoredGen = renderGeneration;
    const outputDiv = shellElementById('markdown-preview');

    if (
        previousSurface.renderStatus === 'completed'
        && previousSurface.committedDomGeneration === previousSurface.renderGeneration
    ) {
        renderStatus = 'completed';
        renderStatusDocumentGeneration = previousSurface.documentGeneration;
        renderStatusRenderVersion = previousSurface.renderVersion;
        committedDomGeneration = restoredGen;
        completedRenderGeneration = restoredGen;
        currentRender = Promise.resolve();

        // Transfer active truncated frontmatter snapshot ownership to the restored generation so
        // print expansion and export readiness stay intact after cancel or Follow pause (W25-13).
        const fmSnap = getActiveFrontMatterSnapshot();
        if (fmSnap && fmSnap.generation === previousSurface.renderGeneration) {
            setActiveFrontMatterSnapshot({ ...fmSnap, generation: restoredGen });
        }

        const preservedSearch =
            (previousSurface.pendingSelectionSearch
                && previousSurface.pendingSelectionSearch.generation === previousSurface.renderGeneration
                && previousSurface.pendingSelectionSearch.feedbackEpoch === feedbackEpoch)
                ? previousSurface.pendingSelectionSearch
                : (previousSurface.pendingDeferredSearch
                    && previousSurface.pendingDeferredSearch.generation === previousSurface.renderGeneration
                    && previousSurface.pendingDeferredSearch.feedbackEpoch === feedbackEpoch)
                    ? previousSurface.pendingDeferredSearch
                    : null;

        const rearmPreservedSearch = (targetThemeRev: number): void => {
            if (!outputDiv || !preservedSearch || !searchUI?.isSearchVisible()) return;
            scheduleFocusAwareSearchRefresh(outputDiv, {
                ...preservedSearch,
                generation: restoredGen,
                themeRevision: targetThemeRev,
            });
        };

        const hasRegisteredMermaidSvg = (container: Element): boolean =>
            Array.from(container.querySelectorAll('.mermaid')).some(
                el => originalDiagramSource(el)?.language === 'mermaid' && !!el.querySelector('svg')
            );
        const hasRegisteredThemeDiagramsIn = (container: Element): boolean =>
            container.matches('.vega-diagram')
            || (container.matches('.mermaid') && originalDiagramSource(container)?.language === 'mermaid')
            || !!container.querySelector('.vega-diagram')
            || Array.from(container.querySelectorAll('.mermaid')).some(el => originalDiagramSource(el)?.language === 'mermaid');
        const focusedHost = outputDiv ? focusedDiagramHostForRoot(outputDiv) : null;
        const hasThemeDiagrams = !!outputDiv && (
            hasRegisteredThemeDiagramsIn(outputDiv)
            || !!(focusedHost && hasRegisteredThemeDiagramsIn(focusedHost))
        );

        // Reconcile the restored surface's theme revision and diagrams when updateTheme arrived
        // while the cancelled/paused replacement was pending (W25-03, W25-05, F-05).
        if (outputDiv && hasThemeDiagrams && activeTheme !== previousSurface.committedTheme) {
            const myThemeRev = ++themeRevision;
            abortActiveWork(false);
            const themeSignal = activeThemeAbort.signal;
            abortStaleExportWaits();
            currentThemeRefreshGen = restoredGen;
            const refreshOptions = diagramThemeRefreshOptions;
            const targetTheme = activeTheme;
            const isCurrent = () => restoredGen === renderGeneration && myThemeRev === themeRevision;
            currentThemeRefreshOwnerRender = null;
            currentThemeRefresh = refreshThemeDependentDiagrams(
                outputDiv,
                targetTheme,
                isCurrent,
                logToSwift,
                el => {
                    prepareSVGImages([el], refreshOptions);
                    prepareRenderedImages([el], refreshOptions);
                },
                { protectSelection: currentContext === 'quicklook', signal: themeSignal }
            ).then((outcome) => {
                if (outcome === 'committed' && isCurrent()) {
                    if (!disposeMermaidLayout && hasRegisteredMermaidSvg(outputDiv)) {
                        disposeMermaidLayout = installMermaidLayout(outputDiv, { onlyRegisteredHosts: true });
                    }
                    committedThemeRevision = myThemeRev;
                    lastCommittedTheme = targetTheme;
                    lastThemeReconcileFailed = false;
                    renderFailedOnlyDueToTheme = false;
                    themeFailedRenderGeneration = null;
                    if (followSnapshot) followSnapshot.renderedTheme = targetTheme;
                } else if (outcome === 'failed' && isCurrent()) {
                    lastThemeReconcileFailed = true;
                }
                if (isCurrent()) {
                    rearmPreservedSearch(myThemeRev);
                }
            });
        } else {
            committedThemeRevision = themeRevision;
            lastCommittedTheme = activeTheme;
            lastThemeReconcileFailed = false;
            renderFailedOnlyDueToTheme = false;
            themeFailedRenderGeneration = null;
            currentThemeRefreshOwnerRender = null;
            currentThemeRefresh = Promise.resolve();
            currentThemeRefreshGen = restoredGen;
            if (followSnapshot) followSnapshot.renderedTheme = activeTheme;
            rearmPreservedSearch(themeRevision);
        }
    } else {
        // Never leave `renderStatus === 'pending'` paired with an already-resolved `currentRender`
        // (W26-02 defense-in-depth): explicitly mark an uncontinuable partial surface invalidated.
        if (previousSurface.renderStatus === 'pending') {
            renderStatus = 'invalidated';
            renderStatusDocumentGeneration = undefined;
            renderStatusRenderVersion = undefined;
            committedDomGeneration = 0;
            completedRenderGeneration = 0;
            pendingProgressiveDirection = 'none';
            pendingProgressiveSpansByBatch = [];
            pendingProgressiveNextBatch = 0;
            clearProgressiveAnchorState();
        } else {
            renderStatus = previousSurface.renderStatus;
            renderStatusDocumentGeneration = previousSurface.documentGeneration;
            renderStatusRenderVersion = previousSurface.renderVersion;
            committedDomGeneration = previousSurface.committedDomGeneration;
            completedRenderGeneration = previousSurface.completedGeneration;
        }
        currentRender = Promise.resolve();
        currentThemeRefreshOwnerRender = null;
        currentThemeRefresh = Promise.resolve();
        currentThemeRefreshGen = restoredGen;
    }
}

function abortStaleExportWaits(): void {
    activeExportAbort.abort();
    activeExportAbort = new AbortController();
}

let lastTsvLimited = false;
let lastTsvTruncated = false;
let lastFrontMatterTruncated = false;
let lastThemeReconcileFailed = false;
let renderFailedOnlyDueToTheme = false;
let themeFailedRenderGeneration: number | null = null;

window.lastRenderStatus = (): RenderStatusSnapshot => ({
    status: renderStatus,
    generation: renderGeneration,
    mode: renderMode,
    ...(renderStatusDocumentGeneration !== undefined ? { documentGeneration: renderStatusDocumentGeneration } : {}),
    ...(renderStatusRenderVersion !== undefined ? { renderVersion: renderStatusRenderVersion } : {}),
    tsvLimited: lastTsvLimited,
    tsvTruncated: lastTsvTruncated,
    frontMatterTruncated: lastFrontMatterTruncated,
    themePending: committedThemeRevision !== themeRevision,
    themeError: lastThemeReconcileFailed,
    readingZoom: getCurrentReadingZoom(),
});

function cancelUnpromotedDeferredRender(pending: PendingDeferredRender): void {
    pending.cancelled = true;
    if (activePendingDeferredRender === pending) {
        activePendingDeferredRender = null;
    }
    pending.abortWait.abort();
    clearStagedFeedbackGeneration(pending.targetFeedbackGen || undefined);
    if (pending.previousActiveRender && (!pending.renderPromise || currentRender === pending.renderPromise)) {
        currentRender = pending.previousActiveRender;
    }
    // W32-01 & W33-01: Unified theme-refresh rebinding used for BOTH explicit cancellation AND
    // supersession by a newer unpromoted replacement C so `currentThemeRefresh` is never stranded
    // on an abandoned replacement B's promise while surviving render A finishes cleanly.
    if (
        currentThemeRefreshGen === renderGeneration
        && pending.renderPromise
        && currentThemeRefreshOwnerRender === pending.renderPromise
    ) {
        if (pending.previousActiveRender) {
            currentThemeRefreshOwnerRender = pending.previousActiveRender;
            currentThemeRefresh = pending.previousActiveRender.then(() => {});
        } else {
            currentThemeRefreshOwnerRender = null;
            currentThemeRefresh = Promise.resolve();
        }
    }
}

window.cancelPendingRender = (generation?: string): { cancelled: boolean; committed: boolean } => {
    const pending = activePendingDeferredRender;
    if (pending && (!generation || pending.targetFeedbackGen === generation)) {
        if (pending.committed) {
            return { cancelled: false, committed: true };
        }
        // If this deferred replacement was waiting on selection WITHOUT having bumped
        // `renderGeneration` or aborted a still-live published render A, cancel through the unified
        // path that hands `currentRender` and `currentThemeRefresh` back to A cleanly (W26-02, W33-01).
        if (pending.supersededLiveRender === false) {
            cancelUnpromotedDeferredRender(pending);
            return { cancelled: true, committed: false };
        }
        pending.cancelled = true;
        activePendingDeferredRender = null;
        pending.abortWait.abort();
        if (renderGeneration === pending.callId) {
            restorePublishedSurface(pending.previousSurface, pending.targetFeedbackGen, {
                restoreReading: pending.restoreReading,
            });
        } else {
            clearStagedFeedbackGeneration(pending.targetFeedbackGen || undefined);
            if (pending.restoreReading) {
                cancelDeferredReadingRender();
            }
        }
        return { cancelled: true, committed: false };
    }
    if (generation && (lastCommittedFeedbackGeneration === generation || feedbackGeneration() === generation)) {
        return { cancelled: false, committed: true };
    }
    return { cancelled: false, committed: false };
};

async function waitForExportReadyInternal(timeoutMs = 15000, requireCompletedRender = false): Promise<void> {
    let generation = renderGeneration;
    let expectedThemeRev = themeRevision;
    let signal = activeExportAbort.signal;
    const capturedRender = currentRender;
    // W31-02 & R44 F-05: If we captured an unpromoted deferred replacement's promise, stay bound to
    // that entry until it promotes; on promotion switch seamlessly to its newly assigned generation,
    // theme revision, and export abort signal before old render A's signals abort.
    const capturedDeferred = (
        activePendingDeferredRender
        && !activePendingDeferredRender.committed
        && activePendingDeferredRender.supersededLiveRender === false
        && activePendingDeferredRender.renderPromise === capturedRender
    ) ? activePendingDeferredRender : null;
    const deferredSignal = capturedDeferred?.abortWait.signal;
    const started = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    let onAbort: (() => void) | undefined;
    let onDeferredAbort: (() => void) | undefined;
    let onPromotedHandler: (() => void) | undefined;
    let expectedFocusRev: number | null = null;
    const isPromoted = () => Boolean(capturedDeferred && capturedDeferred.promotedGeneration !== undefined);
    const checkCurrent = () => {
        if (capturedDeferred && !isPromoted()) {
            if (capturedDeferred.cancelled || deferredSignal?.aborted || renderStatus === 'invalidated') {
                throw new Error('Document changed during export');
            }
            if (expectedFocusRev !== null && (isDiagramFocusOpen() || diagramFocusRevision() !== expectedFocusRev)) {
                closeDiagramFocus();
                throw new Error('Document changed during export');
            }
            return;
        }
        if (
            signal.aborted
            || generation !== renderGeneration
            || expectedThemeRev !== themeRevision
            || renderStatus === 'invalidated'
        ) {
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
        const themeWork = !capturedDeferred && currentThemeRefreshGen === generation ? currentThemeRefresh : Promise.resolve();
        const abortPromise = new Promise<never>((_, reject) => {
            if (capturedDeferred && !isPromoted()) {
                if (capturedDeferred.cancelled || deferredSignal?.aborted || renderStatus === 'invalidated') {
                    reject(new Error('Document changed during export'));
                    return;
                }
                onDeferredAbort = () => {
                    if (!isPromoted()) {
                        reject(new Error('Document changed during export'));
                    }
                };
                deferredSignal?.addEventListener('abort', onDeferredAbort, { once: true });
                onPromotedHandler = () => {
                    if (!capturedDeferred || capturedDeferred.promotedGeneration === undefined) return;
                    generation = capturedDeferred.promotedGeneration;
                    expectedThemeRev = capturedDeferred.promotedThemeRev ?? themeRevision;
                    signal = capturedDeferred.promotedExportSignal ?? activeExportAbort.signal;
                    if (onDeferredAbort && deferredSignal) {
                        deferredSignal.removeEventListener('abort', onDeferredAbort);
                        onDeferredAbort = undefined;
                    }
                    if (signal.aborted) {
                        reject(new Error('Document changed during export'));
                        return;
                    }
                    onAbort = () => reject(new Error('Document changed during export'));
                    signal.addEventListener('abort', onAbort, { once: true });
                };
                (capturedDeferred.onPromoted ??= []).push(onPromotedHandler);
                return;
            }
            if (signal.aborted) {
                reject(new Error('Document changed during export'));
                return;
            }
            onAbort = () => reject(new Error('Document changed during export'));
            signal.addEventListener('abort', onAbort, { once: true });
        });
        await Promise.race([
            Promise.all([capturedRender, themeWork]),
            abortPromise,
            new Promise<never>((_, reject) => { timer = setTimeout(() => reject(new ExportTimeoutError('Export rendering timed out')), timeoutMs); }),
        ]);
        if (capturedDeferred && !isPromoted()) {
            // Replacement exited before ever promoting (e.g. pausedWhileWaiting or cancelled).
            throw new Error('Document changed during export');
        }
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
        if (renderMode === 'preview' && lastFrontMatterTruncated) {
            const fmSnap = getActiveFrontMatterSnapshot();
            const previewRoot = shellElementById('markdown-preview');
            const hasRestorableTruncatedPre = !!previewRoot
                && Array.from(previewRoot.querySelectorAll('pre[data-frontmatter-truncated="true"]'))
                    .some(pre => isRendererOwned(pre, 'frontmatter-truncated'));
            if (
                !fmSnap
                || !fmSnap.truncated
                || fmSnap.generation !== generation
                || fmSnap.rawYaml.length > MAX_EXPORT_FRONTMATTER_YAML_CHARS
                || !hasRestorableTruncatedPre
            ) {
                throw new FrontMatterTruncatedExportError('Cannot export: YAML front matter exceeds export size limit');
            }
        }
        const requireOwned = renderStatus === 'completed';
        await waitForExportReady(Math.max(1, timeoutMs - (Date.now() - started)), checkCurrent, requireOwned, signal);
        checkCurrent();
        // R40 F-01: Keep an uncommitted/failed theme revision as an export blocker even if no
        // DOM error notice was matched during `waitForExportReady`.
        if (renderStatus === 'completed' && committedThemeRevision !== themeRevision) {
            throw new DiagramExportError('Cannot export: diagram theme refresh did not complete');
        }
    } catch (err) {
        checkCurrent();
        throw err;
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        if (onAbort) signal.removeEventListener('abort', onAbort);
        if (onDeferredAbort && deferredSignal) deferredSignal.removeEventListener('abort', onDeferredAbort);
        if (onPromotedHandler && capturedDeferred?.onPromoted) {
            const idx = capturedDeferred.onPromoted.indexOf(onPromotedHandler);
            if (idx >= 0) capturedDeferred.onPromoted.splice(idx, 1);
        }
    }
}
window.waitForExportReady = (timeoutMs = 15000) => waitForExportReadyInternal(timeoutMs, false);
window.prepareExport = () => { closeDiagramFocus(); return prepareExport(() => waitForExportReadyInternal(15000, true)); };
window.waitForRenderComplete = async () => {
    let generation = renderGeneration;
    let signal = activeRenderAbort.signal;
    const capturedRender = currentRender;
    // W31-02 & R44 F-05: Bind waiters to an unpromoted deferred replacement until it promotes,
    // then switch seamlessly to its newly assigned generation and render abort signal.
    const capturedDeferred = (
        activePendingDeferredRender
        && !activePendingDeferredRender.committed
        && activePendingDeferredRender.supersededLiveRender === false
        && activePendingDeferredRender.renderPromise === capturedRender
    ) ? activePendingDeferredRender : null;
    const deferredSignal = capturedDeferred?.abortWait.signal;
    const isPromoted = () => Boolean(capturedDeferred && capturedDeferred.promotedGeneration !== undefined);
    // Reject immediately if this generation is already invalidated, and race the captured render
    // against its render-generation abort signal so a hung obsolete engine promise can never strand
    // a completion waiter indefinitely (W20-02). Theme-only updates abort `activeThemeAbort` only.
    if (
        renderStatus === 'invalidated'
        || (!capturedDeferred && signal.aborted)
        || (capturedDeferred && !isPromoted() && (capturedDeferred.cancelled || deferredSignal?.aborted))
    ) {
        throw new Error('Document changed during export');
    }
    let onAbort: (() => void) | undefined;
    let onDeferredAbort: (() => void) | undefined;
    let onPromotedHandler: (() => void) | undefined;
    try {
        await Promise.race([
            capturedRender,
            new Promise<never>((_, reject) => {
                if (capturedDeferred && !isPromoted()) {
                    if (capturedDeferred.cancelled || deferredSignal?.aborted || renderStatus === 'invalidated') {
                        reject(new Error('Document changed during export'));
                        return;
                    }
                    onDeferredAbort = () => {
                        if (!isPromoted()) {
                            reject(new Error('Document changed during export'));
                        }
                    };
                    deferredSignal?.addEventListener('abort', onDeferredAbort, { once: true });
                    onPromotedHandler = () => {
                        if (!capturedDeferred || capturedDeferred.promotedGeneration === undefined) return;
                        generation = capturedDeferred.promotedGeneration;
                        signal = capturedDeferred.promotedRenderSignal ?? activeRenderAbort.signal;
                        if (onDeferredAbort && deferredSignal) {
                            deferredSignal.removeEventListener('abort', onDeferredAbort);
                            onDeferredAbort = undefined;
                        }
                        if (signal.aborted) {
                            reject(new Error('Document changed during export'));
                            return;
                        }
                        onAbort = () => reject(new Error('Document changed during export'));
                        signal.addEventListener('abort', onAbort, { once: true });
                    };
                    (capturedDeferred.onPromoted ??= []).push(onPromotedHandler);
                    return;
                }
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
        if (onDeferredAbort && deferredSignal) deferredSignal.removeEventListener('abort', onDeferredAbort);
        if (onPromotedHandler && capturedDeferred?.onPromoted) {
            const idx = capturedDeferred.onPromoted.indexOf(onPromotedHandler);
            if (idx >= 0) capturedDeferred.onPromoted.splice(idx, 1);
        }
    }
    const currentRenderStatus = (): RenderLifecycleStatus => renderStatus;
    if (
        (capturedDeferred && !isPromoted())
        || generation !== renderGeneration
        || currentRenderStatus() === 'invalidated'
        || signal.aborted
    ) {
        throw new Error('Document changed during export');
    }
    if (currentRenderStatus() === 'failed') {
        throw new Error(lastThemeReconcileFailed ? 'Diagram theme refresh failed' : 'Document rendering failed');
    }
    if (lastThemeReconcileFailed) {
        throw new Error('Diagram theme refresh failed');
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
    revealCollapsed?: boolean;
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
        revealCollapsed?: boolean;
    }
): void {
    const revealCollapsed = opts.revealCollapsed ?? false;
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
            revealCollapsed,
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
            revealCollapsed,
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
                    revealCollapsed,
                };
                return;
            }
            pendingPreservedSearch = null;
            searchUI.refresh({ scroll: false, preserveIndex: resolvePreserve(), revealCollapsed });
        });
        return;
    }
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    searchUI.refresh({ scroll: false, preserveIndex: resolvePreserve(), revealCollapsed });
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
    notice.style.cssText = 'position:fixed;left:16px;right:16px;bottom:16px;z-index:2147483000;display:flex;flex-wrap:wrap;align-items:center;gap:8px;max-height:calc(100vh - 32px);overflow-y:auto;box-sizing:border-box;padding:10px 12px;border-radius:8px;border:1px solid var(--borderColor-default,#d1d9e0);background:var(--bgColor-default,#ffffff);color:var(--fgColor-default,#1f2328);box-shadow:0 6px 24px rgba(0,0,0,0.18);font-size:13px;';
    markRendererOwned(notice, 'ui-control');

    const msg = document.createElement('span');
    msg.className = 'link-open-failure-message';
    msg.textContent = labels.linkOpenFailed;
    notice.appendChild(msg);

    const status = document.createElement('span');
    status.id = 'flux-link-open-failure-status';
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
        // Selectable fallback input when clipboard API is unavailable or denied (W31-16).
        const curLabels = rendererLabels();
        let fallback = notice.querySelector<HTMLInputElement>('.link-open-failure-fallback-url');
        if (!fallback) {
            fallback = document.createElement('input');
            fallback.type = 'text';
            fallback.readOnly = true;
            fallback.className = 'link-open-failure-fallback-url';
            fallback.setAttribute('aria-label', curLabels.linkManualCopyLabel);
            fallback.setAttribute('aria-describedby', status.id);
            fallback.style.cssText = 'flex:1 1 200px;min-width:140px;font-family:monospace;font-size:12px;padding:2px 6px;';
            notice.insertBefore(fallback, status);
        } else {
            fallback.setAttribute('aria-label', curLabels.linkManualCopyLabel);
        }
        status.textContent = curLabels.linkManualCopyInstruction;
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

/**
 * F-11 & R40 F-12/F-13: Surfaces actionable recovery when an in-document `#section` anchor fails
 * to resolve (missing) or points to an author-hidden element that cannot be jumped to, offering
 * supported recovery per context (Open in FluxMarkdown in Finder; Find in Document after closing
 * obstructing modals in App/Quick Look), shared contextual feedback controls, and accessible dismissal.
 */
function showMissingSectionNotice(_targetId: string, reason: 'missing' | 'hidden' = 'missing'): void {
    const previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    hideLinkOpenFailureNotice();
    linkFailurePreviousFocus = previousFocus;
    const labels = rendererLabels();
    const isFinder = currentContext === 'finder' || document.documentElement.getAttribute('data-context') === 'finder';
    const notice = document.createElement('div');
    notice.id = 'flux-link-open-failure-notice';
    notice.className = `link-open-failure-notice ${reason === 'hidden' ? 'hidden-section-notice' : 'missing-section-notice'}`;
    notice.setAttribute('role', 'alert');
    notice.style.cssText = 'position:fixed;left:16px;right:16px;bottom:16px;z-index:2147483000;display:flex;flex-wrap:wrap;align-items:center;gap:8px;max-height:calc(100vh - 32px);overflow-y:auto;box-sizing:border-box;padding:10px 12px;border-radius:8px;border:1px solid var(--borderColor-default,#d1d9e0);background:var(--bgColor-default,#ffffff);color:var(--fgColor-default,#1f2328);box-shadow:0 6px 24px rgba(0,0,0,0.18);font-size:13px;';
    markRendererOwned(notice, 'ui-control');

    const msg = document.createElement('span');
    msg.className = 'link-open-failure-message';
    msg.textContent = reason === 'hidden' ? labels.hiddenSectionTarget : labels.missingSectionTarget;
    notice.appendChild(msg);

    const feedback = createLinkFailureFeedbackControls(isFinder ? { recoveryAction: 'openDocument' } : undefined);
    disposeLinkFailureFeedback = feedback.dispose;

    let primaryBtn: HTMLButtonElement;
    if (isFinder) {
        const recoverBtn = document.createElement('button');
        recoverBtn.type = 'button';
        recoverBtn.className = 'link-open-failure-recover';
        recoverBtn.textContent = quickLookRecoveryTitle();
        recoverBtn.addEventListener('click', ev => {
            ev.preventDefault();
            ev.stopPropagation();
            if (feedback.recover()) {
                hideLinkOpenFailureNotice({ restoreFocus: false });
            }
        });
        notice.appendChild(recoverBtn);
        primaryBtn = recoverBtn;
    } else {
        const findBtn = document.createElement('button');
        findBtn.type = 'button';
        findBtn.className = 'link-open-failure-find';
        findBtn.textContent = labels.findInDocument;
        findBtn.addEventListener('click', ev => {
            ev.preventDefault();
            ev.stopPropagation();
            // R40 F-12: Close obstructing modals (Help / Diagram Focus) BEFORE calling the shared
            // `window.showSearch()` entry point, and dismiss the notice ONLY when search opens.
            if (helpOverlay?.isOpen()) helpOverlay.hide();
            const focusDialog = document.querySelector('body > section#diagram-focus[role="dialog"]');
            if (focusDialog) closeDiagramFocus({ restoreState: false });
            if (window.showSearch?.() === true) {
                hideLinkOpenFailureNotice({ restoreFocus: false });
            }
        });
        notice.appendChild(findBtn);
        primaryBtn = findBtn;
    }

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
    notice.appendChild(dismissBtn);

    const activeModal = document.querySelector<HTMLElement>('#help-overlay.help-overlay-visible')
        ?? document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]');
    (activeModal ?? document.body).appendChild(notice);
    linkFailureNoticeEl = notice;
    if (activeModal) {
        primaryBtn.focus({ preventScroll: true });
    }
}

const onFluxOverlayChanged = () => {
    if (!isDiagramFocusOpen() && deferredSearchRefresh) {
        const pending = deferredSearchRefresh;
        deferredSearchRefresh = null;
        const outputDiv = shellElementById('markdown-preview');
        if (outputDiv) {
            scheduleFocusAwareSearchRefresh(outputDiv, pending);
        }
    }
};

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
    setActiveFrontMatterSnapshot(null);
    lastFrontMatterTruncated = false;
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
    if (activePendingDeferredRender) {
        activePendingDeferredRender.cancelled = true;
        activePendingDeferredRender.abortWait.abort();
        activePendingDeferredRender = null;
    }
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
    setActiveFrontMatterSnapshot(null);
    lastFrontMatterTruncated = false;
    beginPendingFeedbackGeneration('');
    renderStatus = 'invalidated';
    lastThemeReconcileFailed = false;
    renderFailedOnlyDueToTheme = false;
    themeFailedRenderGeneration = null;
    renderStatusDocumentGeneration = undefined;
    renderStatusRenderVersion = undefined;
    committedDomGeneration = 0;
    pendingProgressiveDirection = 'none';
    pendingProgressiveSpansByBatch = [];
    pendingProgressiveNextBatch = 0;
    ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefreshOwnerRender = null;
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = renderGeneration;
    ++themeRevision;
    abortStaleExportWaits();
};
window.resetDocumentSurface = () => {
    if (activePendingDeferredRender) {
        activePendingDeferredRender.cancelled = true;
        activePendingDeferredRender.abortWait.abort();
        activePendingDeferredRender = null;
    }
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    hideLinkOpenFailureNotice();
    clearDiagramThemeRefreshCache();
    clearCachedSourceParserRetainedState();
    discardStalePrintRestores();
    closeDiagramFocus({ restoreState: false });
    resetWorkflowStatus();
    resetReadingHistory();
    hideLinkStatusBar();
    syncDocumentBaseUrl(undefined);
    document.documentElement.removeAttribute('data-file-backed');
    helpOverlay?.resetForDocumentSurface();
    searchUI?.hide();
    searchEngine?.clear();
    followFile?.dispose();
    followFile = undefined;
    followSnapshot = undefined;
    // W30-13 & W34-03: Clear any document-scoped Quick Look Follow request on explicit surface reset so
    // the cleared surface reports `active=false` and the next eligible file does not inherit A's
    // Follow state (while still allowing a fresh toggle arriving AFTER reset).
    pendingQuickLookFollow = null;
    disposeBlockCopy();
    disposeMathLayout?.(); disposeMathLayout = undefined;
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    clearMathStyles();
    renderedDocumentIdentity = undefined;
    renderedViewMode = undefined;
    lastSearchedDocumentIdentity = undefined;
    setActiveSourceSnapshot(null);
    setActiveFrontMatterSnapshot(null);
    lastFrontMatterTruncated = false;
    lastTsvLimited = false;
    lastTsvTruncated = false;
    setViewModeAttribute('preview');
    delete document.documentElement.dataset.documentFormat;
    document.documentElement.removeAttribute('data-line-numbers-relative');
    clearProgressiveAnchorState();
    lastCommittedFeedbackGeneration = '';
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
    lastThemeReconcileFailed = false;
    renderFailedOnlyDueToTheme = false;
    themeFailedRenderGeneration = null;
    renderStatusDocumentGeneration = undefined;
    renderStatusRenderVersion = undefined;
    committedDomGeneration = 0;
    pendingProgressiveDirection = 'none';
    pendingProgressiveSpansByBatch = [];
    pendingProgressiveNextBatch = 0;
    ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefreshOwnerRender = null;
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = renderGeneration;
    currentThemeRefreshOwnerRender = null;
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

function disposeBlockCopy(skipDomUnwrap = false): void {
    disposeSelectionCopy?.();
    disposeSelectionCopy = undefined;
    blockCopy?.dispose(skipDomUnwrap ? { skipDomUnwrap: true } : undefined);
    blockCopy = null;
}

function clearMathStyles(): void {
    clearMathStylesheet();
}

function publishCommittedFeedbackGeneration(targetGen?: string, capturedPendingRev?: number, renderVersion?: number): void {
    // Commit reading surface ownership at the exact DOM publication boundary so pre-swap old
    // document jumps are blocked while post-swap jumps on the live DOM remain valid (W22-08, W22-09).
    commitReadingSurface();
    const effective = targetGen || pendingFeedbackGeneration() || feedbackGeneration();
    if (effective) {
        lastCommittedFeedbackGeneration = effective;
        try {
            const payload: { generation: string; renderVersion?: number } = { generation: effective };
            if (typeof renderVersion === 'number' && Number.isFinite(renderVersion)) {
                payload.renderVersion = renderVersion;
            }
            window.webkit?.messageHandlers?.domCommitted?.postMessage(payload);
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
        pictureEmptyCurrentSrcState?: { kind: 'resolved'; origin: string } | { kind: 'ambiguous' };
        imgEmptyCurrentSrcState?: { kind: 'resolved'; origin: string } | { kind: 'ambiguous' };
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
        pictureEmptyCurrentSrcState,
        imgEmptyCurrentSrcState,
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
        // W33-07: For `<picture>` with `<source>` candidates and empty `currentSrc`, resolve the
        // first unconditional source group (or keep provenance ambiguous for mixed conditional
        // groups) BEFORE falling through to `<img>`'s fallback `src`/`srcset`.
        if (hasPicture && pictureEmptyCurrentSrcState) {
            return pictureEmptyCurrentSrcState.kind === 'resolved'
                ? pictureEmptyCurrentSrcState.origin
                : undefined;
        }
        if (presetAbsoluteLocal || presetLocalProvenance) return presetOriginalPath || originalSrc || '/local';
        // W34-09: Outside `<picture>` (or when `<picture>` has no `<source>`), resolve the
        // effective `<img>` candidate set (respecting `w` and `1x` descriptors so an unused
        // fallback `src` never overrides `srcset`, and classifying mixed sets as ambiguous).
        if (imgEmptyCurrentSrcState) {
            return imgEmptyCurrentSrcState.kind === 'resolved'
                ? imgEmptyCurrentSrcState.origin
                : undefined;
        }
        if (originalSrc) return originalSrc;
        if (originalSrcset) return imgOwnCandidates.find(c => isLocalImageOrigin(c)) ?? imgOwnCandidates[0];
        return undefined;
    };

    // R40 F-05: Whenever a `<picture>` element supplies a resolved or ambiguous source decision,
    // use that decision exclusively instead of letting an unused `<img>` fallback candidate override it.
    const effectiveEmptyCurrentSrcState = (hasPicture && pictureEmptyCurrentSrcState)
        ? pictureEmptyCurrentSrcState
        : imgEmptyCurrentSrcState;

    const syncFolderRecoveryAttr = () => {
        const failingOrig = resolveFailingOriginal();
        const failingIsLocal = isLocalImageOrigin(failingOrig)
            || ((presetAbsoluteLocal || presetLocalProvenance) && failingOrig === originalSrc);
        // F-06 & R40 F-05: Resolve responsive/picture ambiguity using the active decision
        // (`pictureEmptyCurrentSrcState` when present, otherwise `imgEmptyCurrentSrcState`)
        // BEFORE inspecting any fallback `src` attribute so neither an excluded `data:` fallback
        // nor an unused mixed `<img>` fallback alters recovery or export provenance.
        const emptyCurrentSrcAmbiguous = !img.currentSrc && effectiveEmptyCurrentSrcState?.kind === 'ambiguous';
        const allowFallbackSrcInspection = !emptyCurrentSrcAmbiguous && !effectiveEmptyCurrentSrcState;
        const activeEmbeddedCandidate = img.currentSrc
            || (allowFallbackSrcInspection ? (img.getAttribute('src') || '') : '');
        const failingIsEmbedded = !emptyCurrentSrcAmbiguous
            && !failingIsLocal
            && !(failingOrig && isRemoteImageSource(failingOrig))
            && ((!!failingOrig && /^data:/i.test(failingOrig)) || /^data:/i.test(activeEmbeddedCandidate));
        if (emptyCurrentSrcAmbiguous) {
            img.dataset.imageProvenance = 'unknown';
        } else if (failingIsLocal) {
            img.dataset.imageProvenance = 'local';
        } else if (failingOrig && isRemoteImageSource(failingOrig)) {
            img.dataset.imageProvenance = 'remote';
        } else if (failingIsEmbedded) {
            // Mark literal embedded data-URI payloads so broken embedded images expose a
            // source-oriented primary recovery action without offering folder access (W12-09).
            img.dataset.imageProvenance = 'embedded';
        } else if (hasPicture) {
            // W32-11 & W34-09: When a `<picture>` or responsive `<img>` fails with empty `currentSrc`
            // and mixed/ambiguous candidates, do not offer folder access or remote retry for an
            // unrelated candidate; expose context-appropriate document recovery instead.
            img.dataset.imageProvenance = 'unknown';
        } else {
            delete img.dataset.imageProvenance;
        }
        if (canChooseImageFolder && failingIsLocal) {
            img.dataset.chooseImageFolder = 'true';
        } else {
            delete img.dataset.chooseImageFolder;
        }
    };

    // Set initial attributes from `<picture>` decision when present, otherwise from Markdown
    // provenance or `<img>`'s effective candidate set (W34-09, R40 F-05).
    if (effectiveEmptyCurrentSrcState?.kind === 'resolved') {
        const origin = effectiveEmptyCurrentSrcState.origin;
        const isLocalOrigin = isLocalImageOrigin(origin) || (!hasPicture && (presetAbsoluteLocal || presetLocalProvenance));
        if (isLocalOrigin) {
            img.dataset.imageProvenance = 'local';
            if (canChooseImageFolder) img.dataset.chooseImageFolder = 'true';
            else delete img.dataset.chooseImageFolder;
        } else if (isRemoteImageSource(origin)) {
            img.dataset.imageProvenance = 'remote';
            delete img.dataset.chooseImageFolder;
        } else if (/^data:/i.test(origin)) {
            img.dataset.imageProvenance = 'embedded';
            delete img.dataset.chooseImageFolder;
        } else {
            delete img.dataset.imageProvenance;
            delete img.dataset.chooseImageFolder;
        }
    } else if (effectiveEmptyCurrentSrcState?.kind === 'ambiguous') {
        img.dataset.imageProvenance = 'unknown';
        delete img.dataset.chooseImageFolder;
    } else if (imgOwnHasLocal) {
        img.dataset.imageProvenance = 'local';
        if (canChooseImageFolder) img.dataset.chooseImageFolder = 'true';
        else delete img.dataset.chooseImageFolder;
    } else if (imgOwnCandidates.some(c => isRemoteImageSource(c))) {
        img.dataset.imageProvenance = 'remote';
        delete img.dataset.chooseImageFolder;
    } else if (imgOwnCandidates.some(c => /^data:/i.test(c))) {
        img.dataset.imageProvenance = 'embedded';
        delete img.dataset.chooseImageFolder;
    } else {
        delete img.dataset.imageProvenance;
        delete img.dataset.chooseImageFolder;
    }

    const markFailed = () => {
        const previewRoot = shellElementById('markdown-preview');
        if (isAuthorHiddenElement(img, previewRoot, { includeAriaHidden: false })) {
            return;
        }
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

const preparedRenderedImages = new WeakSet<Element>();

function prepareRenderedImages(roots: readonly Element[], options: RenderOptions): void {
    // Capture folder capability once as a primitive boolean so retained image listeners never
    // close over `options` (`prevContent`, `imageData`, `imageAssets`) (W20-06).
    const canChooseImageFolder = options.canChooseImageFolder === true;
    // Map normalized candidate URLs back to their author-written source strings per <picture>/<img>
    // so failure recovery checks the actual failing `currentSrc` rather than an unused candidate.
    const pictureCandidateOrigins = new WeakMap<Element, Map<string, string>>();
    const pictureSourcesMeta = new WeakMap<Element, Map<Element, { conditional: boolean; inactive: boolean; candidates: string[] }>>();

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
        if (preparedRenderedImages.has(sourceEl)) return;
        preparedRenderedImages.add(sourceEl);
        const srcset = sourceEl.getAttribute('srcset');
        if (!srcset) return;
        const picture = sourceEl.closest('picture');
        const map = picture ? (pictureCandidateOrigins.get(picture) ?? new Map<string, string>()) : null;
        if (picture && map) pictureCandidateOrigins.set(picture, map);
        const parsed = parseSrcset(srcset);
        if (picture) {
            const metaByEl = pictureSourcesMeta.get(picture) ?? new Map<Element, { conditional: boolean; inactive: boolean; candidates: string[] }>();
            const rawMedia = (sourceEl.getAttribute('media') || '').trim().toLowerCase();
            const rawType = (sourceEl.getAttribute('type') || '').trim();
            const inactive = isProvablyInactivePictureSource(sourceEl);
            const conditional = Boolean((rawMedia && rawMedia !== 'all' && rawMedia !== 'only all') || rawType);
            metaByEl.set(sourceEl, { conditional, inactive, candidates: parsed.map(c => c.url) });
            pictureSourcesMeta.set(picture, metaByEl);
        }
        if (parsed.some(c => relativeImageSource(c.url))) {
            sourceEl.setAttribute(
                'data-original-image-srcset',
                parsed.map(({ url, descriptor }) => {
                    const safeUrl = relativeImageSource(url) ?? (isLocalFileURL(url) || isAbsoluteLocalImageSource(url) ? 'about:invalid' : url);
                    return descriptor ? `${safeUrl} ${descriptor}` : safeUrl;
                }).join(', ')
            );
        }
        const rewrittenParts = parsed.map(({ url, descriptor }) => {
            const resolved = resolveImageSource(url, options);
            if (map) registerCandidateOrigin(map, url, resolved);
            return descriptor ? `${resolved} ${descriptor}` : resolved;
        });
        const rewritten = rewrittenParts.join(', ');
        if (rewritten !== srcset) sourceEl.setAttribute('srcset', rewritten);
    });

    (queryRoots(roots, 'img[src], img[srcset], img[data-invalid-image-source="true"], picture img') as HTMLImageElement[]).forEach(img => {
        if (preparedRenderedImages.has(img)) return;
        preparedRenderedImages.add(img);
        const previewRoot = shellElementById('markdown-preview');
        if (img.getAttribute('data-invalid-image-source') === 'true') {
            if (isAuthorHiddenElement(img, previewRoot, { includeAriaHidden: false })) {
                return;
            }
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
        // R43 F-11: Share the preceding, potentially active `<source>` filter across sanitization,
        // registration, and export readiness so trailing or `media="not all"` sources never turn an
        // alt-only `<img>` placeholder into an export failure.
        const activePicSources = picture ? eligiblePrecedingPictureSources(picture, img) : [];
        const pictureHasSource = activePicSources.some(c => Boolean(c.getAttribute('srcset')?.trim()));
        if (!originalSrc?.trim() && !originalSrcset?.trim() && !pictureHasSource) {
            return;
        }
        const candidateOriginMap = new Map<string, string>();
        if (picture && pictureHasSource) {
            const picMap = pictureCandidateOrigins.get(picture);
            if (picMap) {
                picMap.forEach((raw, key) => candidateOriginMap.set(key, raw));
            }
        }

        const originalCandidates: string[] = [];
        if (originalSrc) originalCandidates.push(originalSrc);
        if (originalSrcset) originalCandidates.push(...parseSrcset(originalSrcset).map(c => c.url));
        if (picture && pictureHasSource) {
            const sourceMap = pictureSourcesMeta.get(picture);
            for (const sEl of activePicSources) {
                const meta = sourceMap?.get(sEl);
                if (meta) originalCandidates.push(...meta.candidates);
            }
        }

        const hasRemote = originalCandidates.some(c => isRemoteImageSource(c));
        if (hasRemote) {
            img.referrerPolicy = 'no-referrer';
        }

        let attributeChanged = false;
        if (originalSrcset) {
            const parsedSrcset = parseSrcset(originalSrcset);
            if (parsedSrcset.some(c => relativeImageSource(c.url))) {
                img.setAttribute(
                    'data-original-image-srcset',
                    parsedSrcset.map(({ url, descriptor }) => {
                        const safeUrl = relativeImageSource(url) ?? (isLocalFileURL(url) || isAbsoluteLocalImageSource(url) ? 'about:invalid' : url);
                        return descriptor ? `${safeUrl} ${descriptor}` : safeUrl;
                    }).join(', ')
                );
            }
            const rewrittenParts = parsedSrcset.map(({ url, descriptor }) => {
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

        // Capture Markdown-rule preset provenance BEFORE rewriting `src` / writing `data-original-image-source`
        // so an unused local fallback `src` paired with a remote 1x `srcset` never triggers `presetLocalProvenance` (W34-09).
        const presetAbsoluteLocal = img.dataset.chooseImageFolder === 'true';
        const presetOriginalPath = img.getAttribute('data-original-image-source') || '';
        const presetLocalProvenance = img.dataset.imageProvenance === 'local'
            || !!presetOriginalPath;

        if (originalSrc) {
            if (relativeImageSource(originalSrc)) img.setAttribute('data-original-image-source', originalSrc);
            const resolvedSource = constrainSVGImage(img, resolveImageSource(originalSrc, options));
            registerCandidateOrigin(candidateOriginMap, originalSrc, resolvedSource);
            if (resolvedSource !== originalSrc) {
                img.setAttribute('src', resolvedSource);
                attributeChanged = true;
            }
        }

        if (originalSrc && presetLocalProvenance) {
            // Retain local provenance for Markdown images already inlined to data: URLs before DOM pass (W8-06).
            registerCandidateOrigin(candidateOriginMap, presetOriginalPath || '/local', originalSrc);
            const currentResolved = img.getAttribute('src') || '';
            if (currentResolved && currentResolved !== originalSrc) {
                registerCandidateOrigin(candidateOriginMap, presetOriginalPath || '/local', currentResolved);
            }
        }
        // W34-09 & W35-12: Build the effective `<img>` candidate set per HTML image source selection
        // using the shared validated density/width parsers (`1x`, `1e0x`, `1.0x`, width `w`).
        const effectiveImgCandidates: string[] = [];
        if (originalSrcset) {
            const parsedOwn = parseSrcset(originalSrcset);
            const hasWidthDescriptor = parsedOwn.some(c => isValidSrcsetWidthDescriptor(c.descriptor));
            const has1xCandidate = parsedOwn.some(c => parseSrcsetDensityDescriptor(c.descriptor) === 1);
            effectiveImgCandidates.push(...parsedOwn.map(c => c.url));
            if (originalSrc && !hasWidthDescriptor && !has1xCandidate) {
                effectiveImgCandidates.push(originalSrc);
            }
        } else if (originalSrc) {
            effectiveImgCandidates.push(originalSrc);
        }
        const classifyCandidateGroup = (cands: string[]): { kind: 'resolved'; origin: string } | { kind: 'ambiguous' } => {
            if (cands.length === 0) return { kind: 'ambiguous' };
            if (cands.every(c => isLocalImageOrigin(c))) return { kind: 'resolved', origin: cands[0] };
            if (cands.every(c => isRemoteImageSource(c))) return { kind: 'resolved', origin: cands[0] };
            if (cands.every(c => /^data:/i.test(c))) return { kind: 'resolved', origin: cands[0] };
            return { kind: 'ambiguous' };
        };
        const imgEmptyCurrentSrcState = effectiveImgCandidates.length > 0
            ? classifyCandidateGroup(effectiveImgCandidates)
            : undefined;
        const imgOwnHasLocal = presetAbsoluteLocal || presetLocalProvenance || effectiveImgCandidates.some(c => isLocalImageOrigin(c));
        let pictureEmptyCurrentSrcState: { kind: 'resolved'; origin: string } | { kind: 'ambiguous' } | undefined;
        if (picture && img.parentElement === picture) {
            const sourceMap = pictureSourcesMeta.get(picture);
            if (sourceMap) {
                // W33-07 & R41 F-06: Accumulate reachable `<source>` candidates in document order
                // before `img` through the first unconditional usable source; include `img`'s
                // fallback candidates ONLY when no preceding unconditional source makes `img` unreachable.
                const reachableCandidates: string[] = [];
                let fallbackReachable = true;
                for (const child of Array.from(picture.children)) {
                    if (child === img) break;
                    if (child.tagName !== 'SOURCE') continue;
                    const meta = sourceMap.get(child);
                    if (!meta || meta.inactive || meta.candidates.length === 0) continue;
                    reachableCandidates.push(...meta.candidates);
                    if (!meta.conditional) {
                        fallbackReachable = false;
                        break;
                    }
                }
                if (fallbackReachable) {
                    reachableCandidates.push(...effectiveImgCandidates);
                }
                if (reachableCandidates.length > 0) {
                    pictureEmptyCurrentSrcState = classifyCandidateGroup(reachableCandidates);
                }
            }
        }

        attachRenderedImageLifecycle(img, {
            originalSrc,
            originalSrcset,
            presetAbsoluteLocal,
            presetLocalProvenance,
            presetOriginalPath,
            candidateOriginMap,
            imgOwnCandidates: effectiveImgCandidates,
            imgOwnHasLocal,
            canChooseImageFolder,
            attributeChanged,
            hasPicture: pictureHasSource,
            pictureEmptyCurrentSrcState,
            imgEmptyCurrentSrcState,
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

        const isLocalSvgHref = isLocalImageOrigin(rawHref);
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
            if (isAuthorHiddenElement(svgImg, shellElementById('markdown-preview'), { includeAriaHidden: false })) {
                return;
            }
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

let fontSizeRevision = 0;
let contentsSideRevision = 0;
let nativeToolbarWidthRevision = 0;

window.exportHTML = exportDocumentHTML;
window.exportHTMLPackage = exportDocumentHTMLPackage;
window.setNativeToolbarWidth = function (width: number | null) {
    ++nativeToolbarWidthRevision;
    setNativeToolbarWidth(width);
};

window.setContentsSide = function (side: string) {
    ++contentsSideRevision;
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

function applyRootFontSize(outputDiv: HTMLElement, px: number): void {
    if (!Number.isFinite(px)) return;
    const clamped = Math.max(8, Math.min(48, px));
    outputDiv.style.fontSize = clamped + 'px';
    outputDiv.style.setProperty('--source-font-size', clamped + 'px');
}

function ensureShellComponents(): void {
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
        try {
            toc = new TableOfContents('toc-container');
            toc.setLinkNavigator(navigateTocTarget);
        } catch {
            logToSwift('JS Warning: TOC initialization failed');
        }
    } else {
        toc.setLinkNavigator(navigateTocTarget);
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
    }
    if (!helpOverlay) {
        try {
            helpOverlay = new HelpOverlay();
        } catch {
            logToSwift('JS Warning: HelpOverlay initialization failed');
        }
    }
    const collapseSlot = shellElementById('collapse-btn-container');
    if (!blockquoteCollapse || !collapseSlot?.contains(collapseSlot.querySelector('.blockquote-collapse-toggle'))) {
        blockquoteCollapse = null;
        try {
            blockquoteCollapse = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        } catch {
            logToSwift('JS Warning: BlockquoteCollapse initialization failed');
        }
    }
}

/** Shared shell initialization for both Preview and Source View so direct Source opens stay consistent. */
function initializeShell(
    options: RenderOptions,
    outputDiv: HTMLElement,
    revs?: { startFontSizeRev?: number; startContentsSideRev?: number; startNativeToolbarWidthRev?: number }
): boolean {
    if (options.fontSize && (revs?.startFontSizeRev === undefined || fontSizeRevision === revs.startFontSizeRev)) {
        applyRootFontSize(outputDiv, options.fontSize);
    }
    if (options.nativeToolbarWidth !== undefined && (revs?.startNativeToolbarWidthRev === undefined || nativeToolbarWidthRevision === revs.startNativeToolbarWidthRev)) {
        setNativeToolbarWidth(options.nativeToolbarWidth);
    }

    currentContext = options.context ?? currentContext ?? 'app';
    window.__fluxContext = currentContext;
    document.documentElement.setAttribute('data-context', currentContext);
    document.documentElement.setAttribute('data-can-open-in-host-app', options.canOpenInHostApp === false ? 'false' : 'true');
    if (options.isFileBacked !== undefined) {
        document.documentElement.setAttribute('data-file-backed', options.isFileBacked ? 'true' : 'false');
    } else if (!document.documentElement.hasAttribute('data-file-backed')) {
        document.documentElement.setAttribute('data-file-backed', 'true');
    }
    // Compact Finder panes force #search-container and toolbar chrome hidden in CSS; clear any
    // prior Find or Help session on entry (W21-18, W31-17).
    if (currentContext === 'finder') {
        searchUI?.hide({ restoreFocus: false });
        searchEngine?.clear();
        helpOverlay?.resetForDocumentSurface();
    }

    if (options.contentsSide !== undefined && (revs?.startContentsSideRev === undefined || contentsSideRevision === revs.startContentsSideRev)) {
        const normalized = options.contentsSide === 'left' ? 'left' : 'right';
        if (document.documentElement.dataset.tocSide !== normalized) {
            const anchor = captureReadingAnchor();
            document.documentElement.dataset.tocSide = normalized;
            if (toc?.isMounted()) toc.updateLayout();
            updateReadingControlsLayout();
            restoreReadingAnchor(anchor);
        }
    }

    if (options.uiLanguage !== undefined) {
        window.__fluxLang = options.uiLanguage === 'system' ? undefined : options.uiLanguage;
    }
    const interfaceIsRtl = applyInterfaceDirection();

    ensureShellComponents();
    searchUI?.refreshLabels();
    helpOverlay?.refreshLanguage();
    refreshErrorFeedbackLanguage();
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
    const effectiveContext: 'quicklook' | 'app' | 'finder' = options.context ?? currentContext ?? 'app';
    const followCapable = effectiveContext === 'quicklook' && options.followFile === true && options.format !== 'tsv';
    const outputRoot = shellElementById('markdown-preview');
    const documentIdentity = resolveRenderDocumentIdentity(effectiveContext, options, outputRoot, {
        allowFollowSessionReuse: true,
        allocateNew: false,
    });
    const sameDocument = !!documentIdentity && renderedDocumentIdentity !== undefined && renderedDocumentIdentity === documentIdentity && renderedViewMode === 'preview';
    const base = followSnapshot;
    if (!followCapable || !sameDocument || renderStatus !== 'completed' || isFeedbackCommitPending() ||
        (outputRoot && followFile && !followFile.owns(outputRoot)) ||
        followFile?.status().active !== true || !base ||
        base.text.length !== options.followAppendBase || base.key !== followKey(options, effectiveContext) ||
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
        options: { ...options, context: effectiveContext, prevContent: base.text, followAppendBase: undefined },
        preflightImageSig,
    };
}

let nextAnonymousDocumentIdentitySeq = 0;

/**
 * Computes a document identity for same-document comparison and local reading state.
 * When neither native identity (`documentId` / `documentGeneration`) nor file location
 * (`baseUrl` / `filename`) is supplied, allocates a unique per-render epoch so distinct
 * metadata-less renders never alias onto a shared `app:/` identity (R53 W-03).
 */
function resolveRenderDocumentIdentity(
    effectiveContext: 'quicklook' | 'app' | 'finder',
    options: RenderOptions,
    outputRoot: HTMLElement | null,
    mode: { allowFollowSessionReuse: boolean; allocateNew: boolean }
): string {
    if (options.documentId) return options.documentId;
    if (options.documentGeneration) return options.documentGeneration;
    const baseUrl = (options.baseUrl || '').trim();
    const filename = (options.filename || '').trim();
    if (baseUrl || filename) {
        return `${effectiveContext}:${baseUrl}/${filename}`;
    }
    if (
        mode.allowFollowSessionReuse
        && effectiveContext === 'quicklook'
        && options.followFile === true
        && options.format !== 'tsv'
        && renderedViewMode === 'preview'
        && !!outputRoot
        && followFile?.owns(outputRoot) === true
        && renderedDocumentIdentity?.startsWith('quicklook:follow-session:')
    ) {
        return renderedDocumentIdentity;
    }
    if (!mode.allocateNew) {
        return '';
    }
    if (effectiveContext === 'quicklook' && options.followFile === true && options.format !== 'tsv') {
        return `quicklook:follow-session:${++nextAnonymousDocumentIdentitySeq}`;
    }
    return `${effectiveContext}:anonymous:${++nextAnonymousDocumentIdentitySeq}`;
}

async function renderMarkdownImpl(
    text: string,
    options: RenderOptions = {},
    preflightImageSig?: string,
    previousActiveRenderPromise?: Promise<RenderResult>
): Promise<RenderResult> {
    // Resolve effective context once before preflight/mode/selection/engine decisions (W22-04).
    const effectiveContext: 'quicklook' | 'app' | 'finder' = options.context ?? currentContext ?? 'app';
    const followCapable = effectiveContext === 'quicklook' && options.followFile === true && options.format !== 'tsv';
    const outputRoot = shellElementById('markdown-preview');
    const documentIdentity = resolveRenderDocumentIdentity(effectiveContext, options, outputRoot, {
        allowFollowSessionReuse: true,
        allocateNew: true,
    });
    const sameDocument = renderedDocumentIdentity !== undefined && renderedDocumentIdentity === documentIdentity && renderedViewMode === 'preview';
    const protectSelection = effectiveContext === 'quicklook' && currentContext === 'quicklook' &&
        sameDocument && options.format !== 'tsv';
    if (!protectSelection) {
        document.documentElement.dataset.followControl = String(followCapable);
    }
    const startFeedbackEpoch = feedbackEpoch;
    const inheritedActiveRender = (
        activePendingDeferredRender
        && !activePendingDeferredRender.committed
        && activePendingDeferredRender.supersededLiveRender === false
        && activePendingDeferredRender.previousActiveRender
    ) ? activePendingDeferredRender.previousActiveRender : previousActiveRenderPromise;
    const livePublishedPending = (
        (!activePendingDeferredRender || activePendingDeferredRender.supersededLiveRender === false)
        && renderStatus === 'pending'
        && committedDomGeneration === renderGeneration
        && renderGeneration > 0
    );
    const targetFeedbackGen = options.documentGeneration || pendingFeedbackGeneration() || feedbackGeneration();
    let deferredEntry: PendingDeferredRender | null = null;
    const prepSeq = ++nextRenderPrepSeq;
    const previousSurface = capturePublishedSurfaceBeforePreCommit();
    const wasFollowing = followSnapshot !== undefined;
    const followingAtStart = sameDocument && followCapable && followFile?.status().active === true;

    const finalizePrintBeforeDomMutation = (): void => {
        // W27-05 & W30-04: Undo in-place print-only DOM mutations (expanded YAML frontmatter,
        // grouped math headings, detached diff markers) immediately BEFORE mutating or replacing
        // `#markdown-preview`, while keeping full print restores intact if a selection-protected
        // replacement is cancelled before commit!
        if (isPrintingActive) {
            isMutatingForPrint = true;
            try {
                restoreMathPrint?.();
                restoreFrontMatterPrint?.();
                restoreUiControlsPrint?.();
                restoreDiffPrint?.();
            } finally {
                isMutatingForPrint = false;
            }
        }
        discardStalePrintRestores();
        clearProgressiveAnchorState();
        deferredSearchRefresh = null;
        selectionPendingSearchRefresh = null;
    };

    // W26-02 & W30-01: When an earlier same-document progressive render A has already published
    // its first slice (`committedDomGeneration === renderGeneration && renderStatus === 'pending'`)
    // and a selection-protected replacement B arrives (with or without an active selection yet),
    // keep A's live generation running uninterrupted while B prepares offscreen (selection waits,
    // Markdown parse, MathJax) and only advance `renderGeneration` / abort A atomically at DOM
    // commit! Cancelling B at any point before commit lets A finish all remaining slices cleanly.
    const deferLiveGenerationBump = protectSelection && !!outputRoot && livePublishedPending;
    const liveGenAtStart = renderGeneration;

    const rawRequestedTheme = options.theme || 'default';
    if (options.appearanceMode === 'system' || rawRequestedTheme === 'system') {
        requestedThemeMode = 'system';
    } else if (options.appearanceMode === 'dark' || rawRequestedTheme === 'dark') {
        requestedThemeMode = 'dark';
    } else {
        requestedThemeMode = 'light';
    }
    ensureSystemColorSchemeListener();

    let requestedTheme = rawRequestedTheme;
    if (requestedTheme === 'system') {
        requestedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default';
    } else if (requestedTheme === 'light') {
        requestedTheme = 'default';
    }
    const startFontSizeRev = fontSizeRevision;
    const startContentsSideRev = contentsSideRevision;
    const startNativeToolbarWidthRev = nativeToolbarWidthRevision;
    const startCopyFormatRev = defaultCopyFormatRevision;

    let callId: number;
    let promotedToLiveGeneration: boolean;
    let startThemeRev: number;
    let renderSignal: AbortSignal;
    let preservedReading: ReturnType<typeof beginReadingRender> | undefined;

    if (deferLiveGenerationBump) {
        if (activePendingDeferredRender) {
            // W33-01: Rebind any theme refresh chained onto the superseded unpromoted request B
            // back to surviving live render A BEFORE installing replacement C.
            if (activePendingDeferredRender.supersededLiveRender === false) {
                cancelUnpromotedDeferredRender(activePendingDeferredRender);
            } else {
                activePendingDeferredRender.cancelled = true;
                activePendingDeferredRender.abortWait.abort();
                activePendingDeferredRender = null;
            }
        }
        callId = liveGenAtStart;
        promotedToLiveGeneration = false;
        startThemeRev = themeRevision;
        deferredEntry = {
            callId: liveGenAtStart,
            targetFeedbackGen,
            previousSurface,
            cancelled: false,
            committed: false,
            abortWait: new AbortController(),
            restoreReading: false,
            supersededLiveRender: false,
            expectedLiveGen: liveGenAtStart,
            previousActiveRender: inheritedActiveRender,
        };
        activePendingDeferredRender = deferredEntry;
        renderSignal = deferredEntry.abortWait.signal;
    } else {
        // W29-03 & W30-04: For selection-protected same-document replacements, retain the published
        // Follow controller, snapshot, print restores, progressive anchor state, and Diagram Focus
        // until the replacement actually commits so cancelling before commit leaves A intact.
        if (!protectSelection) {
            if (!followCapable || !sameDocument || (outputRoot && followFile && !followFile.owns(outputRoot))) {
                followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
            }
            finalizePrintBeforeDomMutation();
            hideLinkOpenFailureNotice();
            closeDiagramFocus({ restoreState: false });
        }
        if (activePendingDeferredRender) {
            activePendingDeferredRender.cancelled = true;
            activePendingDeferredRender.abortWait.abort();
            activePendingDeferredRender = null;
        }
        preservedReading = beginReadingRender(options.documentId, { preserveScroll: followingAtStart, localIdentity: documentIdentity });
        callId = ++renderGeneration;
        promotedToLiveGeneration = true;
        currentThemeRefreshOwnerRender = null;
        currentThemeRefresh = Promise.resolve();
        currentThemeRefreshGen = callId;
        startThemeRev = ++themeRevision;
        abortActiveWork(true);
        renderSignal = activeRenderAbort.signal;
        abortStaleExportWaits();
        renderStatus = 'pending';
        lastThemeReconcileFailed = false;
        renderFailedOnlyDueToTheme = false;
        themeFailedRenderGeneration = null;
        renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
        renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
        if (protectSelection) {
            deferredEntry = {
                callId,
                targetFeedbackGen,
                previousSurface,
                cancelled: false,
                committed: false,
                abortWait: new AbortController(),
                restoreReading: true,
                supersededLiveRender: true,
            };
            activePendingDeferredRender = deferredEntry;
        }
    }

    const isCurrent = () =>
        (promotedToLiveGeneration ? callId === renderGeneration : liveGenAtStart === renderGeneration)
        && startFeedbackEpoch === feedbackEpoch
        && !(deferredEntry?.cancelled === true);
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
        const safe = await waitForSafeCommit(outputRoot, isCurrent, deferredEntry?.abortWait.signal);
        if (!safe || !isCurrent()) return;
        // W27-02: Preserve connected diagram actions/notices belonging to the still-published
        // generation until the replacement DOM actually commits (only prune detached hosts here).
        pruneDiagramActions();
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
        if (!promotedToLiveGeneration) {
            promotedToLiveGeneration = true;
            callId = ++renderGeneration;
            if (deferredEntry) {
                deferredEntry.callId = callId;
                deferredEntry.supersededLiveRender = true;
                deferredEntry.committed = true;
                if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
            }
            abortActiveWork(true);
            abortStaleExportWaits();
        }
        renderStatus = 'failed';
        renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
        renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
        committedDomGeneration = 0;
        pendingProgressiveDirection = 'none';
        abortReadingRender();
        logToSwift('JS Error: markdown-preview element not found');
        return;
    }

    // W29-04: For selection-protected same-document replacements, stage document-specific shell
    // mutations (base URL, code theme, language, font size, theme, host-app capability, large-doc
    // flag) until DOM commit so cancelling before commit leaves the visible document A untouched,
    // while preserving any independent user updates that arrived while B was pending.
    let interfaceIsRtl = false;
    let currentTheme: string = requestedTheme;
    let mermaidTheme: 'dark' | 'default' = currentTheme === 'dark' ? 'dark' : 'default';
    let renderedDiagramThemeRev = themeRevision;

    const promoteDeferredLiveRender = (): void => {
        if (promotedToLiveGeneration) return;
        promotedToLiveGeneration = true;
        callId = ++renderGeneration;
        currentThemeRefreshOwnerRender = null;
        currentThemeRefresh = Promise.resolve();
        currentThemeRefreshGen = callId;
        const resolvedCommitTheme = themeRevision === startThemeRev ? requestedTheme : activeTheme;
        requestedTheme = resolvedCommitTheme;
        currentTheme = resolvedCommitTheme;
        activeTheme = resolvedCommitTheme === 'dark' ? 'dark' : 'default';
        startThemeRev = ++themeRevision;
        renderedDiagramThemeRev = startThemeRev;
        // R44 F-05: Swap to fresh abort controllers and notify waiters bound to this deferred
        // entry BEFORE aborting render A's old controllers so B's own completion/export waiters
        // rebind to B's new generation/signals instead of rejecting on A's supersession.
        const prevThemeAbort = activeThemeAbort;
        const prevRenderAbort = activeRenderAbort;
        const prevExportAbort = activeExportAbort;
        activeThemeAbort = new AbortController();
        activeRenderAbort = new AbortController();
        activeExportAbort = new AbortController();
        renderSignal = activeRenderAbort.signal;
        if (deferredEntry) {
            deferredEntry.callId = callId;
            deferredEntry.supersededLiveRender = true;
            deferredEntry.restoreReading = true;
            deferredEntry.promotedGeneration = callId;
            deferredEntry.promotedThemeRev = startThemeRev;
            deferredEntry.promotedRenderSignal = activeRenderAbort.signal;
            deferredEntry.promotedExportSignal = activeExportAbort.signal;
            const callbacks = deferredEntry.onPromoted?.splice(0) ?? [];
            for (const cb of callbacks) cb();
        }
        prevThemeAbort.abort();
        prevRenderAbort.abort();
        prevExportAbort.abort();
        preservedReading = beginReadingRender(options.documentId, {
            preserveScroll: followingAtStart,
            localIdentity: documentIdentity,
        });
        renderStatus = 'pending';
        lastThemeReconcileFailed = false;
        renderFailedOnlyDueToTheme = false;
        themeFailedRenderGeneration = null;
        renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
        renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
    };

    const commitShellSettingsForCurrentRender = (): void => {
        applyCodeTheme(options.codeHighlightTheme || 'default');
        syncDocumentBaseUrl(options.baseUrl);
        interfaceIsRtl = initializeShell(options, outputDiv, {
            startFontSizeRev,
            startContentsSideRev,
            startNativeToolbarWidthRev,
        });
        if (themeRevision === startThemeRev) {
            currentTheme = requestedTheme;
            activeTheme = currentTheme === 'dark' ? 'dark' : 'default';
        } else {
            currentTheme = activeTheme;
        }
        mermaidTheme = currentTheme === 'dark' ? 'dark' : 'default';
        renderedDiagramThemeRev = themeRevision;
        document.documentElement.setAttribute('data-theme', currentTheme);
        document.documentElement.dataset.largeDocument = String(options.format !== 'tsv' && text.length > LARGE_DOCUMENT_CHARS);
        document.documentElement.dataset.followControl = String(followCapable);
    };

    if (protectSelection) {
        ensureShellComponents();
        const stagedLang = options.uiLanguage !== undefined
            ? (options.uiLanguage === 'system' ? undefined : options.uiLanguage)
            : window.__fluxLang;
        interfaceIsRtl = currentRendererLanguage(stagedLang) === 'ar';
        currentTheme = themeRevision === startThemeRev ? requestedTheme : activeTheme;
        mermaidTheme = currentTheme === 'dark' ? 'dark' : 'default';
    } else {
        commitShellSettingsForCurrentRender();
    }

    let releaseFollowCommit: (() => void) | undefined;
    try {
        lastTsvLimited = false;
        lastTsvTruncated = false;
        if (options.format === 'tsv') {
            if (protectSelection) {
                promoteDeferredLiveRender();
                finalizePrintBeforeDomMutation();
                hideLinkOpenFailureNotice();
                closeDiagramFocus({ restoreState: false });
                if (!followCapable || !sameDocument || (outputDiv && followFile && !followFile.owns(outputDiv))) {
                    followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
                }
                commitShellSettingsForCurrentRender();
            }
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
            // Commit preview mode, copy format, and TSV format together with DOM replacement (W23-10).
            if (deferredEntry) {
                deferredEntry.committed = true;
                if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
            }
            setActiveSourceSnapshot(null);
            setActiveFrontMatterSnapshot(null);
            lastFrontMatterTruncated = false;
            outputDiv.classList.remove('source-mode');
            setViewModeAttribute('preview');
            if (defaultCopyFormatRevision === startCopyFormatRev) {
                currentDefaultCopyFormat = options.defaultCopyFormat === 'markdown' || options.defaultCopyFormat === 'plain-text'
                    ? options.defaultCopyFormat : 'rich-text';
            }
            document.documentElement.setAttribute('data-document-format', 'tsv');
            searchEngine?.clear();
            const rendered = renderTSVTable(text, options.isTruncated === true);
            lastTsvLimited = rendered.result.limited;
            lastTsvTruncated = rendered.result.truncated;
            outputDiv.innerHTML = '';
            outputDiv.appendChild(rendered.element);
            outputDiv.setAttribute('dir', 'ltr');
            ++publishedSurfaceId;
            committedDomGeneration = callId;
            pendingProgressiveDirection = 'none';
            pruneDisconnectedDiffMarks(outputDiv);
            hideLinkStatusBar();
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, undefined, options.renderVersion);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.setInitialState(false);
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            readingStatus?.render(text, options.filename);
            updateReadingControlsLayout();
            toc?.render([]);
            clearDiagramThemeRefreshCache();
            finishReadingRender(options.readingState, preservedReading, sameDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            lastCommittedTheme = activeTheme;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
            logToSwift(`[renderMarkdown:${callId}] TSV rendered rows=${rendered.result.rows.length} columns=${rendered.result.columns}`);
            return;
        }
        const windowLine = options.sourceLineStart ?? 0;
        const unknownLineOffset = options.sourceLineStartUnknown === true;
        const suppressFrontMatter = windowLine > 0 || options.windowStartsAfterByteZero === true || unknownLineOffset;
        // W29-08: Strip one leading UTF-8 BOM (U+FEFF) at the known document start so frontmatter
        // delimiters (`---`) and first-line headings (`# Header`) parse identically to BOM-free files.
        const strippedLeadingBom = !suppressFrontMatter && text.startsWith('\uFEFF') ? 1 : 0;
        const parseText = strippedLeadingBom ? text.slice(1) : text;
        const fm = suppressFrontMatter ? { yaml: null, body: parseText, closingLine: undefined } : extractFrontMatter(parseText);
        const { yaml, body } = fm;
        const sourceLineOffset = windowLine + (body.length === 0 && fm.closingLine !== undefined
            ? fm.closingLine
            : parseText.slice(0, parseText.length - body.length).split(/\r\n|\r|\n/).length - 1);
        const frontMatterEndLine = fm.closingLine ?? sourceLineOffset;
        const frontMatterRendered = yaml ? renderFrontMatterHtmlDetailed(yaml) : null;
        const frontMatterHtml = frontMatterRendered
            ? `<div data-source-line="1" data-source-line-end="${frontMatterEndLine}">${frontMatterRendered.html}</div>`
            : '';

        const typstSources = new Map<string, string>();
        const typstTokenPrefix = `t-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}-`;
        const alertTitleIds = new Map<string, { type: string; customTitle?: string }>();
        const alertTokenPrefix = `a-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}-`;
        const footnoteToken = `fn-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}`;
        const sourceOwnerToken = `src-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}`;
        const imageAltProseIds = new Map<string, string>();
        const imageAltTokenPrefix = `ia-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}-`;
        const parser = buildMd(
            options.enableTypst !== false,
            typstSources,
            typstTokenPrefix,
            alertTitleIds,
            alertTokenPrefix,
            footnoteToken,
            imageAltProseIds,
            imageAltTokenPrefix,
            sourceOwnerToken
        );
        const largePreview = effectiveContext === 'quicklook' && body.length > LARGE_DOCUMENT_CHARS;
        if (options.enableEmoji !== false) parser.use(largePreview ? largePreviewEmoji : emoji);
        const enableTypst = options.enableTypst !== false;
        const mathNamespace = `fxeq-${prepSeq}-${Array.from(crypto.getRandomValues(new Uint32Array(2))).join('-')}`;
        const mathSources = installMathSyntax(parser, mathNamespace);

        const renderBody = body;

        const showLineNumbers = options.showLineNumbers !== false;

        installSourceRuleWrappers(parser);
        const prefix = text.slice(0, strippedLeadingBom + (parseText.length - body.length));
        const key = followKey(options, effectiveContext);
        const pendingFollowActive = pendingQuickLookFollow !== null
            && pendingQuickLookFollow.feedbackEpoch === startFeedbackEpoch
            && pendingQuickLookFollow.enabled === true;
        const following = followCapable && (followFile ? followFile.status().active === true : pendingFollowActive);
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
            sourceOwnerToken,
            references: {} as Record<string, unknown>,
            abbreviations: undefined as Record<string, string> | undefined,
            headingSlugs: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.slug ?? heading.id)),
            headingDomIds: new Set(seed?.headings.filter(heading => heading.line < lineOffset).map(heading => heading.id)),
            headingUnicodeSlugs: new Set(
                seed?.headings
                    .filter(heading => heading.line < lineOffset)
                    .map(heading => heading.consumedUnicodeSlug ?? heading.unicodeSlug)
                    .filter((slug): slug is string => !!slug)
            ),
            explicitHtmlIds: new Set(seed?.explicitIds?.filter(entry => entry.line < lineOffset).map(entry => entry.id)),
            scannedExplicitIds: [] as Array<{ line: number; id: string }>,
            footnotes: undefined as unknown,
            relocatedFootnoteDefSpans: [] as RelocatedFootnoteSpan[],
            mathmlBlocks: [] as MathMLBlockEntry[],
        });
        let previous = following
            ? reusableSnapshot(text, key, prefix, imageSig, options.renderVersion, activeTheme, outputDiv)
            : undefined;
        // W31-03: Preserve the retained prefix's actual rendered theme at reuse-decision time so a
        // theme switch arriving during async MathJax still refreshes retained prefix diagrams.
        const retainedPrefixTheme = previous?.renderedTheme;
        let tailSource = '';
        let environment = parseEnvironment(sourceLineOffset);
        let tokens: ReturnType<typeof parser.parse> = [];
        if (previous) {
            tailSource = text.slice(previous.restart.offset);
            environment = parseEnvironment(previous.restart.line, previous);
            tokens = parser.parse(tailSource, environment);
            // Fall back to a fresh full parse if any incoming heading ID/slug or authored HTML ID
            // in the appended tail collides with a retained heading OR a retained diagram/DOM ID
            // (such as Graphviz `flux-gv-1-node1` or Mermaid SVG IDs) (W17-03, W22-05).
            const retainedIds = new Set<string>();
            const retainedUnicodeSlugs = new Set<string>();
            for (const heading of previous.headings) {
                if (heading.line < previous.restart.line) {
                    retainedIds.add(heading.id);
                    if (heading.slug) retainedIds.add(heading.slug);
                    const uSlug = heading.consumedUnicodeSlug ?? heading.unicodeSlug;
                    if (uSlug) retainedUnicodeSlugs.add(uSlug);
                }
            }
            const cutEl = blockElement(outputDiv, previous.restart.line + 1, true);
            const collectSubtreeIds = (el: Element) => {
                if (el.id) retainedIds.add(el.id);
                const rootUSlug = el.getAttribute('data-heading-unicode-slug');
                if (rootUSlug) retainedUnicodeSlugs.add(rootUSlug);
                el.querySelectorAll('[id]').forEach(n => {
                    const id = n.getAttribute('id');
                    if (id) retainedIds.add(id);
                });
                el.querySelectorAll('[data-heading-unicode-slug]').forEach(n => {
                    const u = n.getAttribute('data-heading-unicode-slug');
                    if (u) retainedUnicodeSlugs.add(u);
                });
            };
            if (cutEl) {
                for (let node = outputDiv.firstChild; node; node = node.nextSibling) {
                    if (node.nodeType !== 1) continue;
                    const child = node as Element;
                    collectSubtreeIds(child);
                    if (child === cutEl) break;
                }
                const focused = focusedDiagramHostForRoot(outputDiv);
                if (focused && !outputDiv.contains(focused)) {
                    collectSubtreeIds(focused);
                }
            }
            const incomingTailIds: string[] = (environment.scannedExplicitIds || []).map(entry => entry.id);
            const incomingUnicodeSlugs: string[] = [];
            for (const tok of tokens) {
                if (tok.type === 'heading_open') {
                    const hid = tok.attrGet('id');
                    const hslug = (tok.meta as { rawHeadingSlug?: string } | null)?.rawHeadingSlug ?? tok.attrGet('data-heading-slug');
                    const huslug = (tok.meta as { unicodeHeadingSlug?: string } | null)?.unicodeHeadingSlug ?? tok.attrGet('data-heading-unicode-slug');
                    if (hid) incomingTailIds.push(hid);
                    if (hslug) incomingTailIds.push(hslug);
                    if (huslug) incomingUnicodeSlugs.push(huslug);
                }
            }
            const tailIdConflicts = incomingTailIds.some(id => retainedIds.has(id) || retainedUnicodeSlugs.has(id))
                || incomingUnicodeSlugs.some(slug => retainedUnicodeSlugs.has(slug) || retainedIds.has(slug));
            if (hasDefinitions(environment) || tailIdConflicts) previous = undefined;
        }
        if (!previous) {
            environment = parseEnvironment(sourceLineOffset);
            tokens = parser.parse(renderBody, environment);
        }
        const headingLines: number[] = [];
        const headingSlugsList: Array<string | undefined> = [];
        const headingUnicodeSlugsList: Array<string | undefined> = [];
        const headingConsumedUnicodeSlugsList: Array<string | undefined> = [];
        for (const token of tokens) {
            if (token.type === 'heading_open') {
                headingLines.push(token.map?.[0] ?? 0);
                const rawHeadingSlug = (token.meta as { rawHeadingSlug?: string } | null)?.rawHeadingSlug;
                const unicodeHeadingSlug = (token.meta as { unicodeHeadingSlug?: string } | null)?.unicodeHeadingSlug;
                const consumedUnicodeSlug = (token.meta as { consumedUnicodeSlug?: string } | null)?.consumedUnicodeSlug;
                headingSlugsList.push(rawHeadingSlug ?? token.attrGet('data-heading-slug') ?? token.attrGet('id') ?? undefined);
                headingUnicodeSlugsList.push(unicodeHeadingSlug ?? token.attrGet('data-heading-unicode-slug') ?? undefined);
                headingConsumedUnicodeSlugsList.push(consumedUnicodeSlug ?? unicodeHeadingSlug ?? token.attrGet('data-heading-unicode-slug') ?? undefined);
            }
        }
        const parsedHeadings = extractHeadings(tokens).map((heading, index) => ({
            line: headingLines[index],
            level: heading.level,
            text: heading.text,
            id: heading.id,
            slug: headingSlugsList[index],
            unicodeSlug: headingUnicodeSlugsList[index],
            consumedUnicodeSlug: headingConsumedUnicodeSlugsList[index],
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
            options.progressive !== false && !previous && !(following && wasFollowing)
            && !mathSources.length && !environment.mathmlBlocks.length && !environment.footnotes;
        const batches = canBatch ? quickLookTokenBatches(tokens, following) : [];
        const markOwnedFrontMatterFallback = (container: ParentNode): void => {
            if (!frontMatterRendered) return;
            // W34-08: Mark renderer-generated front matter by WeakSet ownership so authored
            // HTML elements carrying `.front-matter-card` / `.yaml-frontmatter` classes are
            // preserved in incremental Follow RTL direction detection.
            const fmWrapper = container.querySelector('div[data-source-line="1"]');
            if (fmWrapper && (fmWrapper.querySelector(':scope > table.yaml-frontmatter') || fmWrapper.querySelector(':scope > pre.hljs'))) {
                markRendererOwned(fmWrapper, 'frontmatter-card');
                markRendererOwned(fmWrapper, 'source-range');
            }
            if (!frontMatterRendered.truncated) return;
            const fmPre = container.querySelector('div[data-source-line="1"] > pre[data-frontmatter-truncated="true"]');
            if (fmPre) {
                markRendererOwned(fmPre, 'frontmatter-truncated');
                // W33-02: Bind the complete YAML front matter to the renderer-owned fallback PRE
                // BEFORE line-number decoration or block-copy snapshots the 64 KiB preview text.
                if (yaml !== null) {
                    recordPreSnapshot(fmPre, yaml);
                }
            }
        };
        // Single linear DOM pass over each sanitized fragment (avoiding repeated CSS attribute
        // selector scans across tens of thousands of elements on large documents) that binds all
        // renderer-owned WeakSet markers (source-range, typst-placeholder, alert-title, footnotes,
        // image alt prose) and strips every temporary/forged marker attribute.
        const markOwnedFragmentElements = (container: ParentNode): void => {
            const hasTypstSources = typstSources.size > 0;
            const hasAlertTitles = alertTitleIds.size > 0;
            const hasImageAltProse = imageAltProseIds.size > 0;
            const stack: Node[] = [];
            for (let child = container.firstChild; child; child = child.nextSibling) {
                if (child.nodeType === 1) stack.push(child);
            }
            while (stack.length > 0) {
                const el = stack.pop() as Element;
                if (el.attributes.length > 0) {
                    const srcTok = el.getAttribute('data-flux-src-token');
                    if (srcTok !== null) {
                        el.removeAttribute('data-flux-src-token');
                        if (srcTok === sourceOwnerToken) {
                            markRendererOwned(el, 'source-range');
                        }
                    }
                    const fnTok = el.getAttribute('data-flux-fn-token');
                    if (fnTok !== null) {
                        el.removeAttribute('data-flux-fn-token');
                        if (fnTok === footnoteToken) {
                            const tag = el.tagName;
                            if (tag === 'SECTION' && el.classList.contains('footnotes')) markRendererOwned(el, 'footnote-section');
                            else if (tag === 'LI' && el.classList.contains('footnote-item')) markRendererOwned(el, 'footnote-item');
                            else if (tag === 'SUP' && el.classList.contains('footnote-ref')) markRendererOwned(el, 'footnote-ref');
                            else if (tag === 'HR' && el.classList.contains('footnotes-sep')) markRendererOwned(el, 'footnote-sep');
                            else if (tag === 'A' && el.classList.contains('footnote-backref')) markRendererOwned(el, 'footnote-backref');
                        }
                    }
                    if (hasTypstSources && el.tagName === 'DIV' && el.classList.contains('typst-placeholder')) {
                        const tid = el.getAttribute('data-typst-id');
                        if (tid && typstSources.has(tid)) {
                            markRendererOwned(el, 'typst-placeholder');
                        }
                    }
                    if (hasAlertTitles && el.tagName === 'P' && el.classList.contains('markdown-alert-title')) {
                        const aid = el.getAttribute('data-flux-alert-id');
                        const meta = aid ? alertTitleIds.get(aid) : undefined;
                        if (meta) {
                            markRendererOwned(el, 'alert-title');
                            el.removeAttribute('data-flux-alert-id');
                            const alertBox = el.parentElement;
                            if (alertBox && alertBox.classList.contains('markdown-alert')) {
                                markOwnedGitHubAlert(alertBox, meta.type, meta.customTitle);
                            }
                        }
                    }
                    if (hasImageAltProse && el.tagName === 'IMG') {
                        const imgTokenId = el.getAttribute('data-flux-img-alt-id');
                        if (imgTokenId !== null) {
                            el.removeAttribute('data-flux-img-alt-id');
                            if (imageAltProseIds.has(imgTokenId)) {
                                rememberImageAltProse(el, imageAltProseIds.get(imgTokenId)!);
                            }
                        }
                    }
                }
                for (let child = el.firstChild; child; child = child.nextSibling) {
                    if (child.nodeType === 1) stack.push(child);
                }
            }
        };
        const renderBatch = (index: number) => {
            const { start, end } = batches[index];
            const html = parser.renderer.render(tokens.slice(start, end), parser.options, environment);
            const frag = sanitizeDocumentFragment((start === 0 ? frontMatterHtml : '') + html);
            markOwnedFragmentElements(frag);
            // Register truncated frontmatter ownership in whichever batch actually mounts token 0
            // (including the final batch under tail-first Follow batching — W26-03).
            if (start === 0) markOwnedFrontMatterFallback(frag);
            return frag;
        };
        if (batches.length && !firstElementChildFast(outputDiv)) {
            await nextTask();
            if (!isCurrent()) return;
        }
        const documentFragment = batches.length ? renderBatch(0) : (() => {
            const frag = sanitizeDocumentFragment((previous ? '' : frontMatterHtml) + parser.renderer.render(tokens, parser.options, environment));
            markOwnedFragmentElements(frag);
            if (!previous) markOwnedFrontMatterFallback(frag);
            return frag;
        })();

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
        // already uses `fn1` / `fnref1`, updating both link directions atomically (W9-13, WR-08).
        // Scope strictly to renderer-owned footnote nodes so an authored `<section class="footnotes">`
        // neither blocks real footnote ID remapping nor has its links altered.
        const footnoteSection = Array.from(documentFragment.querySelectorAll('section.footnotes'))
            .find(sec => isRendererOwned(sec, 'footnote-section')) ?? null;
        if (footnoteSection) {
            const fnItems = Array.from(footnoteSection.querySelectorAll<HTMLElement>('li.footnote-item[id]'))
                .filter(item => isRendererOwned(item, 'footnote-item'));
            const fnRefAnchors = Array.from(documentFragment.querySelectorAll<HTMLElement>('sup.footnote-ref'))
                .filter(sup => isRendererOwned(sup, 'footnote-ref'))
                .map(sup => sup.querySelector<HTMLAnchorElement>(':scope > a[id]'))
                .filter((a): a is HTMLAnchorElement => a !== null);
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
                for (const sup of Array.from(documentFragment.querySelectorAll<HTMLElement>('sup.footnote-ref'))) {
                    if (!isRendererOwned(sup, 'footnote-ref')) continue;
                    const refLink = sup.querySelector<HTMLAnchorElement>(':scope > a[href^="#"]');
                    if (!refLink) continue;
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
                    if (!isRendererOwned(backref, 'footnote-backref')) continue;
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
                // R46 F-04: Inspect the authored `<math>` element and its ancestors BEFORE replacing
                // it with a `.flux-math-source` holder so `<math style="display:none">` / `[hidden]`
                // preserves its visibility semantics and never triggers visible errors, Find matches,
                // or export blockers, while revealable disclosures (`<details>`, collapsed quotes) remain active.
                if (
                    isAuthorHiddenElement(math, null, { includeAriaHidden: false })
                    || (mathmlHost && isAuthorHiddenElement(mathmlHost, null, { includeAriaHidden: false }))
                ) {
                    if (mathmlHost) {
                        mathmlHost.replaceWith(math);
                    }
                    return;
                }
                const hostIdx = mathmlHost ? Number(mathmlHost.getAttribute('data-flux-mathml-idx')) : -1;
                const recorded = hostIdx >= 0 ? environment.mathmlBlocks[hostIdx] : undefined;
                const raw = recorded ? recorded.raw : math.outerHTML;
                const payload = math.outerHTML;
                const display = math.getAttribute('display') === 'block';
                const sourceBlock = (mathmlHost && !recorded?.isInline) ? mathmlHost : math.closest('[data-source-line]');
                const firstLine = recorded ? recorded.firstLine : Number(sourceBlock?.getAttribute('data-source-line') || 1);
                const lastLine = recorded
                    ? recorded.lastLine
                    : Math.max(firstLine, Number(sourceBlock?.getAttribute('data-source-line-end') || firstLine));
                const id = `${mathNamespace}-mml-${mathSources.length}`;
                mathSources.push({ id, kind: 'mathml', raw, payload, display, firstLine, lastLine });
                // R40 F-10: Keep phrasing elements (`<span>` with block styling) inside inline/paragraph
                // contexts so serialized/exported HTML never places a `<div>` inside `<p>`.
                const hostParent = (mathmlHost ?? math).parentElement;
                const inPhrasingContext = recorded?.isInline === true
                    || !!hostParent?.closest('p, h1, h2, h3, h4, h5, h6, span, a, em, strong, del, s, ins, mark, sub, sup, small, abbr, cite, q, b, i, u, dt, summary, legend, caption, label');
                const holder = document.createElement(display && !inPhrasingContext ? 'div' : 'span');
                holder.className = display && inPhrasingContext
                    ? 'flux-math-source flux-math-display-inline'
                    : 'flux-math-source';
                holder.dataset.mathId = id;
                if (mathmlHost) {
                    if (!recorded?.isInline) {
                        holder.setAttribute('data-source-line', String(firstLine));
                        holder.setAttribute('data-source-line-end', String(lastLine));
                    }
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
                const idx = Number(wrapper.getAttribute('data-flux-mathml-idx'));
                const recorded = Number.isInteger(idx) ? environment.mathmlBlocks[idx] : undefined;
                wrapper.removeAttribute('data-flux-mathml-idx');
                if (!recorded || recorded.isInline || !wrapper.hasAttribute('data-source-line')) {
                    wrapper.replaceWith(...Array.from(wrapper.childNodes));
                } else {
                    // R60 W-F08: Keep renderer-owned source-range wrapper around standalone `<math>`
                    // blocks when enhanced math is disabled so line navigation targets the formula
                    // while copied `<math>` markup stays free of renderer attributes.
                    wrapper.classList.add('flux-mathml-block');
                    markRendererOwned(wrapper, 'source-range');
                }
            });
        }
        tempDiv.appendChild(documentFragment);

        let pendingMathCssAction: { kind: 'set'; css: string } | { kind: 'clear' } | null = null;
        if (options.enableKatex !== false && mathSources.length) {
            // Filter out math sources whose placeholders never reached the DOM (e.g. unreferenced
            // footnote definitions pruned by markdown-it-footnote) BEFORE compiling with MathJax so
            // they neither consume equation numbers nor satisfy body `\eqref` links, and surface
            // ambiguous multi-match placeholders as explicit errors (W7-03).
            const placeholderCounts = new Map<string, HTMLElement[]>();
            const domOrderById = new Map<string, number>();
            let domOrderCounter = 0;
            for (const el of Array.from(tempDiv.querySelectorAll<HTMLElement>('[data-math-id]'))) {
                const mid = el.dataset.mathId;
                if (!mid) continue;
                if (!domOrderById.has(mid)) domOrderById.set(mid, domOrderCounter++);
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
                        if (isAuthorHiddenElement(dup, tempDiv, { includeAriaHidden: false })) continue;
                        dup.classList.add('math-error');
                        markRendererOwned(dup, 'error-node');
                        dup.setAttribute('data-math-failure', 'output');
                        if (!unknownLineOffset && source.firstLine > 0 && source.lastLine >= source.firstLine) {
                            dup.setAttribute('data-math-first', String(source.firstLine));
                            dup.setAttribute('data-math-last', String(source.lastLine));
                        }
                    }
                    continue;
                }
                // R43 F-03: Skip permanently author-hidden math placeholders (`hidden`, `display:none`,
                // `visibility:hidden`) so hidden syntax errors never create unreachable recovery controls
                // or block export, while keeping revealable collapsed quotes and `<details>` eligible.
                if (isAuthorHiddenElement(matches[0], tempDiv, { includeAriaHidden: false })) {
                    continue;
                }
                placeholders.set(source.id, matches[0]);
                activeMathSources.push(source);
            }
            // WR-08: Merge accepted TeX and MathML nodes strictly by original source line order
            // (with DOM document order tie-breaker for same-line items and unknown-line fallback)
            // BEFORE budget partitioning so earlier MathML or relocated footnotes are never
            // displaced by later TeX expressions.
            activeMathSources.sort((a, b) => {
                const aLine = a.firstLine > 0 ? a.firstLine : Number.MAX_SAFE_INTEGER;
                const bLine = b.firstLine > 0 ? b.firstLine : Number.MAX_SAFE_INTEGER;
                if (aLine !== bLine) return aLine - bLine;
                return (domOrderById.get(a.id) ?? 0) - (domOrderById.get(b.id) ?? 0);
            });
            const sourceById = new Map(activeMathSources.map(source => [source.id, source]));
            if (activeMathSources.length > 0) {
                let mathModuleLoaded = false;
                try {
                    // R56 F-01: Bound lazy math-engine chunk loading and rendering under one shared
                    // deadline + AbortSignal so stalled chunk loads never strand `currentRender`.
                    const mathStageBudgetMs = mathStageTimeoutOverrideMs ?? DEFAULT_MATH_STAGE_TIMEOUT_MS;
                    const mathDeadlineAt = Date.now() + Math.max(1, mathStageBudgetMs);
                    const loadMathEngine = mathEngineLoaderForTesting ?? (() => import('./math-engine'));
                    const mathMod = await raceWithMathStageDeadline(
                        loadMathEngine,
                        isCurrent,
                        renderSignal,
                        mathDeadlineAt - Date.now(),
                        mathStageBudgetMs
                    );
                    mathModuleLoaded = true;
                    if (!isCurrent() || renderSignal.aborted) return;
                    const remainingMathMs = mathDeadlineAt - Date.now();
                    if (remainingMathMs <= 0) {
                        throw makeMathNamedError('MathTimeoutError', `Mathematical rendering timed out after ${Math.round(mathStageBudgetMs)}ms`);
                    }
                    const configuredMathTimeoutMs =
                        typeof mathMod.getMathRenderTimeoutMs === 'function'
                            ? mathMod.getMathRenderTimeoutMs()
                            : DEFAULT_MATH_STAGE_TIMEOUT_MS;
                    const result = await mathMod.renderMathSources(
                        activeMathSources,
                        mathNamespace,
                        outputDiv,
                        isCurrent,
                        { signal: renderSignal, timeoutMs: Math.min(remainingMathMs, configuredMathTimeoutMs) }
                    );
                    if (!isCurrent() || renderSignal.aborted) return;
                    // Stage stylesheet update locally until DOM commit so pre-commit cancellations
                    // or Follow exits never mutate the published document's math CSS (W28-08).
                    pendingMathCssAction = { kind: 'set', css: result.css };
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
                            const diagDetail = result.errorDetails?.[item.id];
                            if (diagDetail) {
                                target.setAttribute('data-math-diagnostic', diagDetail);
                            }
                            const failedSource = sourceById.get(item.id);
                            if (failedSource && !unknownLineOffset && failedSource.firstLine > 0 && failedSource.lastLine >= failedSource.firstLine) {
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
                            if (failedSource && !unknownLineOffset && failedSource.firstLine > 0 && failedSource.lastLine >= failedSource.firstLine) {
                                target.setAttribute('data-math-first', String(failedSource.firstLine));
                                target.setAttribute('data-math-last', String(failedSource.lastLine));
                            }
                        }
                    }
                } catch (mathErr) {
                    if (!isCurrent() || renderSignal.aborted || (mathErr instanceof Error && mathErr.name === 'MathCancelledError')) return;
                    const isMathTimeout = mathErr instanceof Error && mathErr.name === 'MathTimeoutError';
                    logToSwift(isMathTimeout ? 'Math rendering timed out' : 'Math module/render failed');
                    // W31-10, R55 W-03 & R59 W-F07: Preserve exact source line ranges on failure and
                    // mark `.module-load-error` ONLY when module import itself failed/timed out,
                    // keeping running MathJax typesetting timeouts distinct from initialization errors.
                    for (const [sourceId, target] of placeholders.entries()) {
                        if (target) {
                            target.classList.add('math-error');
                            if (!mathModuleLoaded) {
                                target.classList.add('module-load-error');
                            }
                            markRendererOwned(target, 'error-node');
                            if (isMathTimeout) {
                                target.setAttribute('data-math-failure', 'timeout');
                            } else if (mathModuleLoaded) {
                                target.setAttribute('data-math-failure', 'output');
                            }
                            const failedSource = sourceById.get(sourceId);
                            if (failedSource && !unknownLineOffset && failedSource.firstLine > 0 && failedSource.lastLine >= failedSource.firstLine) {
                                target.setAttribute('data-math-first', String(failedSource.firstLine));
                                target.setAttribute('data-math-last', String(failedSource.lastLine));
                            }
                        }
                    }
                }
            } else if (!previous) {
                pendingMathCssAction = { kind: 'clear' };
            }
        } else if (!previous) {
            pendingMathCssAction = { kind: 'clear' };
        }

        const enableMermaid = options.enableMermaid !== false;
        const mermaidBlocks = enableMermaid
            ? Array.from(tempDiv.querySelectorAll('pre > code.language-mermaid')).filter(block => {
                const pre = block.parentElement;
                return !!pre && soleCodeChild(pre) === block && !isExplicitlyHiddenDiagramSource(pre, block, tempDiv);
            })
            : [];

        mermaidBlocks.forEach((block, index) => {
            const pre = block.parentElement;
            if (pre) {
                const div = document.createElement('div');
                div.classList.add('mermaid');
                const rawMermaid = extractCodeElementText(block);
                div.textContent = rawMermaid;
                rememberDiagramSource(div, 'mermaid', rawMermaid);
                // Keep internal Mermaid render identifiers out of the public `id` fragment namespace
                // so a Mermaid chart never steals a Markdown heading anchor like `#mermaid-1-0` (W20-13).
                div.dataset.mermaidRenderId = `flux-mermaid-${callId}-${index}`;
                transferAuthoredDiagramAttributes(pre, block, div);
                pre.replaceWith(div);
            }
        });

        // Mark renderer-owned truncated frontmatter preview fallback so export/print can expand
        // complete escaped YAML without trusting document-authored attributes (W24-03, W26-03).
        if (frontMatterRendered?.truncated) {
            markOwnedFrontMatterFallback(tempDiv);
        }

        logToSwift(`[renderMarkdown:${callId}] UPDATING DOM innerHTML`);
        if (!isCurrent()) return;
        if (protectSelection) {
            const safe = await waitForSafeCommit(outputDiv, isCurrent, deferredEntry?.abortWait.signal);
            if (!safe || !isCurrent()) return;
        }
        // Recheck Follow active session and pause state right before DOM replacement so stopping
        // Follow (including during a forced Start/Resume tail) or pausing by scrolling upward
        // during async preparation never replaces the visible preview with an unwanted tail (Q24-03, W25-03, W25-13, Q27-03, Q28-03).
        if ((options.followAutomaticUpdate || options.followSessionRender) && isQuickLookFollowExplicitlyDisabled(startFeedbackEpoch)) {
            if (deferredEntry) {
                deferredEntry.cancelled = true;
                if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
            }
            if (!promotedToLiveGeneration) {
                clearStagedFeedbackGeneration(targetFeedbackGen || undefined);
                if (deferredEntry?.previousActiveRender && (!deferredEntry.renderPromise || currentRender === deferredEntry.renderPromise)) {
                    currentRender = deferredEntry.previousActiveRender;
                }
            } else {
                restorePublishedSurface(previousSurface, targetFeedbackGen, { restoreReading: true });
            }
            return { followInactive: true };
        }
        if (options.followAutomaticUpdate && followFile?.status().paused) {
            if (deferredEntry) {
                deferredEntry.cancelled = true;
                if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
            }
            if (!promotedToLiveGeneration) {
                clearStagedFeedbackGeneration(targetFeedbackGen || undefined);
                if (deferredEntry?.previousActiveRender && (!deferredEntry.renderPromise || currentRender === deferredEntry.renderPromise)) {
                    currentRender = deferredEntry.previousActiveRender;
                }
            } else {
                restorePublishedSurface(previousSurface, targetFeedbackGen, { restoreReading: true });
            }
            readingStatus?.waiting(true);
            return { pausedWhileWaiting: true };
        }
        // W30-01 & W30-04: Promote a live-deferred replacement atomically right here at commit time
        // and tear down active print restores only now that replacement is committed.
        promoteDeferredLiveRender();
        if (protectSelection) {
            finalizePrintBeforeDomMutation();
        }
        // W26-07: If the reader scrolled the still-visible same-file DOM during async preparation
        // (e.g. MathJax or selection wait), re-sample the preserved anchor before replacing DOM!
        preservedReading = refreshPreCommitReadingAnchor(preservedReading);
        clearDiagramThemeRefreshCache();
        if (deferredEntry) {
            deferredEntry.committed = true;
            if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
        }
        // Close any Diagram Focus modal opened while waiting for selection/async renders BEFORE
        // tearing down controls or committing DOM, without restoring stale reading state (W6-08).
        closeDiagramFocus({ restoreState: false });
        hideLinkOpenFailureNotice();
        hideLinkStatusBar();
        if (protectSelection) {
            if (!followCapable || !sameDocument || (outputDiv && followFile && !followFile.owns(outputDiv))) {
                followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
            }
            commitShellSettingsForCurrentRender();
        }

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

        // Commit preview surface identity, math stylesheet, source snapshot clearing, copy rules,
        // and line-number attributes atomically alongside DOM replacement so a pending preview never
        // strips rules or math CSS from a retained document still on screen (W23-10, W28-08).
        if (pendingMathCssAction?.kind === 'set') {
            ensureMathStylesheet(pendingMathCssAction.css, true);
        } else if (pendingMathCssAction?.kind === 'clear') {
            clearMathStyles();
        }
        setActiveSourceSnapshot(null);
        lastFrontMatterTruncated = frontMatterRendered?.truncated === true;
        setActiveFrontMatterSnapshot(
            frontMatterRendered?.truncated && yaml
                ? { generation: callId, rawYaml: yaml, truncated: true }
                : null
        );
        outputDiv.classList.remove('source-mode');
        setViewModeAttribute('preview');
        if (defaultCopyFormatRevision === startCopyFormatRev) {
            currentDefaultCopyFormat = options.defaultCopyFormat === 'markdown' || options.defaultCopyFormat === 'plain-text'
                ? options.defaultCopyFormat : 'rich-text';
        }
        document.documentElement.setAttribute('data-document-format', 'markdown');
        document.documentElement.setAttribute('data-line-numbers', showLineNumbers ? 'true' : 'false');
        document.documentElement.setAttribute('data-line-numbers-relative', unknownLineOffset ? 'true' : 'false');
        lastShowLineNumbers = showLineNumbers;

        const relocatedFootnoteSpans: RelocatedFootnoteSpan[] = (environment.relocatedFootnoteDefSpans || []).map(span => ({
            start: span.start + 1 + (previous ? restartLine! : sourceLineOffset),
            end: span.end + (previous ? restartLine! : sourceLineOffset),
            nestedInContainer: span.nestedInContainer,
        }));
        rememberRenderedSource(
            outputDiv,
            text,
            windowLine,
            Object.keys(environment.references).length > 0,
            true,
            relocatedFootnoteSpans
        );
        if (keepExistingFeedbackUntilCommit && !protectSelection) {
            pruneDiagramActions(targetFeedbackGen);
        }
        if (previous && blockCopy) { disposeSelectionCopy?.(); disposeSelectionCopy = undefined; }
        else disposeBlockCopy(!previous);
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
            if (el.matches('.typst-placeholder, [data-typst-id]') && isRendererOwned(el, 'typst-placeholder')) nodes.push(el);
            el.querySelectorAll('.typst-placeholder, [data-typst-id]').forEach(n => {
                if (isRendererOwned(n, 'typst-placeholder')) nodes.push(n);
            });
            if (nodes.length === 0) return undefined;
            return nodes.map((n, idx) => {
                const tid = n.getAttribute('data-typst-id') ?? '';
                const src = tid ? (typstSources.get(tid) ?? '') : (n.getAttribute('data-typst-source') ?? '');
                return [String(idx), src] as [string, string];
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
            if (clone.hasAttribute('data-typst-id')) {
                clone.removeAttribute('data-typst-id');
            }
            clone.querySelectorAll('[data-typst-id]').forEach(n => n.removeAttribute('data-typst-id'));
            return clone.outerHTML;
        };
        let restartHtml = stableRestartHtml(restartNode);
        let restartTypstSources = extractElementTypstSources(restartNode);
        let roots: Element[] = [outputDiv];
        let slices: ChildNode[][] = [];
        if (previous) {
            const cut = blockElement(outputDiv, previous.restart.line + 1, true);
            const hasPrecedingInlineTextBeforeCut = (node: Element): boolean => {
                for (let sib = node.previousSibling; sib; sib = sib.previousSibling) {
                    if (sib.nodeType === Node.ELEMENT_NODE) break;
                    if (sib.nodeType === Node.TEXT_NODE && /\S/.test(sib.textContent || '')) return true;
                }
                return false;
            };
            if (!cut || hasPrecedingInlineTextBeforeCut(cut) || hasUnaccountedFollowDomOrder(cut, previous.restart.line + 1)) {
                releaseFollowCommit?.();
                followSnapshot = undefined;
                return window.renderMarkdown(text, options);
            }
            const cutHasError = (node: Element): boolean => {
                const isOwnedErrorNode = (el: Element): boolean =>
                    el.matches('.vega-error, .graphviz-error, .mermaid-error, .typst-error, .math-error')
                    && isRendererOwned(el, 'error-node');
                if (isOwnedErrorNode(node) || Array.from(node.querySelectorAll('.vega-error, .graphviz-error, .mermaid-error, .typst-error, .math-error')).some(isOwnedErrorNode)) {
                    return true;
                }
                for (let sib = node.nextElementSibling; sib; sib = sib.nextElementSibling) {
                    if (isOwnedErrorNode(sib) || (sib.matches('.error-feedback-region') && isRendererOwned(sib, 'ui-wrapper'))) return true;
                }
                return false;
            };
            const first = firstElementChildFast(tempDiv);
            const firstTypst = extractElementTypstSources(first ?? undefined);
            const cutSourceEl = (cut.classList.contains('block-copy-host') || cut.classList.contains('error-feedback-region'))
                ? (cut.querySelector(':scope > [data-source-line]') ?? cut)
                : cut;
            // R40 F-02: Never partially keep only the first sibling of a multi-root HTML token
            // (`data-nav-only-source-line="true"`); replace cleanly from the earliest sibling onward.
            const isNavOnlyMultiRootCut = cutSourceEl.hasAttribute('data-nav-only-source-line');
            // Compare stable HTML (excluding per-call Mermaid render IDs, W21-05) and out-of-band
            // Typst placeholder sources (W16-01) so unchanged final fences keep their live host/zoom
            // while edited open fences still re-render.
            const keep = !isNavOnlyMultiRootCut
                && !!first
                && !cutHasError(cut)
                && first.getAttribute('data-source-line') === String(previous.restart.line + 1)
                && stableRestartHtml(first) === previous.restart.html
                && typstSourcesEqual(firstTypst, previous.restart.typstSources);
            const added = childNodesArray(tempDiv);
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
            insertNodesViaFragment(outputDiv, added, 'append');
            roots = added.filter((node): node is Element => node instanceof Element);
        } else {
            slices = !batches.length && options.progressive !== false && mathSources.length === 0 && !(following && wasFollowing)
                ? progressiveSlices(childNodesArray(tempDiv), following) : [childNodesArray(tempDiv)];
            insertNodesViaFragment(outputDiv, slices[0] ?? [], 'replace');
        }
        pruneDisconnectedDiffMarks(outputDiv);
        // Invalidate previous followSnapshot as soon as the DOM changes; only publish the new
        // snapshot after all asynchronous diagram/decoration passes finish for this exact generation.
        followSnapshot = undefined;
        let pendingFollowSnapshot: FollowSnapshot | undefined;
        if (following) {
            // W35-13: Keep raw append lengths intact, but start a line-0 restart after any leading
            // UTF-8 BOM stripped by the full parse so incremental math sources never include U+FEFF.
            const rawRestartOffset = newRestartLine === undefined ? -1 : previous
                ? (offset => offset < 0 ? -1 : previous!.restart.offset + offset)(lineStart(tailSource, newRestartLine - previous.restart.line))
                : lineStart(text, newRestartLine - windowLine);
            const restartOffset = !previous && rawRestartOffset === 0
                ? strippedLeadingBom
                : rawRestartOffset;
            const firstMathLine = mathSources.reduce<number | undefined>((first, source) => first === undefined || source.firstLine < first ? source.firstLine : first, undefined);
            // R43 F-01: Decline setting an incremental Follow restart point when an HTML block
            // (such as an unclosed `<table>`) stays open across the prefix boundary OR when the
            // restart DOM element has an unaccounted trailing sibling (e.g. foster-parented `<table>`).
            // Keeping `followSnapshot.text` valid with `restart: undefined` lets the next
            // `followAppendBase` append fall back cleanly to a whole-fragment parse in one call.
            const restartLineOffset = previous ? previous.restart.line : sourceLineOffset;
            const restartPrefixLine = newRestartLine !== undefined ? Math.max(0, newRestartLine - restartLineOffset) : undefined;
            const restartDomOrderSafe = newRestartLine !== undefined
                && !!restartNode
                && !hasUnaccountedFollowDomOrder(restartNode, newRestartLine + 1)
                && !hasUnclosedHtmlTagInPrefix(tokens, restartPrefixLine, restartLineOffset);
            pendingFollowSnapshot = {
                text, key, prefix, headings, explicitIds,
                restart: restartDomOrderSafe && newRestartLine !== undefined && restartHtml !== undefined && restartOffset >= 0
                    ? { line: newRestartLine, offset: restartOffset, html: restartHtml, typstSources: restartTypstSources }
                    : undefined,
                hasDefinitions: hasDefinitions(environment),
                firstMathLine,
                // Pass real parsed tokens so example fences inside HTML comments never hide an
                // unfinished display equation beneath the comment (W26-04).
                hasUnresolvedPrefixContext: previous
                    ? detectUnresolvedPrefixContext(
                        tailSource,
                        newRestartLine !== undefined ? Math.max(0, newRestartLine - previous.restart.line) : undefined,
                        tokens,
                        previous.restart.line
                    )
                    : detectUnresolvedPrefixContext(
                        body,
                        newRestartLine !== undefined ? Math.max(0, newRestartLine - sourceLineOffset) : undefined,
                        tokens,
                        sourceLineOffset
                    ),
                imageSignature: imageSig,
                renderVersion: options.renderVersion,
                renderedTheme: (previous && retainedPrefixTheme !== undefined && retainedPrefixTheme !== activeTheme)
                    ? retainedPrefixTheme
                    : activeTheme,
            };
        }
        renderedDocumentIdentity = documentIdentity;
        renderedViewMode = 'preview';
        if (followCapable && !followFile) {
            followFile = new FollowFile(outputDiv);
            // W34-03: Apply and consume a fresh Follow toggle received for THIS document epoch
            // before FollowFile was mounted.
            if (pendingQuickLookFollow !== null && pendingQuickLookFollow.feedbackEpoch === startFeedbackEpoch) {
                const desired = pendingQuickLookFollow.enabled;
                pendingQuickLookFollow = null;
                followFile.set(desired);
            } else {
                pendingQuickLookFollow = null;
            }
        }
        disposeMathLayout?.();
        const sourceTargets = uniqueMathTargets(outputDiv, mathSources.map(source => source.id));
        for (const source of mathSources) {
            const target = sourceTargets.get(source.id);
            if (target) {
                // Retain validated line ranges in WeakMap (without adding DOM navigation targets)
                // so inline formula copy failures stay accurately located (W22-28).
                const range = (!unknownLineOffset && source.firstLine > 0 && source.lastLine >= source.firstLine)
                    ? { firstLine: source.firstLine, lastLine: source.lastLine }
                    : undefined;
                rememberMathSource(target, source.raw, range, source.nestedRaw);
            }
        }
        disposeMathLayout = mathSources.length ? installMathLayout(outputDiv) : undefined;

        const batchCount = Math.max(batches.length, slices.length);
        // Compute unmounted progressive line spans ONCE in O(N) total (never quadratically per slice).
        const buildProgressiveSpansByBatch = (): Array<Array<[number, number]>> => {
            const byBatch: Array<Array<[number, number]>> = [[]];
            if (batches.length) {
                for (let b = 1; b < batches.length; b++) {
                    const spans: Array<[number, number]> = [];
                    const { start, end } = batches[b];
                    if (start === 0 && frontMatterRendered) {
                        spans.push([1, Math.max(1, frontMatterEndLine)]);
                    }
                    for (let t = start; t < end; t++) {
                        const tok = tokens[t];
                        if (tok?.map && tok.map.length >= 2) {
                            spans.push([tok.map[0] + 1, Math.max(tok.map[0] + 1, tok.map[1])]);
                        }
                    }
                    byBatch.push(spans);
                }
            } else {
                for (let sIdx = 1; sIdx < slices.length; sIdx++) {
                    const spans: Array<[number, number]> = [];
                    for (const node of slices[sIdx]) {
                        if (!(node instanceof Element)) continue;
                        if (node.hasAttribute('data-source-line')) {
                            const s = Number(node.getAttribute('data-source-line'));
                            const e = Number(node.getAttribute('data-source-line-end') || s);
                            if (Number.isFinite(s) && s >= 1) {
                                spans.push([s, Number.isFinite(e) && e >= s ? e : s]);
                            }
                        }
                        for (const el of Array.from(node.querySelectorAll('[data-source-line]'))) {
                            const s = Number(el.getAttribute('data-source-line'));
                            const e = Number(el.getAttribute('data-source-line-end') || s);
                            if (Number.isFinite(s) && s >= 1) {
                                spans.push([s, Number.isFinite(e) && e >= s ? e : s]);
                            }
                        }
                    }
                    byBatch.push(spans);
                }
            }
            return byBatch;
        };
        ++publishedSurfaceId;
        committedDomGeneration = callId;
        pendingProgressiveDirection = batchCount > 1 ? (following ? 'prepend' : 'append') : 'none';
        pendingProgressiveSpansByBatch = batchCount > 1 ? buildProgressiveSpansByBatch() : [];
        pendingProgressiveNextBatch = batchCount > 1 ? 1 : 0;
        pendingProgressiveAnchors = batchCount > 1
            ? [
                ...headings.map(h => ({ id: h.id, slug: h.slug, unicodeSlug: (h as { unicodeSlug?: string }).unicodeSlug })),
                ...explicitIds.map(e => ({ id: e.id })),
            ]
            : [];
        pendingProgressiveAnchorClick = null;
        // WR-15, WR-05 & R44 F-08: Derive displayed Contents heading labels from the sanitized DOM
        // using the shared visibility-aware extractor AND exclude mounted headings that are
        // permanently author-hidden (`hidden`, `display:none`, `visibility:hidden` without visible
        // override) while keeping pending unmounted headings and headings inside revealable
        // `<details>` / renderer-collapsed blockquotes eligible.
        markRendererOwned(outputDiv, 'rendered-root');
        const syncVisibleHeadingTexts = (container: HTMLElement): typeof headings => {
            const domHeadingById = new Map<string, HTMLElement>();
            container.querySelectorAll<HTMLElement>('h1[id], h2[id], h3[id], h4[id], h5[id], h6[id]').forEach(el => {
                if (el.id && !domHeadingById.has(el.id)) domHeadingById.set(el.id, el);
            });
            const reachable: typeof headings = [];
            for (const h of headings) {
                const domEl = domHeadingById.get(h.id);
                if (domEl) {
                    if (isAuthorHiddenElement(domEl, container, { includeAriaHidden: false })) {
                        continue;
                    }
                    h.text = extractVisibleHeadingText(domEl);
                }
                reachable.push(h);
            }
            return reachable;
        };
        let reachableHeadings = syncVisibleHeadingTexts(outputDiv);
        if (toc && batchCount > 1) {
            const committed = new Set((slices[0] ?? []).flatMap(node => node instanceof Element
                ? [...(node.matches('h1, h2, h3, h4, h5, h6') ? [node] : []), ...Array.from(node.querySelectorAll('h1, h2, h3, h4, h5, h6'))].map(heading => heading.id) : []));
            let shown = reachableHeadings.filter(heading => committed.has(heading.id));
            if (!shown.length && reachableHeadings.length) shown = [following ? reachableHeadings[reachableHeadings.length - 1] : reachableHeadings[0]];
            toc.render(buildHeadingTree(shown.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        } else if (toc) {
            toc.render(buildHeadingTree(reachableHeadings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
        }
        // Complete code line numbering (which records raw `<pre>` copy snapshots first) BEFORE
        // binding image listeners/recovery so `<pre class="hljs"><code><img ...>` nodes keep
        // listeners intact, while keeping `installBlockCopy` after `publishCommittedFeedbackGeneration`
        // so copy requests carry the newly committed generation (W14-07).
        if (showLineNumbers) {
            addLineNumbersToCodeBlocks(roots, { skipMermaid: enableMermaid });
        }
        prepareRenderedImages(roots, options);
        // Commit feedback generation ONLY now that the new DOM is published.
        publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedPendingFeedbackRev, options.renderVersion);
        // Dispose any standalone diagram action error notices whose hosts were just replaced (W15-15).
        pruneDiagramActions(feedbackGeneration());
        if (previous && disposeSVGZoom) {
            disposeSVGZoom.prune();
            disposeSVGZoom.extend(roots);
        } else {
            disposeSVGZoom = installSVGZoom(outputDiv);
        }
        disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), { ...options, context: effectiveContext });
        logToSwift(`[renderMarkdown:${callId}] DOM UPDATED successfully`);

        if (options.showCopyButtons === true && currentContext !== 'finder') {
            if (previous && blockCopy) blockCopy.extend(roots, feedbackGeneration());
            else blockCopy = installBlockCopy(outputDiv, feedbackGeneration());
        }

        for (let index = 1; index < batchCount; index++) {
            await nextTask();
            if (!isCurrent()) return;
            let sliceRoots: Element[];
            if (batches.length) {
                const batchFrag = renderBatch(index);
                sliceRoots = [];
                for (let n = batchFrag.firstChild; n; n = n.nextSibling) {
                    if (n.nodeType === 1) sliceRoots.push(n as Element);
                }
                if (following) outputDiv.prepend(batchFrag);
                else outputDiv.append(batchFrag);
            } else {
                const slice = slices[index];
                insertNodesViaFragment(outputDiv, slice, following ? 'prepend' : 'append');
                sliceRoots = slice.filter((node): node is Element => node instanceof Element);
            }
            pendingProgressiveNextBatch = index + 1;
            if (showLineNumbers) addLineNumbersToCodeBlocks(sliceRoots, { skipMermaid: enableMermaid });
            prepareRenderedImages(sliceRoots, options);
            disposeSVGZoom?.extend(sliceRoots);
            blockCopy?.extend(sliceRoots);
            flushPendingProgressiveAnchorClick();
        }
        pendingProgressiveDirection = 'none';
        pendingProgressiveSpansByBatch = [];
        pendingProgressiveNextBatch = 0;
        pendingProgressiveAnchors = [];
        flushPendingProgressiveAnchorClick();
        if (batchCount > 1) {
            await (document.visibilityState === 'hidden' ? nextTask() : new Promise<void>(resolve => setTimeout(resolve, 16)));
            if (!isCurrent()) return;
            reachableHeadings = syncVisibleHeadingTexts(outputDiv);
            if (toc) toc.render(buildHeadingTree(reachableHeadings.map(({ level, text, id }): HeadingNode => ({ level, text, id, children: [] }))));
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
        // W29-05 & R44 F-06: Keep an anchor or Find match explicitly revealed during progressive
        // publication open through initial blockquote collapse unless a newer user navigation or
        // manual blockquote collapse toggle superseded it, without issuing redundant scrollIntoView
        // calls when no ancestor was collapsed.
        if (
            lastRevealedProgressiveAnchorTarget
            && lastRevealedProgressiveAnchorTarget.generation === callId
            && lastRevealedProgressiveAnchorTarget.navRevision === getReadingNavigationRevision()
            && lastRevealedProgressiveAnchorTarget.manualCollapseRevision === getBlockquoteManualToggleRevision()
            && outputDiv.contains(lastRevealedProgressiveAnchorTarget.target)
            && lastRevealedProgressiveAnchorTarget.target.closest('blockquote[data-flux-collapsed="true"], .markdown-alert[data-flux-collapsed="true"]')
        ) {
            revealCollapsedAncestors(lastRevealedProgressiveAnchorTarget.target, { focus: false });
            lastRevealedProgressiveAnchorTarget.target.scrollIntoView({ behavior: 'auto', block: 'start' });
        }
        lastRevealedProgressiveAnchorTarget = null;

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
            prepareRenderedImages([el], options);
        };

        // Once this Quick Look preview DOM is live and interactive, protect active selections
        // against async diagram replacement even after switching from Source -> Preview (W10-02, W22-04).
        const protectPostPublishSelection = effectiveContext === 'quicklook';

        if (mermaidBlocks.length > 0) {
            logToSwift(`[renderMarkdown:${callId}] MERMAID START count=${mermaidBlocks.length}`);
            await renderMermaidDiagrams(roots, outputDiv, mermaidTheme, protectPostPublishSelection, isCurrent, logToSwift, handleDiagramMounted, {
                onlyRegisteredHosts: true,
                signal: renderSignal,
            });
            if (!isCurrent()) return;
            logToSwift(`[renderMarkdown:${callId}] MERMAID COMPLETE`);
        }
        if (previous && disposeMermaidLayout) {
            disposeMermaidLayout.sync();
        } else if (Array.from(outputDiv.querySelectorAll('.mermaid')).some(el => originalDiagramSource(el)?.language === 'mermaid')) {
            disposeMermaidLayout = installMermaidLayout(outputDiv, { onlyRegisteredHosts: true });
        }

        if (!isCurrent()) return;
        await renderVegaDiagrams(roots, currentTheme, isCurrent, logToSwift, outputDiv, protectPostPublishSelection, handleDiagramMounted, { signal: renderSignal });
        if (!isCurrent()) return;
        // R59 W-F08, R63 W-F11: Count ONLY renderer-owned retained Graphviz diagrams and owned
        // Graphviz failure nodes outside the appended Follow slice so document-authored spans with
        // `.graphviz-diagram` / `.graphviz-error` classes cannot exhaust the 32-diagram budget.
        const priorGraphvizCount = previous
            ? Array.from(outputDiv.querySelectorAll('.graphviz-diagram, .graphviz-error')).filter(el => {
                if (roots.some(r => r === el || r.contains(el))) return false;
                if (el.classList.contains('graphviz-diagram')) {
                    const lang = originalDiagramSource(el)?.language;
                    return lang === 'dot' || lang === 'graphviz';
                }
                return isRendererOwned(el, 'error-node');
            }).length
            : 0;
        await renderGraphvizDiagrams(roots, isCurrent, logToSwift, outputDiv, protectPostPublishSelection, handleDiagramMounted, {
            signal: renderSignal,
            initialBlockIndex: priorGraphvizCount,
            resolveImage: (source: string) => {
                const resolved = resolveImageSource(source, options);
                const isSupported = !!resolved
                    && (/^(?:https?:|data:image\/|blob:|local-md:\/\/)/i.test(resolved) || !/^[a-z][a-z0-9+.-]*:/i.test(resolved));
                return { resolved, isSupported };
            },
        });
        if (!isCurrent()) return;

        if (enableTypst) {
            await renderTypstDiagrams(roots, outputDiv, effectiveContext, protectPostPublishSelection, isCurrent, logToSwift, handleDiagramMounted, {
                signal: renderSignal,
                typstSources,
                onlyRegisteredPlaceholders: true,
            });
            if (!isCurrent()) return;
        }

        // Annotate block diffs AFTER diagram engines replace <pre> with final diagram containers
        // so modified Graphviz/Vega/Typst diagrams keep their diff highlight and no detached <pre>
        // lingers in diffStyledElements (W10-03).
        if (pendingDiffs) {
            diffAnimator.annotateRenderDOM(outputDiv, pendingDiffs);
        }

        // Reconcile mounted diagrams if `updateTheme()` arrived while async MathJax/Mermaid/Vega
        // were still rendering OR after a Follow prefix reuse decision (W31-03).
        let prefixThemeMismatch = !!previous
            && retainedPrefixTheme !== undefined
            && retainedPrefixTheme !== activeTheme;
        let themeReconcileFailed = false;
        while (isCurrent() && (renderedDiagramThemeRev !== themeRevision || prefixThemeMismatch)) {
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
                prefixThemeMismatch = false;
                if (pendingFollowSnapshot) pendingFollowSnapshot.renderedTheme = targetTheme;
            } else if (outcome === 'failed') {
                // Exit deterministic failure cleanly without looping; error node blocks export (W5-03).
                renderedDiagramThemeRev = reconcileThemeRev;
                prefixThemeMismatch = false;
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
            revealCollapsed: false,
        });
        const listedHeadingIds = new Set(reachableHeadings.map(heading => heading.id));
        readingStatus?.render(text, options.filename, options.prevContent, listedHeadingIds);
        followFile?.restoreAnchor();
        releaseFollowCommit?.();
        window.dispatchEvent(new Event('scroll'));
        // Force TOC -> ReadingStatus resync so reloading at the same section never leaves ReadingStatus on Section 1 (W10-12).
        toc?.syncActiveHeading();
        // Treat initialZoom strictly as a first-open fallback: never override manual zoom during
        // active same-document Follow updates (running or paused) (W15-17).
        const readingRestoreOutcome = finishReadingRender(
            followingAtStart ? undefined : options.readingState,
            preservedReading,
            (sameDocument || followingAtStart) ? undefined : options.initialZoom
        );
        reconcileDiagramFocusReturnState(outputDiv, readingRestoreOutcome);
        followFile?.settle();
        if (pendingFollowSnapshot && isCurrent()) {
            pendingFollowSnapshot.hasSchemeImages = rootHasSchemeImages(outputDiv);
            followSnapshot = pendingFollowSnapshot;
        }
        if (isCurrent()) {
            const hasRegisteredThemeDiagramsIn = (container: Element): boolean =>
                container.matches('.vega-diagram')
                || (container.matches('.mermaid') && originalDiagramSource(container)?.language === 'mermaid')
                || !!container.querySelector('.vega-diagram')
                || Array.from(container.querySelectorAll('.mermaid')).some(el => originalDiagramSource(el)?.language === 'mermaid');
            const focusedHost = focusedDiagramHostForRoot(outputDiv);
            const hasThemeDiagrams = hasRegisteredThemeDiagramsIn(outputDiv)
                || !!(focusedHost && hasRegisteredThemeDiagramsIn(focusedHost));
            updateDiagramThemeRefreshCache(options, hasThemeDiagrams);
        }
        if (themeReconcileFailed) {
            lastThemeReconcileFailed = true;
            renderFailedOnlyDueToTheme = true;
            themeFailedRenderGeneration = callId;
            renderStatus = 'failed';
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
            logToSwift(`[renderMarkdown:${callId}] COMPLETE WITH THEME RECONCILE FAILURE`);
            return;
        }
        if (renderedDiagramThemeRev === themeRevision) {
            committedThemeRevision = themeRevision;
            lastCommittedTheme = activeTheme;
            lastThemeReconcileFailed = false;
            renderFailedOnlyDueToTheme = false;
            themeFailedRenderGeneration = null;
        }
        completedRenderGeneration = callId;
        renderStatus = 'completed';
        renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
        renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
        helpOverlay?.scheduleFirstRunToastIfEligible();
        logToSwift(`[renderMarkdown:${callId}] COMPLETE`);
    } catch (e) {
        releaseFollowCommit?.();
        if (!isCurrent()) return;
        promoteDeferredLiveRender();
        if (protectSelection) {
            finalizePrintBeforeDomMutation();
        }
        if (deferredEntry) {
            deferredEntry.committed = true;
            if (activePendingDeferredRender === deferredEntry) activePendingDeferredRender = null;
        }
        renderStatus = 'failed';
        renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
        renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
        ++publishedSurfaceId;
        committedDomGeneration = 0;
        pendingProgressiveDirection = 'none';
        abortReadingRender();
        logToSwift(`[renderMarkdown:${callId}] ERROR`);
        clearMathStyles();
        clearAuxiliaryUIOnFailure(outputDiv);
        outputDiv.classList.remove('source-mode');
        setViewModeAttribute('preview');
        const labels = rendererLabels();
        outputDiv.innerHTML = `<div class="render-error"><h3>${escapeHtml(labels.renderingError)}</h3><p class="render-error-guidance">${escapeHtml(labels.renderingErrorGuidance)}</p><details class="render-error-details"><summary>${escapeHtml(labels.technicalDetails)}</summary><pre>${escapeHtml(String(e))}</pre></details></div>`;
        pruneDisconnectedDiffMarks(outputDiv);
        const errNode = outputDiv.querySelector('.render-error');
        if (errNode) markRendererOwned(errNode, 'error-node');
        publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedPendingFeedbackRev, options.renderVersion);
    } finally {
        releaseFollowCommit?.();
    }
}

window.renderMarkdown = (text, options = {}) => {
    // Reject Follow-owned tail renders (automatic or forced Start/Resume) immediately when Follow
    // was already stopped, and pause-defer automatic updates, preserving the displayed window (Q24-03, Q27-03, Q28-03).
    if ((options.followAutomaticUpdate || options.followSessionRender) && isQuickLookFollowExplicitlyDisabled()) {
        return Promise.resolve({ followInactive: true });
    }
    if (options.followAutomaticUpdate && followFile?.status().paused) {
        readingStatus?.waiting(true);
        return Promise.resolve({ pausedWhileWaiting: true });
    }
    // Preflight followAppendBase synchronously BEFORE publishing a new currentRender promise so
    // a rejected append never overwrites an accepted in-flight render (W15-06).
    const preflight = preflightFollowAppend(text, options);
    if (!preflight.accepted) {
        return Promise.resolve({ needsFullRender: true });
    }
    const prevRender = currentRender;
    const nextRender = renderMarkdownImpl(preflight.text, preflight.options, preflight.preflightImageSig, prevRender);
    if (activePendingDeferredRender && !activePendingDeferredRender.renderPromise) {
        activePendingDeferredRender.renderPromise = nextRender;
    }
    currentRender = nextRender;
    return nextRender;
};

window.renderSource = function (text: string, theme: string, prevContent?: string, options: RenderOptions = {}): void | Promise<void> {
    const effectiveContext: 'quicklook' | 'app' | 'finder' = options.context ?? currentContext ?? 'app';
    const outputDivAtStart = shellElementById('markdown-preview');
    const sourceDocIdentity = resolveRenderDocumentIdentity(effectiveContext, options, outputDivAtStart, {
        allowFollowSessionReuse: false,
        allocateNew: true,
    });
    const docFormat = options.format === 'tsv' ? 'tsv' : 'markdown';
    const sameSourceDocument = renderedDocumentIdentity !== undefined
        && renderedDocumentIdentity === sourceDocIdentity
        && renderedViewMode === 'source';
    const protectSourceSelection = effectiveContext === 'quicklook'
        && currentContext === 'quicklook'
        && sameSourceDocument
        && docFormat !== 'tsv'
        && options.deferForSelection !== false;
    const willDeferSource = protectSourceSelection
        && !!outputDivAtStart
        && (documentSelection(outputDivAtStart) || copyPending(outputDivAtStart));
    const targetFeedbackGen = options.documentGeneration || pendingFeedbackGeneration() || feedbackGeneration();
    // Stage or begin the upcoming feedback generation ONCE at request entry and capture its
    // pending revision immediately afterward so a deferred commit retires A and commits B without
    // overwriting a newer C announcement or leaving B stuck pending (W22-01).
    if (willDeferSource) {
        if (targetFeedbackGen && targetFeedbackGen !== feedbackGeneration() && targetFeedbackGen !== pendingFeedbackGeneration()) {
            stagePendingFeedbackGeneration(targetFeedbackGen);
        }
    } else if (options.documentGeneration && options.documentGeneration !== feedbackGeneration()) {
        beginPendingFeedbackGeneration(options.documentGeneration);
    }
    const capturedSourcePendingFeedbackRev = pendingFeedbackGenerationRevision();
    if (options.appearanceMode === 'system' || theme === 'system') {
        requestedThemeMode = 'system';
    } else if (options.appearanceMode === 'dark' || theme === 'dark') {
        requestedThemeMode = 'dark';
    } else {
        requestedThemeMode = 'light';
    }
    ensureSystemColorSchemeListener();
    const normalizedTheme = theme === 'system'
        ? (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default')
        : ((theme === 'light') ? 'default' : theme);
    // W30-05: Capture live font-size, Contents-side, and native-toolbar-width revisions BEFORE
    // Source View can suspend on selection/copy so newer native settings survive a deferred commit.
    const startFontSizeRev = fontSizeRevision;
    const startContentsSideRev = contentsSideRevision;
    const startNativeToolbarWidthRev = nativeToolbarWidthRevision;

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
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
            committedDomGeneration = 0;
            pendingProgressiveDirection = 'none';
            abortReadingRender();
            logToSwift('JS Error: markdown-preview element not found');
            return;
        }

        initializeShell(options, outputDiv, {
            startFontSizeRev,
            startContentsSideRev,
            startNativeToolbarWidthRev,
        });
        // Clear prior Markdown renderedSource snapshot when switching to Source View or TSV (W5-21).
        clearRenderedSource(outputDiv);

        const windowLine = options.sourceLineStart ?? 0;
        const unknownLineOffset = options.sourceLineStartUnknown === true;
        document.documentElement.setAttribute('data-line-numbers-relative', unknownLineOffset ? 'true' : 'false');
        document.documentElement.dataset.documentFormat = docFormat;
        setViewModeAttribute('source');
        renderedDocumentIdentity = sourceDocIdentity;
        renderedViewMode = 'source';
        setActiveFrontMatterSnapshot(null);
        lastFrontMatterTruncated = false;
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
            // H35-08: Source view renders the full captured text inside `<pre>`, so completeness
            // depends strictly on captured byte truncation, never the 1,000-row Preview table cap.
            const isByteTruncated = options.isTruncated === true;
            lastTsvLimited = false;
            lastTsvTruncated = isByteTruncated;
            outputDiv.replaceChildren();
            const notice = createTSVSourceNotice(text, isByteTruncated);
            if (notice) outputDiv.appendChild(notice);
            const pre = document.createElement('pre');
            pre.dataset.tsvSource = 'true';
            pre.dataset.sourceLineStart = String(windowLine + 1);
            pre.textContent = text;
            outputDiv.appendChild(pre);
            ++publishedSurfaceId;
            committedDomGeneration = callId;
            pendingProgressiveDirection = 'none';
            pruneDisconnectedDiffMarks(outputDiv);
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedSourcePendingFeedbackRev, options.renderVersion);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.reset();
            toc?.render([]);
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            readingStatus?.render(text, options.filename);
            finishReadingRender(options.readingState, preservedReading, sameSourceDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            lastCommittedTheme = activeTheme;
            lastThemeReconcileFailed = false;
            renderFailedOnlyDueToTheme = false;
            themeFailedRenderGeneration = null;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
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
            ++publishedSurfaceId;
            committedDomGeneration = callId;
            pendingProgressiveDirection = 'none';
            diffAnimator.attachSourceMarkListeners(outputDiv);
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedSourcePendingFeedbackRev, options.renderVersion);
            pruneDiagramActions(feedbackGeneration());
            blockquoteCollapse?.reset();
            updateReadingControlsLayout();
            const suppressFrontMatter = windowLine > 0 || options.windowStartsAfterByteZero === true || unknownLineOffset;
            // W29-08: Mirror Preview's single leading UTF-8 BOM stripping for source outline parsing
            // while keeping the displayed source text and line mappings untouched.
            const outlineText = !suppressFrontMatter && text.startsWith('\uFEFF') ? text.slice(1) : text;
            const prefix = suppressFrontMatter ? { yaml: null, body: outlineText, closingLine: undefined } : extractFrontMatter(outlineText);
            const cachedSource = getSourceParser(options.enableEmoji !== false);
            let sourceTokens: ReturnType<MarkdownIt['parse']>;
            try {
                // R60 W-F07: Provide fresh heading slug state per Source parse so repeated headings
                // resolve in O(1) amortized time instead of triggering O(N^2) fallback suffix scans.
                sourceTokens = cachedSource.parser.parse(prefix.body, {
                    headingSlugs: new Set<string>(),
                    headingDomIds: new Set<string>(),
                    headingUnicodeSlugs: new Set<string>(),
                    explicitHtmlIds: new Set<string>(),
                    scannedExplicitIds: [],
                });
            } finally {
                // Release per-parse math sources immediately so cached outline parsers retain zero old document text (W10-06).
                cachedSource.sources.length = 0;
            }
            const offset = windowLine + (prefix.body.length === 0 && prefix.closingLine !== undefined
                ? prefix.closingLine
                : outlineText.slice(0, outlineText.length - prefix.body.length).split(/\r\n|\r|\n/).length - 1);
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
                const unicodeSlug = token.attrGet('data-heading-unicode-slug');
                const row = rowsBySourceLine.get(String(token.map[0] + offset + 1));
                if (row && id) {
                    row.id = id;
                    if (slug) row.dataset.headingSlug = slug;
                    if (unicodeSlug) row.dataset.headingUnicodeSlug = unicodeSlug;
                }
            }
            pendingPreservedSearch = null;
            searchUI?.refresh({ scroll: false, preserveIndex: savedSearchIndex >= 0 ? savedSearchIndex : undefined });
            disposeSelectionCopy = installSelectionCopy(outputDiv, feedbackGeneration(), { ...options, context: effectiveContext });
            finishReadingRender(options.readingState, preservedReading, sameSourceDocument ? undefined : options.initialZoom);
            committedThemeRevision = themeRevision;
            lastCommittedTheme = activeTheme;
            lastThemeReconcileFailed = false;
            renderFailedOnlyDueToTheme = false;
            themeFailedRenderGeneration = null;
            completedRenderGeneration = callId;
            renderStatus = 'completed';
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
            logToSwift(`[Source View] Rendered ${text.length} characters`);
        } catch (e) {
            renderStatus = 'failed';
            renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
            renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
            ++publishedSurfaceId;
            committedDomGeneration = 0;
            pendingProgressiveDirection = 'none';
            abortReadingRender();
            logToSwift('JS Error during source rendering');
            clearAuxiliaryUIOnFailure(outputDiv);
            const labels = rendererLabels();
            outputDiv.innerHTML = `<div class="source-render-error"><h3>${escapeHtml(labels.sourceRenderingError)}</h3><p class="render-error-guidance">${escapeHtml(labels.sourceRenderingErrorGuidance)}</p><details class="render-error-details"><summary>${escapeHtml(labels.technicalDetails)}</summary><pre>${escapeHtml(String(e))}</pre></details></div>`;
            pruneDisconnectedDiffMarks(outputDiv);
            const errNode = outputDiv.querySelector('.source-render-error');
            if (errNode) markRendererOwned(errNode, 'error-node');
            publishCommittedFeedbackGeneration(targetFeedbackGen || undefined, capturedSourcePendingFeedbackRev, options.renderVersion);
        }
    };

    // Initialize cancellation signal and theme revision ONCE at request entry for both immediate
    // and deferred Source renders so a waiting `prepareExport` is never aborted at commit time (W13-03).
    const previousSourceSurface = capturePublishedSurfaceBeforePreCommit();
    if (activePendingDeferredRender) {
        activePendingDeferredRender.cancelled = true;
        activePendingDeferredRender.abortWait.abort();
        activePendingDeferredRender = null;
    }
    const callId = ++renderGeneration;
    abortActiveWork(true);
    currentThemeRefreshOwnerRender = null;
    currentThemeRefresh = Promise.resolve();
    currentThemeRefreshGen = callId;
    const startThemeRev = ++themeRevision;
    abortStaleExportWaits();
    renderStatus = 'pending';
    lastThemeReconcileFailed = false;
    renderFailedOnlyDueToTheme = false;
    themeFailedRenderGeneration = null;
    renderStatusDocumentGeneration = targetFeedbackGen || options.documentGeneration || undefined;
    renderStatusRenderVersion = typeof options.renderVersion === 'number' ? options.renderVersion : undefined;
    if (willDeferSource && outputDivAtStart) {
        // Defer same-file automatic Quick Look Source View refreshes before rotating copy or
        // feedback generations while the current root has an active selection or pending copy (W12-01, W22-01, W24-01).
        const startFeedbackEpoch = feedbackEpoch;
        const deferredSourceEntry: PendingDeferredRender = {
            callId,
            targetFeedbackGen,
            previousSurface: previousSourceSurface,
            cancelled: false,
            committed: false,
            abortWait: new AbortController(),
            restoreReading: false,
        };
        activePendingDeferredRender = deferredSourceEntry;
        const isCurrent = () =>
            callId === renderGeneration
            && startFeedbackEpoch === feedbackEpoch
            && !deferredSourceEntry.cancelled;
        const deferred = (async () => {
            const safe = await waitForSafeCommit(outputDivAtStart, isCurrent, deferredSourceEntry.abortWait.signal);
            if (!safe || !isCurrent()) return;
            if (documentSelection(outputDivAtStart) || copyPending(outputDivAtStart)) return;
            deferredSourceEntry.committed = true;
            if (activePendingDeferredRender === deferredSourceEntry) {
                activePendingDeferredRender = null;
            }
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
    if (isPrintingActive && publishedSurfaceId === activePrintSurfaceId && feedbackEpoch === activePrintEpoch) {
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
        requestedThemeMode = 'system';
        ensureSystemColorSchemeListener();
        normalizedTheme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches
            ? 'dark' : 'default';
    } else if (theme === 'dark') {
        requestedThemeMode = 'dark';
    } else {
        requestedThemeMode = 'light';
        if (theme === 'light') {
            normalizedTheme = 'default';
        }
    }
    activeTheme = normalizedTheme === 'dark' ? 'dark' : 'default';
    document.documentElement.setAttribute('data-theme', normalizedTheme);
    // Keep Source View wrapper classes synchronized during live theme changes (#89).
    const isDark = activeTheme === 'dark';
    document.querySelectorAll('.source-diff-wrap, .source-print-wrap').forEach((el) => {
        el.classList.toggle('source-view-dark', isDark);
        el.classList.toggle('source-view-light', !isDark);
    });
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
            currentThemeRefreshOwnerRender = currentRender;
            currentThemeRefresh = currentRender.then(() => {});
        } else {
            currentThemeRefreshOwnerRender = null;
            const hasRegisteredMermaidSvg = (container: Element): boolean =>
                Array.from(container.querySelectorAll('.mermaid')).some(
                    el => originalDiagramSource(el)?.language === 'mermaid' && !!el.querySelector('svg')
                );
            const hasRegisteredThemeDiagramsIn = (container: Element): boolean =>
                container.matches('.vega-diagram')
                || (container.matches('.mermaid') && originalDiagramSource(container)?.language === 'mermaid')
                || !!container.querySelector('.vega-diagram')
                || Array.from(container.querySelectorAll('.mermaid')).some(el => originalDiagramSource(el)?.language === 'mermaid');
            const focusedHost = focusedDiagramHostForRoot(outputDiv);
            const hasThemeDiagrams = hasRegisteredThemeDiagramsIn(outputDiv)
                || !!(focusedHost && hasRegisteredThemeDiagramsIn(focusedHost));
            if (!hasThemeDiagrams) {
                // Pure CSS-only theme change: keep existing text nodes, Find highlight spans,
                // active DOM selections, and pending copy receipts completely intact (W12-02),
                // while transferring any still-pending selection- or focus-deferred Find refresh
                // onto the new theme revision so it is never silently cancelled (W16-14).
                committedThemeRevision = myThemeRev;
                lastCommittedTheme = activeTheme;
                lastThemeReconcileFailed = false;
                if (
                    renderFailedOnlyDueToTheme
                    && themeFailedRenderGeneration === gen
                    && gen === renderGeneration
                    && renderStatus === 'failed'
                    && committedDomGeneration === gen
                ) {
                    renderFailedOnlyDueToTheme = false;
                    themeFailedRenderGeneration = null;
                    completedRenderGeneration = gen;
                    renderStatus = 'completed';
                }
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
                el => {
                    prepareSVGImages([el], refreshOptions);
                    prepareRenderedImages([el], refreshOptions);
                },
                { protectSelection: currentContext === 'quicklook', signal: themeSignal }
            ).then((outcome) => {
                if (outcome === 'committed' && isCurrent()) {
                    if (!disposeMermaidLayout && hasRegisteredMermaidSvg(outputDiv)) {
                        disposeMermaidLayout = installMermaidLayout(outputDiv, { onlyRegisteredHosts: true });
                    }
                    committedThemeRevision = myThemeRev;
                    lastCommittedTheme = activeTheme;
                    lastThemeReconcileFailed = false;
                    if (
                        renderFailedOnlyDueToTheme
                        && themeFailedRenderGeneration === gen
                        && gen === renderGeneration
                        && renderStatus === 'failed'
                        && committedDomGeneration === gen
                    ) {
                        renderFailedOnlyDueToTheme = false;
                        themeFailedRenderGeneration = null;
                        completedRenderGeneration = gen;
                        renderStatus = 'completed';
                    }
                    if (followSnapshot) followSnapshot.renderedTheme = activeTheme;
                } else if (outcome === 'failed' && isCurrent()) {
                    lastThemeReconcileFailed = true;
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
                        revealCollapsed: false,
                    });
                }
            });
        }
    } else {
        committedThemeRevision = myThemeRev;
        lastCommittedTheme = activeTheme;
        lastThemeReconcileFailed = false;
        renderFailedOnlyDueToTheme = false;
        themeFailedRenderGeneration = null;
        currentThemeRefreshOwnerRender = null;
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

function hasOwnedUiControlAncestor(node: Node | null): boolean {
    let cur: Element | null = node instanceof Element ? node : node?.parentElement ?? null;
    while (cur) {
        if (isRendererOwned(cur, 'ui-control') || isRendererOwned(cur, 'blockquote-placeholder')) return true;
        cur = cur.parentElement;
    }
    return false;
}

function handleAnchorClick(e: Event): void {
    const target = e.target as HTMLElement | null;
    // Never intercept renderer-owned feedback, copy, or diagram controls inside or adjacent to links (W31-08).
    if (hasOwnedUiControlAncestor(target)) return;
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
        const focusDialog = document.querySelector('body > section#diagram-focus[role="dialog"]');
        const fromFocusDialog = !!focusDialog && focusDialog.contains(anchorEl);
        // Empty fragment `#` (e.g. `[Back to top](#)`) closes Focus if open and scrolls to top (W5-24, W23-15).
        if (!targetId) {
            pendingProgressiveAnchorClick = null;
            const focusReturnState = fromFocusDialog ? activeDiagramFocusReadingState() : undefined;
            if (fromFocusDialog) closeDiagramFocus({ restoreState: false });
            jumpToReadingTop(focusReturnState);
            return;
        }
        // Preserve diagram-local fragment navigation inside Diagram Focus without closing the dialog (W23-15).
        if (fromFocusDialog && focusDialog) {
            const escapedId = typeof CSS !== 'undefined' && typeof CSS.escape === 'function' ? CSS.escape(targetId) : targetId;
            let localTarget: Element | null = null;
            try {
                localTarget = focusDialog.querySelector(`#${escapedId}`);
            } catch {
                localTarget = Array.from(focusDialog.querySelectorAll('[id]')).find(el => el.id === targetId) ?? null;
            }
            if (localTarget) {
                pendingProgressiveAnchorClick = null;
                const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
                localTarget.scrollIntoView({ behavior: reduced ? 'auto' : 'smooth', block: 'center', inline: 'center' });
                return;
            }
        }
        const resolved = resolveAnchorForCurrentGeneration(targetId);
        if (resolved.deferred) {
            pendingProgressiveAnchorClick = {
                targetId,
                isMathRef: isMathReferenceAnchor(anchorEl),
                fromFocusDialog,
                focusReturnState: fromFocusDialog ? activeDiagramFocusReadingState() : undefined,
                generation: renderGeneration,
                documentIdentity: renderedDocumentIdentity,
                navRevision: getReadingNavigationRevision(),
            };
            return;
        }
        pendingProgressiveAnchorClick = null;
        const targetElement = resolved.element;
        if (targetElement) {
            // Promote BOTH standalone (.math-reference-link) and compound (.math-reference-links a)
            // equation references to their complete enclosing formula (W9-25).
            const scrollTarget = isMathReferenceAnchor(anchorEl)
                ? targetElement.closest<HTMLElement>('.flux-math-source') || targetElement
                : targetElement;
            const focusReturnState = fromFocusDialog ? activeDiagramFocusReadingState() : undefined;
            if (fromFocusDialog) closeDiagramFocus({ restoreState: false });
            if (jumpToReadingTarget(scrollTarget, focusReturnState)) {
                recordEarlyJumpRevealTarget(scrollTarget);
            } else if (isHistorySurfaceCommitted() && scrollTarget.isConnected) {
                showMissingSectionNotice(targetId, 'hidden');
            }
        } else {
            showMissingSectionNotice(targetId);
        }
        return;
    }

    e.preventDefault();
    e.stopPropagation();

    const linkBridge = window.webkit?.messageHandlers?.linkClicked;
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

const onDetailsToggle = (event: Event) => {
    const preview = shellElementById('markdown-preview');
    if (event.target instanceof Element && event.target.tagName === 'DETAILS' && preview?.contains(event.target)) {
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
    }
};

window.setZoomLevel = function (level: number, point?: ZoomPoint) {
    helpOverlay?.cancelPendingHold();
    if (!Number.isFinite(level)) return;
    setReadingZoom(level, point);
};
window.requestZoomLevel = function (level: number, point?: ZoomPoint) {
    helpOverlay?.cancelPendingHold();
    if (!Number.isFinite(level)) return;
    requestReadingZoom(level, point);
};
window.applyRestoredZoomLevel = function (level: number) {
    if (!Number.isFinite(level)) return;
    setReadingZoom(level, undefined, { silent: true, skipScrollAnchor: true, fromRestore: true });
};

window.resetZoomAt = point => {
    helpOverlay?.cancelPendingHold();
    if (helpOverlay?.isOpen()) {
        clearPinchSession();
        return null;
    }
    return resetZoomAt(point, isDiagramFocusOpen() ? { diagramOnly: true } : undefined);
};

window.applyPinchZoom = (base, delta, point) => {
    helpOverlay?.cancelPendingHold();
    if (helpOverlay?.isOpen()) {
        clearPinchSession();
        return null;
    }
    return applyPinchZoom(base, delta, point, isDiagramFocusOpen() ? { diagramOnly: true } : undefined);
};
window.requestPinchZoom = (base, delta, point) => {
    helpOverlay?.cancelPendingHold();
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

const onDocumentKeydown = (e: KeyboardEvent) => {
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
        if (isDiagramFocusOpen()) { stepFocusedDiagram(READING_ZOOM_STEP_DELTA); return; }
        applyZoomLevel(getCurrentReadingZoom() + READING_ZOOM_STEP_DELTA);
    }
    else if (isCommandOrControlOnly(e, { allowShift: true }) && (e.key === '-' || e.key === '_')) {
        e.preventDefault();
        if (helpOverlay?.isOpen()) return;
        if (isDiagramFocusOpen()) { stepFocusedDiagram(-READING_ZOOM_STEP_DELTA); return; }
        applyZoomLevel(getCurrentReadingZoom() - READING_ZOOM_STEP_DELTA);
    }
};

let currentDefaultCopyFormat: DefaultCopyFormat = 'rich-text';
window.setDefaultCopyFormat = function (format: string) {
    ++defaultCopyFormatRevision;
    currentDefaultCopyFormat = format === 'markdown' || format === 'plain-text' ? format : 'rich-text';
};

const onDocumentCopy = (e: ClipboardEvent) => {
    const { context, documentFormat } = document.documentElement.dataset;
    const usePreference = documentFormat === 'markdown' && (context === 'app' || context === 'quicklook');
    copySelectionWithFormat(e, shellElementById('markdown-preview'), usePreference ? currentDefaultCopyFormat : 'rich-text');
};

window.setFontSize = function (px: number) {
    ++fontSizeRevision;
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv && Number.isFinite(px)) {
        applyRootFontSize(outputDiv, px);
        return true;
    }
    return false;
};

window.adjustFontSize = function (delta: number) {
    ++fontSizeRevision;
    const outputDiv = shellElementById('markdown-preview');
    if (outputDiv && Number.isFinite(delta)) {
        const explicitSource = parseFloat(outputDiv.style.getPropertyValue('--source-font-size') || '');
        const current = (outputDiv.classList.contains('source-mode') && Number.isFinite(explicitSource))
            ? explicitSource
            : (parseFloat(getComputedStyle(outputDiv).fontSize) || (outputDiv.classList.contains('source-mode') ? 13 : 16));
        applyRootFontSize(outputDiv, current + delta);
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
        searchUI?.hide({ restoreFocus: false });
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
window.toggleSearch = function (): boolean {
    if (searchUI?.isSearchVisible()) {
        searchUI.hide();
        return false;
    }
    return window.showSearch();
};
window.toggleSearchWithStatus = function (): 'opened' | 'closed' | 'blocked' | 'unavailable' {
    if (searchUI?.isSearchVisible()) {
        searchUI.hide();
        return 'closed';
    }
    if (currentContext === 'finder' || document.documentElement.getAttribute('data-context') === 'finder') {
        searchUI?.hide({ restoreFocus: false });
        return 'unavailable';
    }
    if (window.isSearchBlockedByOverlay()) {
        return 'blocked';
    }
    return window.showSearch() ? 'opened' : 'unavailable';
};
window.getReadingZoom = function (): number {
    return getCurrentReadingZoom();
};

window.showHelp = function (): boolean {
    if (currentContext === 'finder' || document.documentElement.getAttribute('data-context') === 'finder') {
        helpOverlay?.hide();
        return false;
    }
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return false; }
    }
    try {
        return helpOverlay.show();
    } catch {
        return false;
    }
};
window.hideHelp = function () { if (helpOverlay) helpOverlay.hide(); };
window.toggleHelp = function (): boolean {
    if (currentContext === 'finder' || document.documentElement.getAttribute('data-context') === 'finder') {
        helpOverlay?.hide();
        return false;
    }
    if (!helpOverlay) {
        try { helpOverlay = new HelpOverlay(); } catch { return false; }
    }
    try {
        return helpOverlay.toggle();
    } catch {
        return false;
    }
};

const onAfterPrint = () => {
    document.documentElement.style.removeProperty('--print-font-size');
};

logToSwift('rendererReady');

window.navigateDocumentPosition = function (position: DocumentPosition): boolean {
    const root = shellElementById('markdown-preview');
    if (!root) return false;
    // Refuse navigation on invalidated, failed, or not-yet-committed generations so an old file's
    // DOM is never scrolled or acknowledged for a pending next document (W23-08).
    if (renderStatus === 'invalidated' || renderStatus === 'failed') return false;
    if (renderGeneration > 0 && committedDomGeneration !== renderGeneration) return false;
    const progressiveActive = pendingProgressiveDirection !== 'none';
    const hasPendingProgressiveLine = (ln: number): boolean => {
        for (let b = pendingProgressiveNextBatch; b < pendingProgressiveSpansByBatch.length; b++) {
            for (const [s, e] of pendingProgressiveSpansByBatch[b]) {
                if (s <= ln && ln <= e) return true;
            }
        }
        return false;
    };
    const anchorResolution = position.line === undefined && position.anchor
        ? resolveAnchorForCurrentGeneration(position.anchor)
        : null;
    if (anchorResolution?.deferred) return false;
    const isTsvPreview = document.documentElement.getAttribute('data-document-format') === 'tsv'
        && !root.classList.contains('source-mode')
        && !root.querySelector('pre[data-tsv-source="true"]');
    const target = position.line !== undefined
        ? findSourceLineTarget(root, position.line, {
            progressiveDirection: pendingProgressiveDirection,
            hasPendingLine: progressiveActive ? hasPendingProgressiveLine : undefined,
            exactOnly: isTsvPreview,
        })
        : anchorResolution?.element ?? null;
    if (!target || !root.contains(target)) {
        // F-12 & R42 F-04: Support exact line jumps inside TSV Source view (`<pre data-tsv-source="true">`)
        // using zoom-normalized `readingRect` coordinates and the live `--reading-scroll-top` inset
        // without altering tabs, newlines, or copy/export text.
        if (position.line !== undefined) {
            const tsvPre = root.querySelector<HTMLPreElement>('pre[data-tsv-source="true"]');
            if (tsvPre && root.contains(tsvPre)) {
                if (typeof getComputedStyle === 'function') {
                    const computed = getComputedStyle(tsvPre);
                    if (computed.display === 'none' || computed.visibility === 'hidden' || computed.visibility === 'collapse') {
                        return false;
                    }
                }
                const firstLineNum = Number(tsvPre.dataset.sourceLineStart || '1');
                const span = resolveTSVSourceLineSpan(tsvPre.textContent || '', position.line, firstLineNum);
                if (!span) return false;
                const textRange = buildTextRangeForOffsets(tsvPre, span.startOffset, span.endOffset);
                if (!textRange) return false;
                pendingProgressiveAnchorClick = null;
                revealCollapsedAncestors(tsvPre, { focus: false });
                const hasLayout = readingRect(root).height > 0;
                const preRect = readingRect(tsvPre);
                const rangeRect = typeof textRange.getBoundingClientRect === 'function'
                    ? readingRect(textRange)
                    : preRect;
                const rawScrollInset = parseFloat(
                    document.documentElement.style.getPropertyValue('--reading-scroll-top')
                    || (typeof getComputedStyle === 'function'
                        ? getComputedStyle(document.documentElement).getPropertyValue('--reading-scroll-top')
                        : '')
                    || ''
                );
                const scrollTopInset = Number.isFinite(rawScrollInset) && rawScrollInset > 0 ? rawScrollInset : 0;
                let rawTop: number;
                if (hasLayout && (rangeRect.height > 0 || rangeRect.width > 0)) {
                    rawTop = rangeRect.top + window.scrollY;
                } else if (hasLayout && preRect.height > 0 && span.totalLines > 0) {
                    const lineStep = preRect.height / span.totalLines;
                    rawTop = preRect.top + window.scrollY + span.localIndex * lineStep;
                } else {
                    rawTop = preRect.top + window.scrollY;
                }
                const targetTop = Math.max(0, Math.round(rawTop - scrollTopInset));
                const requestedLeft = window.scrollX;
                if (typeof window.scrollTo === 'function') {
                    try { window.scrollTo({ top: targetTop, left: requestedLeft, behavior: 'auto' }); }
                    catch { window.scrollTo(requestedLeft, targetTop); }
                } else {
                    tsvPre.scrollIntoView({ behavior: 'auto', block: 'start' });
                }
                recordProgrammaticJumpScroll(targetTop, requestedLeft);
                markExplicitReadingNavigation();
                recordEarlyJumpRevealTarget(tsvPre);
                return true;
            }
        }
        return false;
    }
    pendingProgressiveAnchorClick = null;
    revealCollapsedAncestors(target, { focus: false });
    if (isAuthorHiddenElement(target, root, { includeAriaHidden: false })) {
        return false;
    }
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
    const requestedTop = Math.max(0, Math.round(target.getBoundingClientRect().top + window.scrollY));
    const requestedLeft = window.scrollX;
    target.scrollIntoView({ behavior: 'auto', block: 'start' });
    recordProgrammaticJumpScroll(requestedTop, requestedLeft);
    markExplicitReadingNavigation();
    recordEarlyJumpRevealTarget(target);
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
    | 'restoreReadingStateWithResult'
    | 'restoreLegacyScrollOffset'
    | 'bindReadingDocumentIdentity'
    | 'bindReadingDocumentIdentityWithResult'
    | 'resyncScrollPosition'
    | 'navigateReadingHistory'
    | 'updateReadingNavigation'
    | 'blockCopyResult'
    | 'setFeedbackGeneration'
> = {
    stepReadingZoom: (delta: number | null) => {
        helpOverlay?.cancelPendingHold();
        // Enforce modal ownership in the exported Swift-facing command as well as DOM keydown (W18-04).
        if (helpOverlay?.isOpen()) return null;
        if (stepFocusedDiagram(delta)) return null;
        const level = delta === null ? 1 : Math.max(0.5, Math.min(3, getCurrentReadingZoom() + delta));
        window.requestZoomLevel(level);
        return level;
    },
    closeDiagramFocus,
    scrollReadingSurface: (x: number, y: number) => {
        // Cancel pending Cmd/Ctrl Help hold on modifier-scroll gestures (W22-35).
        helpOverlay?.cancelPendingHold();
        // While Help owns modal focus, route scroll inside the Help modal without pausing
        // background Follow or scrolling the background document (W22-30).
        if (helpOverlay?.isOpen()) {
            helpOverlay.scrollContent(x, y);
            return;
        }
        // Explicit native Ctrl+wheel document scrolling must pause active Follow mode (S5-12)
        // and count as committed viewport navigation so late diagrams do not snap back (W23-09).
        if (!isDiagramFocusOpen()) {
            followFile?.notifyUserScroll();
            if (x !== 0 || y !== 0) {
                markCommittedViewportNavigation();
            }
        }
        scrollReadingSurface(x, y);
    },
    diagramActionResult,
    captureReadingState,
    restoreReadingState,
    restoreReadingStateWithResult,
    restoreLegacyScrollOffset,
    bindReadingDocumentIdentityWithResult: (
        nextDocumentId: string,
        expectedGeneration: string,
        saved?: ReadingState
    ): BindReadingDocumentIdentityResult => {
        const result = bindReadingDocumentIdentityWithResult(nextDocumentId, expectedGeneration, saved);
        if (!result.bound) return result;
        const preview = shellElementById('markdown-preview');
        if (preview) {
            reconcileDiagramFocusReturnState(preview, result);
        }
        // W35-06: Migrate published document identity, search identity, and any matching pending
        // preserved Find index alongside reading-state identity so subsequent reloads and mode
        // switches with the canonical documentId preserve Find results and local Back history.
        const prevIdentity = renderedDocumentIdentity;
        renderedDocumentIdentity = nextDocumentId;
        if (
            lastSearchedDocumentIdentity === expectedGeneration
            || (prevIdentity !== undefined && lastSearchedDocumentIdentity === prevIdentity)
        ) {
            lastSearchedDocumentIdentity = nextDocumentId;
        }
        if (
            pendingPreservedSearch
            && (
                pendingPreservedSearch.documentIdentity === expectedGeneration
                || (prevIdentity !== undefined && pendingPreservedSearch.documentIdentity === prevIdentity)
            )
        ) {
            pendingPreservedSearch = {
                ...pendingPreservedSearch,
                documentIdentity: nextDocumentId,
            };
        }
        return result;
    },
    bindReadingDocumentIdentity: (
        nextDocumentId: string,
        expectedGeneration: string,
        saved?: ReadingState
    ): boolean => windowBridgeExports.bindReadingDocumentIdentityWithResult(nextDocumentId, expectedGeneration, saved).bound,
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
                if (activePendingDeferredRender) {
                    activePendingDeferredRender.cancelled = true;
                    activePendingDeferredRender.abortWait.abort();
                    activePendingDeferredRender = null;
                }
                deferredSearchRefresh = null;
                selectionPendingSearchRefresh = null;
                pendingPreservedSearch = null;
                hideLinkOpenFailureNotice();
                followFile?.dispose();
                followFile = undefined;
                followSnapshot = undefined;
                pendingQuickLookFollow = null;
                renderedDocumentIdentity = undefined;
                renderedViewMode = undefined;
                lastSearchedDocumentIdentity = undefined;
                setActiveSourceSnapshot(null);
                setActiveFrontMatterSnapshot(null);
                lastFrontMatterTruncated = false;
                ++feedbackEpoch;
                ++renderGeneration;
                abortActiveWork(true);
                clearDiagramThemeRefreshCache();
                renderStatus = 'invalidated';
                renderStatusDocumentGeneration = undefined;
                renderStatusRenderVersion = undefined;
                committedDomGeneration = 0;
                pendingProgressiveDirection = 'none';
                currentThemeRefreshOwnerRender = null;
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

// R40 F-15: Replace any prior module-instance document/window listeners atomically when the
// renderer entry is re-evaluated on the same Document (e.g. Jest `resetModules()`), preventing
// duplicate click/keydown/copy/observer handlers from accumulating across tests.
const RENDERER_DOCUMENT_LISTENERS_KEY = Symbol.for('flux.markdown.rendererDocumentListeners');
const listenerHost = document as Document & { [RENDERER_DOCUMENT_LISTENERS_KEY]?: () => void };
listenerHost[RENDERER_DOCUMENT_LISTENERS_KEY]?.();

document.addEventListener('selectionchange', onPrintSelectionChange);
document.addEventListener('flux-overlay-changed', onFluxOverlayChanged);
document.addEventListener('click', handleAnchorClick, { capture: true, passive: false });
document.addEventListener('toggle', onDetailsToggle, true);
document.addEventListener('keydown', onDocumentKeydown);
document.addEventListener('copy', onDocumentCopy);
window.addEventListener('beforeprint', onBeforePrint);
window.addEventListener('afterprint', onAfterPrintRestore);
window.addEventListener('afterprint', onAfterPrint);
const disposeLinkStatusBar = installLinkStatusBar();
let disposeErrorFeedback: (() => void) | undefined;
const onDomContentLoadedErrorFeedback = () => {
    if (document.body) disposeErrorFeedback = installErrorFeedback(document.body, { requireOwned: true });
};
if (document.body) disposeErrorFeedback = installErrorFeedback(document.body, { requireOwned: true });
else document.addEventListener('DOMContentLoaded', onDomContentLoadedErrorFeedback, { once: true });

listenerHost[RENDERER_DOCUMENT_LISTENERS_KEY] = () => {
    // R41 F-12: Undo any active print mutations BEFORE invalidating generation state so
    // print-restore closures (which check generation/surface ownership) restore the live DOM.
    if (isPrintingActive) {
        isMutatingForPrint = true;
        try {
            restoreActivePrintMutations();
        } finally {
            isMutatingForPrint = false;
        }
    }
    discardStalePrintRestores();

    // R43 F-18: Invalidate outgoing entry generation and abort pending progressive/async/export
    // work BEFORE releasing mounted shell UI and listeners so a re-evaluated entry never lets
    // an older progressive render append slices or duplicate toolbars/overlays on the same document.
    ++feedbackEpoch;
    ++renderGeneration;
    ++themeRevision;
    renderStatus = 'invalidated';
    renderStatusDocumentGeneration = undefined;
    renderStatusRenderVersion = undefined;
    committedDomGeneration = 0;
    completedRenderGeneration = 0;
    pendingProgressiveDirection = 'none';
    pendingProgressiveSpansByBatch = [];
    pendingProgressiveNextBatch = 0;
    clearProgressiveAnchorState();
    if (activePendingDeferredRender) {
        activePendingDeferredRender.cancelled = true;
        activePendingDeferredRender.abortWait.abort();
        activePendingDeferredRender = null;
    }
    deferredSearchRefresh = null;
    selectionPendingSearchRefresh = null;
    pendingPreservedSearch = null;
    abortActiveWork(true);
    abortStaleExportWaits();
    currentThemeRefreshOwnerRender = null;
    currentThemeRefresh = Promise.resolve();
    clearDiagramThemeRefreshCache();
    setActiveSourceSnapshot(null);
    setActiveFrontMatterSnapshot(null);

    closeDiagramFocus({ restoreState: false });
    hideLinkOpenFailureNotice();
    hideLinkStatusBar();
    followFile?.dispose(); followFile = undefined; followSnapshot = undefined;
    disposeBlockCopy();
    disposeSelectionCopy?.(); disposeSelectionCopy = undefined;
    disposeMermaidLayout?.(); disposeMermaidLayout = undefined;
    disposeSVGZoom?.(); disposeSVGZoom = undefined;
    disposeMathLayout?.(); disposeMathLayout = undefined;
    disposeAllDiagramActions();
    readingControls?.dispose(); readingControls = null;
    readingStatus?.dispose(); readingStatus = null;
    toc?.dispose({ removeDOM: true }); toc = null;
    searchUI?.dispose(); searchUI = null;
    searchEngine?.clear(); searchEngine = null;
    helpOverlay?.dispose(); helpOverlay = null;
    blockquoteCollapse?.dispose(); blockquoteCollapse = null;

    document.removeEventListener('selectionchange', onPrintSelectionChange);
    document.removeEventListener('flux-overlay-changed', onFluxOverlayChanged);
    document.removeEventListener('click', handleAnchorClick, { capture: true });
    document.removeEventListener('toggle', onDetailsToggle, true);
    document.removeEventListener('keydown', onDocumentKeydown);
    document.removeEventListener('copy', onDocumentCopy);
    window.removeEventListener('beforeprint', onBeforePrint);
    window.removeEventListener('afterprint', onAfterPrintRestore);
    window.removeEventListener('afterprint', onAfterPrint);
    document.removeEventListener('DOMContentLoaded', onDomContentLoadedErrorFeedback);
    disposeLinkStatusBar();
    disposeErrorFeedback?.();
    disposeErrorFeedback = undefined;
};
