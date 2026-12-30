import { readingRect, viewportScrollMarginTop } from './reading-geometry';
import { isRendererOwned } from './renderer-owned';
import { cancelPendingReadingZoom, getCurrentReadingZoom, getReadingZoomRevision, hasQueuedDocumentZoom, isLastReadingZoomFromRestore, setReadingZoom } from './reading-zoom';
import { feedbackGeneration, isFeedbackCommitPending } from './error-feedback';
import { workflowButton, workflowLabels } from './reading-workflow-ui';
import { isCommandOnly } from './keyboard-shortcuts';
import { revealCollapsedAncestors } from './blockquote-collapse';
import { buildTextRangeForOffsets, findSourceLineTarget, resolveTSVSourceLineSpan } from './position-navigation';
import { updateReadingControlsLayout, shellElementById } from './reading-controls';
import { findElementByAnchor, findElementByExactId } from './anchor-navigation';

export interface ReadingState { id: string; hash: string; index: number; top: number; scrollY: number; zoom: number; sourceLine?: number; mode?: 'preview' | 'source'; kind?: 'heading' | 'block' }
let documentId='';
let committedDocumentId='';
let localDocumentIdentity='';
let committedLocalDocumentIdentity='';
let history: ReadingState[]=[];
let cursor=-1;
let restoring=false;
let resyncing=false;
let rendering=false;
let renderDomCommitted=false;
let committedScrollY=0;
let committedScrollX=0;
let renderStartScrollY=0;
let renderStartScrollX=0;
let preCommitSameDoc=false;
let preCommitSameDocScrollMoved=false;
let renderAnchor: ReadingState | undefined;
let renderStartZoomRev = 0;
let renderStartHadQueuedZoom = false;
let readingNavigationRevision = 0;
let renderStartNavigationRev = 0;
let userScrollInputRevision = 0;
let renderStartUserInputRev = 0;
let saveTimer: ReturnType<typeof setTimeout> | undefined;
let nativeHistory=false;
let localHistoryFallback=false;
let cachedNativeNavigation: { back: boolean; forward: boolean } | null = null;
let readingEpoch = 0;
let resyncFrameId: number | null = null;
let restoreOuterFrameId: number | null = null;
let restoreInnerFrameId: number | null = null;
let expectedProgrammaticScroll: {
    epoch: number;
    docId: string;
    top: number;
    left: number;
    requestedTop: number;
    requestedLeft: number;
    allowAnyPositionOnce?: boolean;
    allowUntilUserInput?: boolean;
} | null = null;
let programmaticFindScrollSettleTimer: ReturnType<typeof setTimeout> | undefined;

function clearProgrammaticFindScrollTimer(): void {
    if (programmaticFindScrollSettleTimer !== undefined) {
        clearTimeout(programmaticFindScrollSettleTimer);
        programmaticFindScrollSettleTimer = undefined;
    }
}

function clearScheduledScrollFrames(): void {
    if (resyncFrameId !== null) { cancelAnimationFrame(resyncFrameId); resyncFrameId = null; }
    if (restoreOuterFrameId !== null) { cancelAnimationFrame(restoreOuterFrameId); restoreOuterFrameId = null; }
    if (restoreInnerFrameId !== null) { cancelAnimationFrame(restoreInnerFrameId); restoreInnerFrameId = null; }
}

export function cancelPendingReadingFrames(): void {
    ++readingEpoch;
    expectedProgrammaticScroll = null;
    clearProgrammaticFindScrollTimer();
    clearScheduledScrollFrames();
    if (saveTimer !== undefined) { clearTimeout(saveTimer); saveTimer = undefined; }
}

export function isReadingRenderInProgress(): boolean {
    return rendering;
}
function blocks(): HTMLElement[] {
    const root=shellElementById('markdown-preview');
    if(!root)return [];
    if(root.classList.contains('source-mode')){
        // Exclude exiting diff rows during removal animation so source anchors bind only to live rows (W25-12).
        const rows=Array.from(root.querySelectorAll<HTMLElement>('.source-diff-line'))
            .filter(row=>!row.classList.contains('diff-exiting') && !isRendererOwned(row, 'diff-marker'));
        if(rows.length)return rows;
    }
    const out: HTMLElement[] = [];
    for (let cur = root.firstChild; cur; cur = cur.nextSibling) {
        if (cur instanceof HTMLElement) out.push(cur);
    }
    return out;
}
const FINGERPRINT_BLOCK_SELECTOR = 'p,div,li,tr,td,th,h1,h2,h3,h4,h5,h6,blockquote,pre,dt,dd';

function hasOwnedIgnoredAncestor(node: Element | null, boundary: Element): boolean {
    let cur: Element | null = node;
    while (cur) {
        if (isRendererOwned(cur, 'diff-marker') || isRendererOwned(cur, 'ui-control')) return true;
        if (cur === boundary) break;
        cur = cur.parentElement;
    }
    return false;
}

/**
 * Derives a stable discriminator for an `<img>` from its authored source reference (stripping
 * transient `?v=<digits>` render-version query params) so image-only paragraphs and distinct
 * images sharing an alt string hash uniquely without persisting raw paths (R44 F-09).
 */
function stableImageFingerprintToken(el: Element): string {
    const orig = (el.getAttribute('data-original-image-source') || '').trim();
    if (orig) return orig;
    const raw = (el.getAttribute('src') || '').trim();
    if (!raw) return '';
    // R46 F-16: Only strip synthetic `?v=<digits>` cache-bust query params appended by our own
    // `local-md://` resolver; preserve author-supplied query parameters (such as `?v=1` vs `?v=2`)
    // on remote HTTP/HTTPS URLs so distinct remote image versions keep distinct fingerprints.
    if (!/^local-md:\/\//i.test(raw)) return raw;
    const hashIdx = raw.indexOf('#');
    const basePart = hashIdx >= 0 ? raw.slice(0, hashIdx) : raw;
    const fragPart = hashIdx >= 0 ? raw.slice(hashIdx) : '';
    const qIdx = basePart.indexOf('?');
    if (qIdx < 0) return raw;
    const pathPart = basePart.slice(0, qIdx);
    const params = basePart
        .slice(qIdx + 1)
        .split('&')
        .filter(part => part.length > 0 && !/^v=\d+$/i.test(part));
    return params.length > 0 ? `${pathPart}?${params.join('&')}${fragPart}` : `${pathPart}${fragPart}`;
}

function fingerprint(element: HTMLElement): string {
    let text='';
    let lastBlockHost: Element | null = null;
    // Exclude ONLY renderer-owned UI controls and diff removal markers via WeakSet ownership
    // (never unowned class names like authored `<div class="block-copy-tools">`, R44 F-18),
    // and include both `<img alt>` and stable image source discriminators so distinct image-only
    // or same-alt blocks hash uniquely across insertions and renderVersion changes (W30-12, R44 F-09).
    const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT,{acceptNode:node=>{
        if (node.nodeType === Node.ELEMENT_NODE) {
            const el = node as Element;
            if (el.matches('style,script') || hasOwnedIgnoredAncestor(el, element)) {
                return NodeFilter.FILTER_REJECT;
            }
            if (el.tagName === 'IMG' && el.getAttribute('aria-hidden') !== 'true') {
                const hasAlt = (el.getAttribute('alt') || '').trim().length > 0;
                const hasSrc = stableImageFingerprintToken(el).length > 0;
                if (hasAlt || hasSrc) return NodeFilter.FILTER_ACCEPT;
            }
            return NodeFilter.FILTER_SKIP;
        }
        const parent = node.parentElement;
        if (!parent) return NodeFilter.FILTER_ACCEPT;
        if (parent.closest('style,script')) return NodeFilter.FILTER_REJECT;
        if (hasOwnedIgnoredAncestor(parent, element)) return NodeFilter.FILTER_REJECT;
        return NodeFilter.FILTER_ACCEPT;
    }});
    let node:Node | null;
    while(text.length<4096 && (node=walker.nextNode())){
        const isImg = node.nodeType === Node.ELEMENT_NODE;
        let chunk: string;
        if (isImg) {
            const el = node as Element;
            const alt = (el.getAttribute('alt') || '').trim();
            const imgRef = stableImageFingerprintToken(el);
            chunk = imgRef ? (alt ? `${alt}\u0000img:${imgRef}` : `\u0000img:${imgRef}`) : alt;
        } else {
            chunk = node.textContent || '';
        }
        if (!chunk) continue;
        // Avoid inserting synthetic spaces at renderer-created inline boundaries (e.g. Find
        // highlighting splitting `alphabet` into `al` + `pha` + `bet`), separating only distinct
        // block descendants or inline image alt tokens when needed (W9-14, W30-12).
        const host = (isImg ? (node as Element) : node.parentElement)?.closest(FINGERPRINT_BLOCK_SELECTOR) ?? element;
        if (text && ((lastBlockHost && host !== lastBlockHost) || isImg) && !/\s$/.test(text) && !/^\s/.test(chunk)) {
            text += ' ';
        }
        text += chunk;
        lastBlockHost = host;
    }
    let value=2166136261;
    const normalized=text.replace(/\s+/g,' ').trim().slice(0,4096);
    // Hash every UTF-16 code unit so supplementary Unicode characters (e.g. 😀 vs 😁)
    // incorporate both surrogates while preserving identical hashes for existing BMP snapshots (W12-12).
    for(let i=0;i<normalized.length;i++)value=Math.imul(value^normalized.charCodeAt(i),16777619);
    return (value>>>0).toString(16);
}
const MAX_SNAPSHOT_ID_UTF8_BYTES = 1024;
const snapshotUtf8Encoder = typeof TextEncoder !== 'undefined' ? new TextEncoder() : null;

function utf8ByteLength(value: string): number {
    if (snapshotUtf8Encoder) return snapshotUtf8Encoder.encode(value).length;
    let bytes = 0;
    for (let i = 0; i < value.length; i++) {
        const code = value.charCodeAt(i);
        if (code < 0x80) bytes += 1;
        else if (code < 0x800) bytes += 2;
        else if (code >= 0xd800 && code <= 0xdbff && i + 1 < value.length) {
            bytes += 4;
            i++;
        } else {
            bytes += 3;
        }
    }
    return bytes;
}

/**
 * Keeps DOM IDs intact while omitting IDs longer than the native 1,024 UTF-8 byte ceiling
 * from serialized reading snapshots so fingerprint, index, sourceLine and offsets still persist (W7-19).
 */
export function sanitizeReadingSnapshot(state: ReadingState): ReadingState {
    if (!state.id || utf8ByteLength(state.id) <= MAX_SNAPSHOT_ID_UTF8_BYTES) {
        return state;
    }
    return { ...state, id: '' };
}

function resolveOwnedTableRow(el: Element | null | undefined, root: HTMLElement | null): HTMLElement | null {
    if (!el || !root || !root.contains(el)) return null;
    const row = el.closest('tr');
    if (!(row instanceof HTMLElement) || !root.contains(row)) return null;
    if (!row.hasAttribute('data-source-line')) return null;
    if (isRendererOwned(root, 'rendered-root') && !isRendererOwned(row, 'source-range')) return null;
    const parsed = Number(row.getAttribute('data-source-line') || '');
    return Number.isInteger(parsed) && parsed > 0 ? row : null;
}

function findVisibleOwnedTableRow(container: HTMLElement | undefined, root: HTMLElement | null, top: number): HTMLElement | null {
    if (!container || !root) return null;
    const table = container.tagName === 'TABLE'
        ? container
        : (container.classList.contains('tsv-preview') || isRendererOwned(container, 'ui-wrapper')
            ? container.querySelector<HTMLElement>('table')
            : null);
    if (!table || !root.contains(table)) return null;
    for (const row of Array.from(table.querySelectorAll<HTMLElement>('tr[data-source-line]'))) {
        if (resolveOwnedTableRow(row, root) !== row) continue;
        if (readingRect(row).bottom > top) return row;
    }
    return null;
}

function activeTsvSourcePre(root: HTMLElement | null): HTMLPreElement | null {
    if (!root || !root.classList.contains('source-mode')) return null;
    if (root.querySelector('.source-diff-line')) return null;
    const pre = root.querySelector<HTMLPreElement>('pre[data-tsv-source="true"]');
    return pre && root.contains(pre) ? pre : null;
}

function measureTsvSourceLineRect(
    pre: HTMLPreElement,
    lineNumber: number,
    firstLineNum: number
): { top: number; bottom: number; lineText: string } | null {
    const text = pre.textContent || '';
    const span = resolveTSVSourceLineSpan(text, lineNumber, firstLineNum);
    if (!span) return null;
    const lineText = text.slice(span.startOffset, span.endOffset);
    const range = buildTextRangeForOffsets(pre, span.startOffset, span.endOffset);
    if (range && typeof range.getBoundingClientRect === 'function') {
        const rr = readingRect(range);
        if (rr.height > 0 || rr.width > 0) {
            return { top: rr.top, bottom: rr.bottom, lineText };
        }
    }
    const preRect = readingRect(pre);
    if (preRect.height > 0 && span.totalLines > 0) {
        const lineStep = preRect.height / span.totalLines;
        const top = preRect.top + span.localIndex * lineStep;
        return { top, bottom: top + lineStep, lineText };
    }
    return { top: preRect.top, bottom: preRect.bottom, lineText };
}

function countTsvSourceLines(text: string): number {
    if (!text.length) return 0;
    let lines = 0;
    let lineStart = 0;
    for (let i = 0; i < text.length; i++) {
        const ch = text.charCodeAt(i);
        if (ch === 13 || ch === 10) {
            if (ch === 13 && i + 1 < text.length && text.charCodeAt(i + 1) === 10) i++;
            lines++;
            lineStart = i + 1;
        }
    }
    if (lineStart < text.length) lines++;
    return lines;
}

function hashNormalizedString(raw: string): string {
    let value = 2166136261;
    const normalized = raw.replace(/\s+/g, ' ').trim().slice(0, 4096);
    for (let i = 0; i < normalized.length; i++) {
        value = Math.imul(value ^ normalized.charCodeAt(i), 16777619);
    }
    return (value >>> 0).toString(16);
}

function captureVisibleTsvSourceLine(
    pre: HTMLPreElement,
    readingLineTop: number
): { sourceLine: number; top: number; hash: string } | null {
    const text = pre.textContent || '';
    const totalLines = countTsvSourceLines(text);
    if (totalLines <= 0) return null;
    const firstLineNum = Math.max(1, Number(pre.dataset.sourceLineStart || '1') || 1);

    // Prefer binary search over real text-range geometry when available; otherwise fall back to
    // proportional line-step calculation against `<pre>` geometry (R63 W-F01).
    const firstMeasured = measureTsvSourceLineRect(pre, firstLineNum, firstLineNum);
    const lastMeasured = totalLines > 1
        ? measureTsvSourceLineRect(pre, firstLineNum + totalLines - 1, firstLineNum)
        : firstMeasured;
    if (!firstMeasured || !lastMeasured) return null;

    let chosenIndex = 0;
    if (totalLines > 1 && lastMeasured.bottom > firstMeasured.bottom) {
        let lo = 0;
        let hi = totalLines - 1;
        while (lo < hi) {
            const mid = (lo + hi) >>> 1;
            const m = measureTsvSourceLineRect(pre, firstLineNum + mid, firstLineNum);
            if (m && m.bottom > readingLineTop) {
                hi = mid;
            } else {
                lo = mid + 1;
            }
        }
        chosenIndex = lo;
    } else {
        const preRect = readingRect(pre);
        if (preRect.height > 0) {
            const lineStep = preRect.height / totalLines;
            if (lineStep > 0) {
                chosenIndex = Math.max(0, Math.min(totalLines - 1, Math.floor((readingLineTop - preRect.top) / lineStep)));
            }
        }
    }
    const lineNum = firstLineNum + chosenIndex;
    const finalMeasured = measureTsvSourceLineRect(pre, lineNum, firstLineNum);
    if (!finalMeasured) return null;
    return {
        sourceLine: lineNum,
        top: finalMeasured.top,
        hash: hashNormalizedString(finalMeasured.lineText),
    };
}

export function captureReadingState(): ReadingState {
    const root=shellElementById('markdown-preview');
    const list=blocks();
    const isSource=!!root?.classList.contains('source-mode');
    const rect=root && readingRect(root);
    const top=Math.max(80,shellElementById('reading-controls')?.getBoundingClientRect().bottom || 0)+8;
    const capturedZoom = hasQueuedDocumentZoom()
        ? getCurrentReadingZoom()
        : (parseFloat(root?.style.getPropertyValue('zoom') || '') || getCurrentReadingZoom());
    // R63 W-F01: TSV Source renders a single `<pre data-tsv-source="true">` without row spans.
    // Capture the exact visible TSV line and its vertical top offset so switching TSV Preview <-> Source
    // or reloading TSV Source preserves the reader's row instead of jumping back to line 1.
    const tsvPre = activeTsvSourcePre(root);
    if (tsvPre) {
        const capturedTsvLine = captureVisibleTsvSourceLine(tsvPre, top);
        if (capturedTsvLine) {
            return {
                id: '',
                hash: capturedTsvLine.hash,
                index: Math.max(0, list.indexOf(tsvPre)),
                top: capturedTsvLine.top,
                scrollY: window.scrollY,
                zoom: capturedZoom,
                mode: 'source',
                kind: 'block',
                sourceLine: capturedTsvLine.sourceLine,
            };
        }
    }
    let element=rect && document.elementFromPoint?.(Math.max(2,rect.left)+Math.min(rect.width,innerWidth-Math.max(2,rect.left))/2,Math.min(top,innerHeight-2));
    // R62 W-F02: Within a table, capture the renderer-owned row line and row-relative top
    // before climbing to the top-level container so long tables preserve row position across
    // Preview <-> Source switches and same-view reloads while keeping block index as fallback.
    let tableRow: HTMLElement | null = null;
    if(isSource){
        element=element?.closest?.('.source-diff-line') || null;
    }else{
        tableRow = resolveOwnedTableRow(element, root);
        while(element?.parentElement && element.parentElement!==root)element=element.parentElement;
    }
    const target=list.find(el=>el===element) || list.find(el=>readingRect(el).bottom>top) || list[0];
    if (!isSource && !tableRow && target) {
        tableRow = findVisibleOwnedTableRow(target, root, top);
    }
    const anchor = tableRow ?? target;
    const lineNode=anchor?.hasAttribute('data-source-line') ? anchor : anchor?.querySelector<HTMLElement>(':scope > [data-source-line]');
    const parsedLine=Number(lineNode?.getAttribute('data-source-line') || '');
    const sourceLine=Number.isInteger(parsedLine) && parsedLine>0 ? parsedLine : undefined;
    const isHeadingBlock = (el: HTMLElement | undefined): boolean => {
        if (!el) return false;
        return isSource
            ? (el.classList.contains('source-diff-line') && Boolean(el.getAttribute('id')?.trim() || el.getAttribute('data-heading-slug')?.trim()))
            : /^H[1-6]$/.test(el.tagName);
    };
    const state: ReadingState={id:anchor?.id || '',hash:anchor?fingerprint(anchor):'',index:Math.max(0,list.indexOf(target)),top:(anchor && readingRect(anchor).top) || 0,scrollY:window.scrollY,zoom:capturedZoom,mode:isSource?'source':'preview',kind:isHeadingBlock(anchor)?'heading':'block'};
    if(sourceLine!==undefined)state.sourceLine=sourceLine;
    return state;
}
/**
 * A scroll made while Quick Look shows or resizes the preview can reach the page but not
 * the screen: clicks then land a line or two away from the text under the pointer.
 * A real one-pixel scroll and back makes the screen take the page's position again.
 */
export function resyncScrollPosition(): void {
    if (resyncFrameId !== null) { cancelAnimationFrame(resyncFrameId); resyncFrameId = null; }
    const expectedEpoch = readingEpoch;
    const expectedDocId = documentId;
    const expectedNavRev = readingNavigationRevision;
    const y=window.scrollY, x=window.scrollX;
    const nudgeY = y > 0 ? y - 1 : y + 1;
    resyncing = true;
    window.scrollTo({top:nudgeY,left:x,behavior:'instant' as ScrollBehavior});
    expectedProgrammaticScroll = {
        epoch: expectedEpoch,
        docId: expectedDocId,
        top: window.scrollY,
        left: window.scrollX,
        requestedTop: nudgeY,
        requestedLeft: x,
    };
    resyncing = false;
    resyncFrameId = requestAnimationFrame(()=>{
        resyncFrameId = null;
        if (readingEpoch !== expectedEpoch || documentId !== expectedDocId || readingNavigationRevision !== expectedNavRev) return;
        resyncing = true;
        window.scrollTo({top:y,left:x,behavior:'instant' as ScrollBehavior});
        expectedProgrammaticScroll = {
            epoch: expectedEpoch,
            docId: expectedDocId,
            top: window.scrollY,
            left: window.scrollX,
            requestedTop: y,
            requestedLeft: x,
        };
        resyncing = false;
    });
}
function isElementVisibleInLayout(el: Element, root: HTMLElement | null): boolean {
    if (!el.isConnected) return false;
    if (el instanceof HTMLElement && el.hidden) return false;
    let cur: Element | null = el;
    while (cur && cur !== root) {
        if (cur instanceof HTMLElement && (cur.hidden || cur.style.display === 'none')) return false;
        // A closed `<details>` container itself and its first `<summary>` remain visible anchors;
        // only descendants inside its concealed body are hidden (W29-16).
        if (cur.tagName === 'DETAILS' && !(cur as HTMLDetailsElement).open && cur !== el) {
            const summary = cur.querySelector(':scope > summary');
            if (!summary || !summary.contains(el)) return false;
        }
        cur = cur.parentElement;
    }
    if (typeof getComputedStyle === 'function') {
        const computed = getComputedStyle(el);
        if (computed.display === 'none' || computed.visibility === 'hidden' || computed.visibility === 'collapse') {
            return false;
        }
    }
    const hasLayout = (root?.getBoundingClientRect().height || 0) > 0;
    if (hasLayout && typeof el.getClientRects === 'function' && el.getClientRects().length === 0) return false;
    return true;
}

export interface RestoreReadingStateOptions {
    preserveQueuedZoom?: boolean;
    skipZoom?: boolean;
    automaticSave?: boolean;
    skipSave?: boolean;
    /** Skip viewport scrolling when the reader has already moved since render entry (R62 H-F03). */
    preserveUserViewport?: boolean;
}

export interface RestoreReadingStateResult {
    restoredPosition: boolean;
    appliedZoom: boolean;
    preservedUserViewport: boolean;
}

export function hasUserScrollInputSinceRender(): boolean {
    return userScrollInputRevision !== renderStartUserInputRev
        || readingNavigationRevision !== renderStartNavigationRev
        || (saveTimer !== undefined && !pendingDebouncedSaveAutomatic);
}

export function restoreReadingStateWithResult(
    state: ReadingState,
    options?: RestoreReadingStateOptions
): RestoreReadingStateResult {
    if (!state || !Number.isFinite(state.zoom) || !Number.isFinite(state.top) || !Number.isInteger(state.index)) {
        return { restoredPosition: false, appliedZoom: false, preservedUserViewport: false };
    }
    if (options?.preserveUserViewport) {
        const scrolledByUser = hasUserScrollInputSinceRender()
            || Math.abs(window.scrollY) > 1
            || Math.abs(window.scrollX) > 1;
        if (scrolledByUser) {
            const zoomChangedByUser = getReadingZoomRevision() !== renderStartZoomRev || hasQueuedDocumentZoom();
            let appliedZoom = false;
            if (!options.skipZoom && !zoomChangedByUser && Number.isFinite(state.zoom)) {
                setReadingZoom(state.zoom, undefined, { silent: true, skipScrollAnchor: true, fromRestore: true });
                appliedZoom = true;
            }
            return { restoredPosition: false, appliedZoom, preservedUserViewport: true };
        }
    }
    const skipZoom = options?.skipZoom === true
        || (options?.preserveQueuedZoom === true && hasQueuedDocumentZoom());
    const ok = restoreReadingState(state, { ...options, preserveUserViewport: false });
    return { restoredPosition: ok, appliedZoom: ok && !skipZoom, preservedUserViewport: false };
}

/**
 * Applies a legacy Quick Look scroll offset as a renderer-owned programmatic scroll so its
 * resulting scroll event stays classified as automatic (never clobbering a hydrating semantic
 * reading record) and aborts if the user already scrolled since render entry (R62 Q-F02, Q-F05).
 */
export function restoreLegacyScrollOffset(
    top: number,
    expectedGeneration?: string,
    options?: { force?: boolean }
): { applied: boolean; skippedUserInput: boolean } {
    if (!Number.isFinite(top) || top < 0) {
        return { applied: false, skippedUserInput: false };
    }
    if (expectedGeneration && feedbackGeneration() !== expectedGeneration) {
        return { applied: false, skippedUserInput: false };
    }
    if (rendering || !isHistorySurfaceCommitted()) {
        return { applied: false, skippedUserInput: false };
    }
    if (!options?.force && (hasUserScrollInputSinceRender() || Math.abs(window.scrollY) > 1 || Math.abs(window.scrollX) > 1)) {
        return { applied: false, skippedUserInput: true };
    }
    clearScheduledScrollFrames();
    const targetLeft = window.scrollX;
    restoring = true;
    expectedProgrammaticScroll = {
        epoch: readingEpoch,
        docId: documentId,
        top,
        left: targetLeft,
        requestedTop: top,
        requestedLeft: targetLeft,
    };
    window.scrollTo({ top, left: targetLeft, behavior: 'instant' as ScrollBehavior });
    expectedProgrammaticScroll = {
        epoch: readingEpoch,
        docId: documentId,
        top: window.scrollY,
        left: window.scrollX,
        requestedTop: top,
        requestedLeft: targetLeft,
    };
    committedScrollY = window.scrollY;
    committedScrollX = window.scrollX;
    restoring = false;
    return { applied: true, skippedUserInput: false };
}

export function restoreReadingState(
    state: ReadingState,
    options?: RestoreReadingStateOptions
): boolean {
    if(!state || !Number.isFinite(state.zoom) || !Number.isFinite(state.top) || !Number.isInteger(state.index))return false;
    if (options?.preserveUserViewport) {
        return restoreReadingStateWithResult(state, options).restoredPosition;
    }
    restoring=true;
    if (!options?.skipZoom && !(options?.preserveQueuedZoom && hasQueuedDocumentZoom())) {
        setReadingZoom(state.zoom, undefined, { fromRestore: true });
    }
    const root=shellElementById('markdown-preview'), list=blocks();
    const currentMode: 'preview' | 'source' = root?.classList.contains('source-mode') ? 'source' : 'preview';
    const sameView = state.mode === undefined || state.mode === currentMode;

    // Prefer exact DOM `id` inside preview before falling back to author-anchor slug matching
    // so internal snapshots for `# Title` (`id="heading-title"`) never jump to `# Heading Title`
    // (`data-heading-slug="heading-title"`) (W5-10).
    // On same-view restoration, if an inserted heading took over a generated heading ID (`data-import`
    // -> `data-import-1`), prefer a heading in the same slug family whose fingerprint matches `state.hash`
    // before falling back to the reassigned ID (W26-08).
    const byID = state.id ? (findElementByExactId(state.id) ?? findElementByAnchor(state.id)) : null;
    let target: HTMLElement | undefined = byID && root?.contains(byID) ? byID : undefined;
    // Include Source View heading rows (`div.source-diff-line` with heading ID/slug) in same-view
    // reassigned-ID slug-family collision matching alongside Preview `H1`-`H6` headings (W28-03).
    const isHeadingCandidate = (el: HTMLElement): boolean =>
        currentMode === 'source'
            ? (el.classList.contains('source-diff-line') && Boolean(el.getAttribute('id')?.trim() || el.getAttribute('data-heading-slug')?.trim()))
            : /^H[1-6]$/.test(el.tagName);
    // R40 F-14: Check matching heading fingerprints within the slug family when the saved target
    // was a heading (or legacy snapshot without `kind`) even if a non-heading element (e.g. an
    // explicitly anchored `<div id="news">`) later inherited the heading's original ID, while
    // leaving explicitly anchored non-heading snapshots (`kind === 'block'`) bound to their ID.
    if (
        sameView
        && target
        && state.hash
        && (
            state.kind === 'heading'
            || (state.kind === undefined && (isHeadingCandidate(target) || Boolean(state.id.trim())))
        )
        && fingerprint(target) !== state.hash
    ) {
        // W27-04: Preserve unsuffixed numbered slugs (e.g. `# Chapter 1` -> `chapter-1`, shifted to
        // `chapter-1-1` after inserting `# Chapter-1`) by matching duplicate `-N` variants of the
        // full saved slug before stripping any trailing numeric suffix!
        const isDuplicateVariant = (base: string, variant: string): boolean =>
            base.length > 0
            && variant.length > base.length + 1
            && variant.startsWith(`${base}-`)
            && /^\d+$/.test(variant.slice(base.length + 1));
        const savedKeys = new Set<string>();
        const targetSlug = (target.getAttribute('data-heading-slug') || '').trim();
        if (targetSlug) savedKeys.add(targetSlug);
        if (state.id.trim()) savedKeys.add(state.id.trim());
        const sameSlugFamily = (el: HTMLElement): boolean => {
            const candKeys: string[] = [];
            const candSlug = (el.getAttribute('data-heading-slug') || '').trim();
            const candId = (el.getAttribute('id') || '').trim();
            if (candSlug) candKeys.push(candSlug);
            if (candId && candId !== candSlug) candKeys.push(candId);
            for (const savedRaw of savedKeys) {
                const savedBase = savedRaw.replace(/-\d+$/, '');
                for (const candRaw of candKeys) {
                    if (candRaw === savedRaw) return true;
                    if (isDuplicateVariant(savedRaw, candRaw) || isDuplicateVariant(candRaw, savedRaw)) return true;
                    if (savedBase.length > 0 && (candRaw === savedBase || candRaw.replace(/-\d+$/, '') === savedBase)) {
                        return true;
                    }
                }
            }
            return false;
        };
        if (savedKeys.size > 0) {
            let bestFamilyMatch: HTMLElement | undefined;
            let bestFamilyDistance = Number.POSITIVE_INFINITY;
            for (let i = 0; i < list.length; i++) {
                const el = list[i];
                if (!isHeadingCandidate(el)) continue;
                if (!sameSlugFamily(el)) continue;
                if (fingerprint(el) !== state.hash) continue;
                const distance = Math.abs(i - state.index);
                if (distance < bestFamilyDistance) {
                    bestFamilyDistance = distance;
                    bestFamilyMatch = el;
                    if (distance === 0) break;
                }
            }
            if (bestFamilyMatch) {
                target = bestFamilyMatch;
            }
        }
    }

    if (!target && root) {
        const hasLine = typeof state.sourceLine === 'number' && Number.isInteger(state.sourceLine) && state.sourceLine > 0;
        const byLine = hasLine ? findSourceLineTarget(root, state.sourceLine!) : null;
        const validByLine = byLine && root.contains(byLine) ? byLine : undefined;

        const findBestFingerprintMatch = (): HTMLElement | undefined => {
            if (!state.hash) return undefined;
            // Single O(N) indexed pass preserving the earlier candidate on distance ties (W15-19),
            // including renderer-owned table rows for row-anchored Preview snapshots (R62 W-F02).
            let best: HTMLElement | undefined;
            let bestDistance = Number.POSITIVE_INFINITY;
            for (let i = 0; i < list.length; i++) {
                const el = list[i];
                const distance = Math.abs(i - state.index);
                if (fingerprint(el) === state.hash) {
                    if (distance < bestDistance) {
                        bestDistance = distance;
                        best = el;
                        if (distance === 0) break;
                    }
                    continue;
                }
                if (currentMode === 'preview' && distance < bestDistance) {
                    const table = el.tagName === 'TABLE'
                        ? el
                        : (el.classList.contains('tsv-preview') || isRendererOwned(el, 'ui-wrapper')
                            ? el.querySelector<HTMLElement>('table')
                            : null);
                    if (table) {
                        for (const row of Array.from(table.querySelectorAll<HTMLElement>('tr[data-source-line]'))) {
                            if (resolveOwnedTableRow(row, root) !== row) continue;
                            if (fingerprint(row) === state.hash) {
                                bestDistance = distance;
                                best = row;
                                break;
                            }
                        }
                        if (bestDistance === 0) break;
                    }
                }
            }
            return best;
        };

        if (sameView) {
            // Same-view refresh (e.g. lines inserted above an unlabelled paragraph):
            // prefer exact line match ONLY if its fingerprint still matches, otherwise prefer nearest fingerprint match!
            if (validByLine && (!state.hash || fingerprint(validByLine) === state.hash)) {
                target = validByLine;
            } else {
                target = findBestFingerprintMatch() || validByLine;
            }
        } else {
            // Cross-view transition (Source <-> Preview): DOM fingerprints differ, so prefer source line first.
            target = validByLine || findBestFingerprintMatch();
        }
    }

    let tsvRestoredLineTop: number | null = null;
    const tsvRestorePre = currentMode === 'source' ? activeTsvSourcePre(root) : null;
    if (
        (!target || target === tsvRestorePre)
        && tsvRestorePre
        && typeof state.sourceLine === 'number'
        && Number.isInteger(state.sourceLine)
        && state.sourceLine > 0
    ) {
        const firstLineNum = Math.max(1, Number(tsvRestorePre.dataset.sourceLineStart || '1') || 1);
        const measured = measureTsvSourceLineRect(tsvRestorePre, state.sourceLine, firstLineNum);
        if (measured) {
            revealCollapsedAncestors(tsvRestorePre, { focus: false });
            if (isElementVisibleInLayout(tsvRestorePre, root)) {
                tsvRestoredLineTop = measured.top;
                target = undefined;
            }
        }
    }

    if (tsvRestoredLineTop === null && !target && list.length > 0) {
        target = list[Math.max(0, Math.min(list.length - 1, state.index))];
    }

    if (tsvRestoredLineTop === null && target) {
        // Reveal renderer-collapsed blockquotes and closed <details> before measuring target geometry (W07).
        revealCollapsedAncestors(target, { focus: false });
        if (!isElementVisibleInLayout(target, root)) {
            // Target remains author-hidden (`hidden` or author `display:none`): pick nearest visible block fallback in O(N) (W15-19).
            const targetIdx = list.indexOf(target);
            const fallbackBase = targetIdx >= 0 ? targetIdx : Math.max(0, Math.min(list.length - 1, state.index));
            let bestVisible: HTMLElement | undefined;
            let bestDistance = Number.POSITIVE_INFINITY;
            for (let i = 0; i < list.length; i++) {
                const el = list[i];
                if (!isElementVisibleInLayout(el, root)) continue;
                const distance = Math.abs(i - fallbackBase);
                if (distance < bestDistance) {
                    bestDistance = distance;
                    bestVisible = el;
                    if (distance === 0) break;
                }
            }
            target = bestVisible;
        }
    }

    clearScheduledScrollFrames();
    const expectedEpoch = readingEpoch;
    const expectedDocId = documentId;
    const expectedNavRev = readingNavigationRevision;
    if (tsvRestoredLineTop !== null) {
        window.scrollBy({ top: tsvRestoredLineTop - state.top, left: 0, behavior: 'instant' as ScrollBehavior });
    } else if (target) {
        window.scrollBy({ top: readingRect(target).top - state.top, left: 0, behavior: 'instant' as ScrollBehavior });
    } else {
        window.scrollTo({ top: state.scrollY || 0, left: 0, behavior: 'instant' as ScrollBehavior });
    }
    expectedProgrammaticScroll = {
        epoch: expectedEpoch,
        docId: expectedDocId,
        top: window.scrollY,
        left: window.scrollX,
        requestedTop: window.scrollY,
        requestedLeft: window.scrollX,
    };
    restoreOuterFrameId = requestAnimationFrame(()=>{
        restoreOuterFrameId = null;
        if (readingEpoch !== expectedEpoch || documentId !== expectedDocId || readingNavigationRevision !== expectedNavRev) return;
        restoreInnerFrameId = requestAnimationFrame(()=>{
            restoreInnerFrameId = null;
            if (readingEpoch !== expectedEpoch || documentId !== expectedDocId || readingNavigationRevision !== expectedNavRev) return;
            resyncScrollPosition();
        });
    });
    window.dispatchEvent(new Event('scroll'));
    restoring=false;
    if (!options?.skipSave) {
        // R61 Q-F01 & H-F02: Preserve automatic origin on restoration saves so render-driven
        // viewport preservation or deferred hydration never masquerades as user input.
        saveReadingState(options?.automaticSave === false ? undefined : { automatic: true });
    }
    return true;
}
export function isHistorySurfaceCommitted(): boolean {
    if (isFeedbackCommitPending()) return false;
    // Guard local-identity-only switches as well as native documentId switches so clicking an
    // old file's anchor while a new file is still parsing/loading cannot pollute the new file's
    // Back history (W22-08).
    if (rendering && (documentId !== committedDocumentId || localDocumentIdentity !== committedLocalDocumentIdentity)) return false;
    return true;
}

/** Marks the newly published DOM as the active committed reading surface (W22-08, W22-09, W23-09). */
export function commitReadingSurface(): void {
    committedDocumentId = documentId;
    committedLocalDocumentIdentity = localDocumentIdentity;
    renderDomCommitted = true;
    committedScrollY = window.scrollY;
    committedScrollX = window.scrollX;
}

/** Records an explicit user-driven navigation so a late diagram completion or pending scroll resync does not undo it (W22-09, R61 W-F11). */
export function markExplicitReadingNavigation(): void {
    ++readingNavigationRevision;
    clearScheduledScrollFrames();
}

/**
 * Records the expected scroll position produced by a programmatic jump (`navigateDocumentPosition`)
 * so its resulting browser scroll event is consumed without advancing `readingNavigationRevision`
 * a second time while still counting any subsequent genuine user scroll (W32-02).
 */
export function recordProgrammaticJumpScroll(requestedTop: number, requestedLeft: number): void {
    expectedProgrammaticScroll = {
        epoch: readingEpoch,
        docId: documentId,
        top: window.scrollY,
        left: window.scrollX,
        requestedTop,
        requestedLeft,
    };
    if (renderDomCommitted) {
        committedScrollY = window.scrollY;
        committedScrollX = window.scrollX;
    }
}

/**
 * Tracks a programmatic Find `scrollIntoView()` through completion (across multiple scroll frames
 * if smooth scrolling is active) while cancelling immediately on genuine user scroll input so
 * late progressive blockquote collapse never re-hides the active Find match (R45 F-04, R46 F-08).
 */
export function recordProgrammaticFindScroll(): void {
    clearProgrammaticFindScrollTimer();
    expectedProgrammaticScroll = {
        epoch: readingEpoch,
        docId: documentId,
        top: window.scrollY,
        left: window.scrollX,
        requestedTop: window.scrollY,
        requestedLeft: window.scrollX,
        allowAnyPositionOnce: true,
        allowUntilUserInput: true,
    };
    const capturedEpoch = readingEpoch;
    programmaticFindScrollSettleTimer = setTimeout(() => {
        programmaticFindScrollSettleTimer = undefined;
        if (expectedProgrammaticScroll?.allowUntilUserInput && expectedProgrammaticScroll.epoch === capturedEpoch) {
            expectedProgrammaticScroll = null;
        }
    }, 600);
    if (renderDomCommitted) {
        committedScrollY = window.scrollY;
        committedScrollX = window.scrollX;
    }
}

export function getReadingNavigationRevision(): number {
    return readingNavigationRevision;
}

/**
 * Records deliberate viewport movement (native scroll, `scrollReadingSurface`, or Find jump)
 * on the committed generation so late diagram completion does not snap back (W23-09).
 */
export function markCommittedViewportNavigation(): void {
    if (restoring || resyncing) return;
    if (expectedProgrammaticScroll?.allowUntilUserInput) {
        expectedProgrammaticScroll = null;
        clearProgrammaticFindScrollTimer();
    }
    if (rendering && !renderDomCommitted) {
        // Explicit viewport scroll on a still-visible same-document surface during async preparation
        // (e.g. MathJax or selection wait) must be re-sampled before DOM replacement (W26-07).
        if (preCommitSameDoc) {
            preCommitSameDocScrollMoved = true;
        }
        return;
    }
    ++readingNavigationRevision;
    ++userScrollInputRevision;
}

/**
 * Re-samples the preserved same-document reading anchor right before DOM replacement when the
 * user scrolled the still-visible old surface during async preparation (W26-07).
 */
export function refreshPreCommitReadingAnchor(preserved?: ReadingState): ReadingState | undefined {
    if (!rendering || renderDomCommitted || !preCommitSameDoc) return preserved;
    const scrolledSinceStart = preCommitSameDocScrollMoved
        || Math.abs(window.scrollY - renderStartScrollY) > 1
        || Math.abs(window.scrollX - renderStartScrollX) > 1;
    if (!scrolledSinceStart || !preserved || !blocks().length) return preserved;
    const fresh = captureReadingState();
    renderAnchor = fresh;
    preCommitSameDocScrollMoved = false;
    return fresh;
}

function post(action: string, extra: Record<string,unknown>={}): boolean {
    const bridge=window.webkit?.messageHandlers?.readingJourney;
    if(!bridge || !committedDocumentId || !isHistorySurfaceCommitted())return false;
    const payload: Record<string, unknown> = { action, generation: feedbackGeneration(), documentId: committedDocumentId, ...extra };
    if (payload.state && typeof payload.state === 'object') {
        payload.state = sanitizeReadingSnapshot(payload.state as ReadingState);
    }
    if (payload.before && typeof payload.before === 'object') {
        payload.before = sanitizeReadingSnapshot(payload.before as ReadingState);
    }
    if (payload.after && typeof payload.after === 'object') {
        payload.after = sanitizeReadingSnapshot(payload.after as ReadingState);
    }
    try {
        bridge.postMessage(payload);
        return true;
    } catch {
        try {
            window.webkit?.messageHandlers?.logger?.postMessage(`JS Warning: readingJourney bridge error (${action})`);
        } catch { /* ignore */ }
        return false;
    }
}
function hasElementChild(el: Element | null | undefined): boolean {
    if (!el) return false;
    for (let cur = el.firstChild; cur; cur = cur.nextSibling) {
        if (cur.nodeType === 1) return true;
    }
    return false;
}

export function saveReadingState(options?: { automatic?: boolean }): void {
    const focusDialogOpen = !!document.querySelector('body > section#diagram-focus[role="dialog"]');
    if (!restoring && !rendering && !focusDialogOpen && hasElementChild(shellElementById('markdown-preview'))) {
        const extra: Record<string, unknown> = { state: captureReadingState() };
        if (options?.automatic) extra.automatic = true;
        post('save', extra);
    }
}
const READING_STATE_DISPOSE_KEY = Symbol.for('flux.readingState.dispose');

const clearProgrammaticFindScrollOnUserInput = () => {
    if (expectedProgrammaticScroll?.allowUntilUserInput) {
        expectedProgrammaticScroll = null;
        clearProgrammaticFindScrollTimer();
    }
};

let pendingDebouncedSaveAutomatic = true;

function scheduleDebouncedReadingSave(automatic: boolean): void {
    // R60 Q-F01: Preserve origin through the 200 ms debounce timer. A genuine user scroll/zoom
    // upgrades any queued automatic save to user-initiated, whereas a subsequent programmatic
    // scroll or restore zoom never downgrades an already-pending user save.
    if (saveTimer === undefined) {
        pendingDebouncedSaveAutomatic = automatic;
    } else if (!automatic) {
        pendingDebouncedSaveAutomatic = false;
    }
    clearTimeout(saveTimer);
    saveTimer = setTimeout(() => {
        const isAuto = pendingDebouncedSaveAutomatic;
        saveTimer = undefined;
        pendingDebouncedSaveAutomatic = true;
        saveReadingState(isAuto ? { automatic: true } : undefined);
    }, 200);
}

const onReadingWindowScroll = () => {
    let scrollIsAutomatic = restoring || resyncing;
    if (!restoring && !resyncing) {
        const expected = expectedProgrammaticScroll;
        const matchesProgrammatic = expected !== null
            && expected.epoch === readingEpoch
            && expected.docId === documentId
            && (
                expected.allowUntilUserInput === true
                || expected.allowAnyPositionOnce === true
                || (Math.abs(window.scrollY - expected.top) <= 0.5 && Math.abs(window.scrollX - expected.left) <= 0.5)
                || (Math.abs(window.scrollY - expected.requestedTop) <= 0.5 && Math.abs(window.scrollX - expected.requestedLeft) <= 0.5)
            );
        if (matchesProgrammatic) {
            scrollIsAutomatic = true;
        }
        if (matchesProgrammatic && expected?.allowUntilUserInput) {
            if (renderDomCommitted) {
                committedScrollY = window.scrollY;
                committedScrollX = window.scrollX;
            }
            const capturedEpoch = readingEpoch;
            clearProgrammaticFindScrollTimer();
            programmaticFindScrollSettleTimer = setTimeout(() => {
                programmaticFindScrollSettleTimer = undefined;
                if (expectedProgrammaticScroll?.allowUntilUserInput && expectedProgrammaticScroll.epoch === capturedEpoch) {
                    expectedProgrammaticScroll = null;
                }
            }, 350);
        } else {
            expectedProgrammaticScroll = null;
            clearProgrammaticFindScrollTimer();
            if (matchesProgrammatic) {
                if (renderDomCommitted) {
                    committedScrollY = window.scrollY;
                    committedScrollX = window.scrollX;
                }
            } else {
                clearScheduledScrollFrames();
                const helpOpen = !!document.querySelector('body > div#help-overlay[role="dialog"].help-overlay-visible');
                const focusOpen = !!document.querySelector('body > section#diagram-focus[role="dialog"]');
                if (rendering && !helpOpen && !focusOpen) {
                    if (renderDomCommitted) {
                        if (Math.abs(window.scrollY - committedScrollY) > 1 || Math.abs(window.scrollX - committedScrollX) > 1) {
                            ++readingNavigationRevision;
                            ++userScrollInputRevision;
                        } else {
                            scrollIsAutomatic = true;
                        }
                    } else if (preCommitSameDoc) {
                        if (Math.abs(window.scrollY - renderStartScrollY) > 1 || Math.abs(window.scrollX - renderStartScrollX) > 1) {
                            preCommitSameDocScrollMoved = true;
                        } else {
                            scrollIsAutomatic = true;
                        }
                    } else if (window.scrollY === 0 && window.scrollX === 0) {
                        // Synthetic scroll(0, 0) fired by beginReadingRender's top reset before commit.
                        scrollIsAutomatic = true;
                    }
                } else if (!rendering && !helpOpen && !focusOpen) {
                    ++userScrollInputRevision;
                }
            }
        }
    }
    scheduleDebouncedReadingSave(scrollIsAutomatic);
};
const onReadingPageHide = () => { saveReadingState({ automatic: true }); };
const onReadingZoomChanged = () => {
    scheduleDebouncedReadingSave(isLastReadingZoomFromRestore());
};
const onReadingDocumentKeyDown = (event: KeyboardEvent) => {
    if (
        expectedProgrammaticScroll?.allowUntilUserInput
        && ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' '].includes(event.key)
    ) {
        clearProgrammaticFindScrollOnUserInput();
    }
    if(document.documentElement.dataset.context==='app' && isCommandOnly(event) && ['[',']'].includes(event.key)){
        // Do not navigate the hidden background document while Help or Diagram Focus owns keyboard focus (W13-18).
        if (window.isSearchBlockedByOverlay?.()) {
            event.preventDefault();
            return;
        }
        event.preventDefault();navigateReadingHistory(event.key==='['?-1:1);
    }
};

// F-14: Dispose any previous module instance's global listeners and timers on same-document reload.
const docStore = document as unknown as Record<symbol, (() => void) | undefined>;
docStore[READING_STATE_DISPOSE_KEY]?.();
window.addEventListener('scroll', onReadingWindowScroll, { passive: true });
window.addEventListener('scrollend', clearProgrammaticFindScrollOnUserInput, { passive: true });
window.addEventListener('wheel', clearProgrammaticFindScrollOnUserInput, { passive: true });
window.addEventListener('pointerdown', clearProgrammaticFindScrollOnUserInput, { passive: true });
window.addEventListener('touchstart', clearProgrammaticFindScrollOnUserInput, { passive: true });
window.addEventListener('pagehide', onReadingPageHide);
window.addEventListener('readingZoomChanged', onReadingZoomChanged);
document.addEventListener('keydown', onReadingDocumentKeyDown);
const disposeReadingStateListeners = () => {
    window.removeEventListener('scroll', onReadingWindowScroll);
    window.removeEventListener('scrollend', clearProgrammaticFindScrollOnUserInput);
    window.removeEventListener('wheel', clearProgrammaticFindScrollOnUserInput);
    window.removeEventListener('pointerdown', clearProgrammaticFindScrollOnUserInput);
    window.removeEventListener('touchstart', clearProgrammaticFindScrollOnUserInput);
    window.removeEventListener('pagehide', onReadingPageHide);
    window.removeEventListener('readingZoomChanged', onReadingZoomChanged);
    document.removeEventListener('keydown', onReadingDocumentKeyDown);
    clearTimeout(saveTimer);
    saveTimer = undefined;
    pendingDebouncedSaveAutomatic = true;
    clearProgrammaticFindScrollTimer();
    clearScheduledScrollFrames();
    if (docStore[READING_STATE_DISPOSE_KEY] === disposeReadingStateListeners) {
        delete docStore[READING_STATE_DISPOSE_KEY];
    }
};
docStore[READING_STATE_DISPOSE_KEY] = disposeReadingStateListeners;
export function beginReadingRender(
    nextId?: string,
    options?: { preserveScroll?: boolean; localIdentity?: string }
): ReadingState | undefined {
    const nextLocalId = nextId || options?.localIdentity || '';
    const sameNativeDoc = !!nextId && nextId === documentId;
    const sameLocalDoc = !!nextLocalId && nextLocalId === localDocumentIdentity;
    // R53 W-03: Treat either a matching canonical ID or a matching valid provisional local
    // identity as the same document so provisional reloads preserve reading anchors while
    // distinct local or anonymous documents reset pending state, history, and scroll cleanly.
    const sameDocument = sameNativeDoc || sameLocalDoc;
    const hadPriorDocument = !!documentId || !!localDocumentIdentity;
    // A superseded render has only a partial tree. Carry the last completed
    // reading anchor through it instead of replacing durable state with its top.
    if (!sameDocument) {
        cancelPendingReadingFrames();
        cancelPendingReadingZoom();
        clearTimeout(saveTimer);
        saveTimer = undefined;
        pendingDebouncedSaveAutomatic = true;
        renderAnchor = undefined;
        renderStartZoomRev = getReadingZoomRevision();
        renderStartHadQueuedZoom = false;
        renderStartNavigationRev = readingNavigationRevision;
        renderStartUserInputRev = userScrollInputRevision;
        history = []; cursor = -1;
        localHistoryFallback = false;
        documentId = nextId || '';
        localDocumentIdentity = nextLocalId;
        if ((nextId || hadPriorDocument) && !options?.preserveScroll) {
            expectedProgrammaticScroll = {
                epoch: readingEpoch,
                docId: documentId,
                top: 0,
                left: 0,
                requestedTop: 0,
                requestedLeft: 0,
            };
            window.scrollTo({ top: 0, left: 0, behavior: 'instant' as ScrollBehavior });
        }
        if (!nativeHistory) updateNavigation();
    } else if (!rendering) {
        if (!options?.preserveScroll && blocks().length) {
            renderAnchor = captureReadingState();
        }
        renderStartZoomRev = getReadingZoomRevision();
        renderStartHadQueuedZoom = hasQueuedDocumentZoom();
        renderStartNavigationRev = readingNavigationRevision;
        renderStartUserInputRev = userScrollInputRevision;
    }
    documentId = nextId || '';
    localDocumentIdentity = nextLocalId;
    rendering = true;
    renderDomCommitted = false;
    preCommitSameDoc = sameDocument && !options?.preserveScroll;
    preCommitSameDocScrollMoved = false;
    renderStartScrollY = window.scrollY;
    renderStartScrollX = window.scrollX;
    return options?.preserveScroll ? undefined : renderAnchor;
}
/** Clears local Back/Forward history, pending anchor, and navigation availability on surface reset (W13-12, W22-36). */
export function resetReadingHistory(): void {
    cancelPendingReadingFrames();
    cancelPendingReadingZoom();
    clearTimeout(saveTimer);
    saveTimer = undefined;
    pendingDebouncedSaveAutomatic = true;
    documentId = '';
    committedDocumentId = '';
    localDocumentIdentity = '';
    committedLocalDocumentIdentity = '';
    history = [];
    cursor = -1;
    localHistoryFallback = false;
    renderAnchor = undefined;
    renderStartZoomRev = getReadingZoomRevision();
    renderStartHadQueuedZoom = false;
    renderStartNavigationRev = readingNavigationRevision;
    renderStartUserInputRev = userScrollInputRevision;
    cachedNativeNavigation = null;
    rendering = false;
    renderDomCommitted = false;
    preCommitSameDoc = false;
    preCommitSameDocScrollMoved = false;
    updateNavigation();
}
export function abortReadingRender(): void {
    rendering = false;
    renderDomCommitted = false;
    preCommitSameDoc = false;
    preCommitSameDocScrollMoved = false;
    committedDocumentId = '';
    committedLocalDocumentIdentity = '';
}
/** Ends a cancelled same-document deferred render while preserving the currently committed surface (W24-01). */
export function cancelDeferredReadingRender(): void {
    rendering = false;
    renderDomCommitted = true;
    preCommitSameDoc = false;
    preCommitSameDocScrollMoved = false;
}
export interface ReadingRestoreOutcome {
    restoredPosition: boolean;
    appliedZoom: boolean;
}

export function finishReadingRender(
    saved?: ReadingState,
    preserved?: ReadingState,
    initialZoom?: number
): ReadingRestoreOutcome {
    const startZoomRev = renderStartZoomRev;
    const hadQueuedZoom = renderStartHadQueuedZoom;
    const navigatedDuringRender = readingNavigationRevision !== renderStartNavigationRev;
    committedDocumentId = documentId;
    committedLocalDocumentIdentity = localDocumentIdentity;
    rendering = false;
    renderDomCommitted = false;
    preCommitSameDoc = false;
    preCommitSameDocScrollMoved = false;
    renderAnchor = undefined;
    renderStartHadQueuedZoom = false;
    // Detect ANY direct or queued zoom gesture issued after render entry — on BOTH first open
    // and same-document reloads — so late diagram completion never resets user zoom (W16-09, W19-04, W22-10).
    const zoomChangedDuringRender =
        getReadingZoomRevision() !== startZoomRev
        || hasQueuedDocumentZoom()
        || (preserved !== undefined && hadQueuedZoom);
    const nextState = preserved
        ? (zoomChangedDuringRender ? { ...preserved, zoom: getCurrentReadingZoom() } : preserved)
        : (saved ? (zoomChangedDuringRender ? { ...saved, zoom: getCurrentReadingZoom() } : saved) : undefined);

    let restoredPosition = false;
    let appliedZoom = false;
    if (navigatedDuringRender) {
        // An explicit TOC/anchor/history jump already moved the reader after DOM publication;
        // do not snap the viewport back to the pre-reload anchor (W22-09).
        if (!zoomChangedDuringRender) {
            const targetZoom = !preserved && saved && Number.isFinite(saved.zoom)
                ? saved.zoom
                : (typeof initialZoom === 'number' && Number.isFinite(initialZoom) ? initialZoom : undefined);
            if (targetZoom !== undefined) {
                setReadingZoom(targetZoom, undefined, { silent: true, skipScrollAnchor: true, fromRestore: true });
                appliedZoom = true;
            }
        }
    } else if (nextState) {
        const ok = restoreReadingState(nextState, {
            preserveQueuedZoom: zoomChangedDuringRender,
            skipZoom: zoomChangedDuringRender,
            skipSave: true,
        });
        restoredPosition = ok;
        appliedZoom = ok && !zoomChangedDuringRender;
    } else if (!zoomChangedDuringRender && typeof initialZoom === 'number' && Number.isFinite(initialZoom)) {
        // Apply host's initial global zoom preference on first open WITHOUT interactive center-screen
        // anchor scrolling so fresh documents always open at the top (H14-11, W15-18).
        setReadingZoom(initialZoom, undefined, { silent: true, skipScrollAnchor: true, fromRestore: true });
        appliedZoom = true;
    }
    if (saveTimer !== undefined && pendingDebouncedSaveAutomatic) {
        clearTimeout(saveTimer);
        saveTimer = undefined;
        pendingDebouncedSaveAutomatic = true;
    }
    installNavigation(); saveReadingState({ automatic: true });
    return { restoredPosition, appliedZoom };
}
/**
 * Binds a resolved native document ID onto an already-committed source render that mounted
 * before off-main canonical path resolution finished (`H28-06`). Rejects stale generations or
 * already-bound different identities, preserves the user's current scroll/zoom if they already
 * moved, and otherwise applies any saved reading state cleanly.
 */
export interface BindReadingDocumentIdentityResult {
    bound: boolean;
    restoredPosition: boolean;
    appliedZoom: boolean;
    preservedUserViewport: boolean;
}

export function bindReadingDocumentIdentityWithResult(
    nextDocumentId: string,
    expectedGeneration: string,
    saved?: ReadingState
): BindReadingDocumentIdentityResult {
    if (!nextDocumentId || !expectedGeneration) {
        return { bound: false, restoredPosition: false, appliedZoom: false, preservedUserViewport: false };
    }
    if (rendering || !isHistorySurfaceCommitted()) {
        return { bound: false, restoredPosition: false, appliedZoom: false, preservedUserViewport: false };
    }
    if (feedbackGeneration() !== expectedGeneration) {
        return { bound: false, restoredPosition: false, appliedZoom: false, preservedUserViewport: false };
    }
    if (committedDocumentId && committedDocumentId !== nextDocumentId) {
        return { bound: false, restoredPosition: false, appliedZoom: false, preservedUserViewport: false };
    }
    const alreadyBoundSame = committedDocumentId === nextDocumentId;
    documentId = nextDocumentId;
    committedDocumentId = nextDocumentId;
    // W35-06: Migrate provisional local reading identities to the bound canonical documentId so
    // a subsequent same-document reload or mode switch preserves local Back/Forward history.
    localDocumentIdentity = nextDocumentId;
    committedLocalDocumentIdentity = nextDocumentId;
    let restoredPosition = false;
    let appliedZoom = false;
    let preservedUserViewport = false;
    if (!alreadyBoundSame) {
        const navigatedSinceRender = hasUserScrollInputSinceRender();
        const scrolledByUser = Math.abs(window.scrollY) > 1 || Math.abs(window.scrollX) > 1;
        preservedUserViewport = navigatedSinceRender || scrolledByUser;
        if (saved) {
            const zoomChangedByUser = getReadingZoomRevision() !== renderStartZoomRev || hasQueuedDocumentZoom();
            if (!preservedUserViewport) {
                const ok = restoreReadingState(saved, { preserveQueuedZoom: zoomChangedByUser, skipZoom: zoomChangedByUser });
                restoredPosition = ok;
                appliedZoom = ok && !zoomChangedByUser;
            } else if (!zoomChangedByUser && Number.isFinite(saved.zoom)) {
                setReadingZoom(saved.zoom, undefined, { silent: true, skipScrollAnchor: true, fromRestore: true });
                appliedZoom = true;
            }
        }
    }
    updateNavigation();
    return { bound: true, restoredPosition, appliedZoom, preservedUserViewport };
}
export function bindReadingDocumentIdentity(
    nextDocumentId: string,
    expectedGeneration: string,
    saved?: ReadingState
): boolean {
    return bindReadingDocumentIdentityWithResult(nextDocumentId, expectedGeneration, saved).bound;
}
function same(a: ReadingState, b: ReadingState): boolean {
    if (a.mode !== b.mode || a.id !== b.id || a.hash !== b.hash || a.zoom !== b.zoom) return false;
    if (Math.abs(a.top - b.top) >= 3 || Math.abs(a.scrollY - b.scrollY) >= 3) return false;
    // Distinguish jumps between identical unlabelled blocks by source line or block index (W8-15).
    if (!a.id && !b.id) {
        if (a.sourceLine !== undefined && b.sourceLine !== undefined) {
            return a.sourceLine === b.sourceLine;
        }
        return a.index === b.index;
    }
    return true;
}
export function recordReadingJump(before: ReadingState, after: ReadingState): void {
    if(!isHistorySurfaceCommitted())return;
    if(same(before,after))return;
    if(post('jump',{before,after})) {
        localHistoryFallback = false;
        return;
    }
    // W30-11: When a native history write fails and falls back to local history, derive Back/Forward
    // button availability and traversal from the local cursor until the host synchronizes again.
    localHistoryFallback = true;
    if(cursor<0){history=[before];cursor=0;}else history[cursor]=before;
    history.splice(cursor+1);history.push(after);if(history.length>100)history.shift();cursor=history.length-1;updateNavigation();
}
export function jumpToReadingTarget(target: Element, beforeOverride?: ReadingState): boolean {
    if(!isHistorySurfaceCommitted())return false;
    const root=shellElementById('markdown-preview');
    // Capture the origin on the committed layout BEFORE expanding collapsed ancestors above the viewport (W23-25).
    const before=beforeOverride ?? captureReadingState();
    revealCollapsedAncestors(target,{focus:false});
    if(!isElementVisibleInLayout(target, root))return false;
    const list=blocks();
    const isSourceMode = !!root?.classList.contains('source-mode');
    const rowAnchor = !isSourceMode ? resolveOwnedTableRow(target, root) : null;
    let block:Element=target;
    if(!isSourceMode){
        while(block.parentElement && block.parentElement!==root)block=block.parentElement;
    }
    const anchorEl: Element = rowAnchor ?? block;
    const zoom=before.zoom;
    const margin=viewportScrollMarginTop(target, root, zoom) ?? 0;
    const delta=readingRect(target).top-margin;
    const parsedLine=Number(anchorEl.getAttribute('data-source-line') || '');
    const isHeadingBlock = isSourceMode
        ? (anchorEl.classList.contains('source-diff-line') && Boolean(anchorEl.getAttribute('id')?.trim() || anchorEl.getAttribute('data-heading-slug')?.trim()))
        : /^H[1-6]$/.test(anchorEl.tagName);
    const after:ReadingState={id:anchorEl.id,hash:fingerprint(anchorEl as HTMLElement),index:Math.max(0,list.indexOf(block as HTMLElement)),top:readingRect(anchorEl).top-delta,scrollY:Math.max(0,window.scrollY+delta),zoom,mode:isSourceMode?'source':'preview',kind:isHeadingBlock?'heading':'block'};
    if(Number.isInteger(parsedLine) && parsedLine>0)after.sourceLine=parsedLine;
    const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    const immediate = reduced || (rendering && renderDomCommitted);
    const requestedTop = Math.max(0, Math.round(after.scrollY));
    const requestedLeft = window.scrollX;
    if (typeof target.scrollIntoView === 'function') {
        target.scrollIntoView({ behavior: immediate ? 'auto' : 'smooth', block: 'start' });
    }
    // W33-05: Record the expected programmatic scroll position so the resulting scroll event does
    // not increment `readingNavigationRevision` a second time and suppress progressive reveal.
    recordProgrammaticJumpScroll(requestedTop, requestedLeft);
    ++readingNavigationRevision;
    recordReadingJump(before, after);
    return true;
}
export function jumpToReadingTop(beforeOverride?: ReadingState): boolean {
    if(!isHistorySurfaceCommitted())return false;
    const root=shellElementById('markdown-preview');
    const list=blocks();
    const before=beforeOverride ?? captureReadingState();
    const first=list[0];
    const parsedLine=Number(first?.getAttribute('data-source-line') || '');
    const after:ReadingState={
        id:first?.id || '',
        hash:first?fingerprint(first):'',
        index:0,
        top:0,
        scrollY:0,
        zoom:before.zoom,
        mode:root?.classList.contains('source-mode')?'source':'preview',
    };
    if(Number.isInteger(parsedLine) && parsedLine>0)after.sourceLine=parsedLine;
    const reduced=window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    window.scrollTo({top:0,left:0,behavior:reduced?'auto':'smooth'});
    ++readingNavigationRevision;
    recordReadingJump(before,after);
    return true;
}
export function navigateReadingHistory(direction: number): void {
    if(!isHistorySurfaceCommitted())return;
    ++readingNavigationRevision;
    if(!localHistoryFallback && post('navigate',{direction,state:captureReadingState()}))return;
    const next=cursor+(direction<0?-1:1);
    if(next<0 || next>=history.length)return;
    history[cursor]=captureReadingState();cursor=next;restoreReadingState(history[cursor], { automaticSave: false });updateNavigation();
}
let navContainer: HTMLElement | null = null;
let navBackButton: HTMLButtonElement | null = null;
let navForwardButton: HTMLButtonElement | null = null;

function resolveShellNavigation(): { nav: HTMLElement; back: HTMLButtonElement; forward: HTMLButtonElement } | null {
    const preview = shellElementById('markdown-preview');
    if (navContainer && navBackButton && navForwardButton && navContainer.isConnected && (!preview || !preview.contains(navContainer))) {
        return { nav: navContainer, back: navBackButton, forward: navForwardButton };
    }
    const shell = shellElementById('reading-toolbar') || shellElementById('reading-controls');
    const candidate = shell?.querySelector<HTMLElement>(':scope > #reading-navigation')
        ?? shellElementById('reading-navigation');
    if (candidate && (!preview || !preview.contains(candidate))) {
        const buttons = candidate.querySelectorAll<HTMLButtonElement>('button');
        if (buttons.length >= 2) {
            navContainer = candidate;
            navBackButton = buttons[0];
            navForwardButton = buttons[1];
            return { nav: navContainer, back: navBackButton, forward: navForwardButton };
        }
    }
    navContainer = null;
    navBackButton = null;
    navForwardButton = null;
    return null;
}

export function updateNavigation(back?: boolean, forward?: boolean): void {
    if (back !== undefined) {
        nativeHistory = true;
        localHistoryFallback = false;
        cachedNativeNavigation = { back: Boolean(back), forward: Boolean(forward) };
    }
    const resolved = resolveShellNavigation();
    if (resolved) {
        if (back !== undefined) {
            resolved.back.disabled = !back;
            resolved.forward.disabled = !forward;
        } else if (nativeHistory && !localHistoryFallback) {
            // Apply the last known native availability (or disabled while pending after reset) (W22-36).
            resolved.back.disabled = !(cachedNativeNavigation?.back ?? false);
            resolved.forward.disabled = !(cachedNativeNavigation?.forward ?? false);
        } else {
            resolved.back.disabled = cursor <= 0;
            resolved.forward.disabled = cursor < 0 || cursor >= history.length - 1;
        }
    }
    updateReadingControlsLayout();
}
function installNavigation(): void {
    if(document.documentElement.dataset.context!=='app')return;
    let resolved = resolveShellNavigation();
    const s=workflowLabels();
    if(!resolved){
        const shell = shellElementById('reading-toolbar') || shellElementById('reading-controls');
        if (shell) {
            const nav=document.createElement('span');
            nav.id='reading-navigation';
            const backBtn = workflowButton('←',()=>navigateReadingHistory(-1));
            const forwardBtn = workflowButton('→',()=>navigateReadingHistory(1));
            nav.append(backBtn, forwardBtn);
            shell.prepend(nav);
            navContainer = nav;
            navBackButton = backBtn;
            navForwardButton = forwardBtn;
            resolved = { nav, back: backBtn, forward: forwardBtn };
        }
    }
    if(resolved){
        resolved.back.title=s.back; resolved.back.setAttribute('aria-label',s.back);
        resolved.forward.title=s.forward; resolved.forward.setAttribute('aria-label',s.forward);
    }
    updateNavigation();post('availability');
}
