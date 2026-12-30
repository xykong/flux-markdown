import { originalMathSource } from './math-source-store';
import { parseInlineStyleDeclaration } from './authored-visibility';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { expandCollapsedQuote, isRendererCollapsedQuote, revealCollapsedAncestors } from './blockquote-collapse';
import { shellElementById } from './reading-controls';
import { isReadingRenderInProgress, markCommittedViewportNavigation, recordProgrammaticFindScroll } from './reading-state';
import { captureRootSelectionRestore } from './selection-preserve';
import { decodeLocalSVGFragmentId } from './safe-html';

let activeFindRevealListener: ((target: Element) => void) | null = null;
/** Registers a callback notified when user-initiated Find reveals/scrolls to an active match (R44 F-06, R45 F-04). */
export function setActiveFindRevealListener(listener: ((target: Element) => void) | null): void {
    activeFindRevealListener = listener;
}

/**
 * Search engine for finding and highlighting text in the rendered markdown content.
 * - Groups contiguous inline text runs within each block so whole-word matching and
 *   matches spanning inline markup (`**test**ing`) work accurately.
 * - Highlights SVG `<text>` elements in-place without inserting invalid HTML `<span>` inside SVG.
 * - Excludes hidden/deleted/gutter/toolbar chrome and reveals collapsed blockquotes & `<details>`
 *   on navigation without stealing focus from the search query field.
 * - Caches a single Unicode `Intl.Segmenter` and computes CJK word boundaries once per run (O(N)).
 * - Tracks all renderer-owned highlight elements so document-authored classes are never modified.
 */

export interface SearchOptions {
    caseSensitive: boolean;
    wholeWord: boolean;
    useRegex: boolean;
}

export interface SvgUseOccurrence {
    /** Ordered chain of ancestor/hop elements from the visible outer `<use>` down to the target `<text>`'s parent hops. */
    hops: Element[];
    /** Referenced `<text>` element inside `<defs>` or elsewhere in the SVG. */
    textEl: Element;
    /** 0-based match index inside `textEl`. */
    matchOrdinalInText: number;
}

export interface SearchMatch {
    mathematical?: boolean;
    svgText?: boolean;
    element: Element;
    elements?: Element[];
    textNode: Text;
    startOffset: number;
    endOffset: number;
    spans?: Array<{ textNode: Text; startOffset: number; endOffset: number }>;
    /** Range-based fallback for a single match fragmented across more than MAX_MATERIALIZED_HIGHLIGHTS DOM text nodes (W35-07). */
    fallbackRange?: { startNode: Text; startOffset: number; endNode: Text; endOffset: number };
    /** Live DOM Range mapped onto post-split nodes for active-match custom highlight styling (WR-06). */
    resolvedFallbackRange?: Range;
    /** Per-instance `<use>` hop chain for distinct nested SVG `<use>` matches (R63 W-F10). */
    svgUseOccurrence?: SvgUseOccurrence;
    index: number; // Global match index
}

const SKIP_ANCESTOR_SELECTOR = [
    'mjx-assistive-mml',
    '[hidden]',
].join(', ');

function hasSkippedRendererOrDiffAncestor(element: Element, root: HTMLElement): boolean {
    const isSourceMode = root.classList.contains('source-mode');
    let cur: Element | null = element;
    while (cur && cur !== root) {
        // W31-08: Exclude ONLY renderer-owned UI chrome / diff markers / blockquote placeholders /
        // math source hosts so authored elements sharing class names like `.mermaid-tools` stay searchable.
        if (
            isRendererOwned(cur, 'diff-marker')
            || isRendererOwned(cur, 'ui-control')
            || isRendererOwned(cur, 'diagnostic-notice')
            || isRendererOwned(cur, 'blockquote-placeholder')
            || (cur.classList.contains('flux-math-source') && originalMathSource(cur) !== undefined)
        ) {
            return true;
        }
        if (
            isSourceMode
            && (
                cur.classList.contains('source-diff-gutter')
                || cur.classList.contains('diff-char-removed')
                || cur.matches('.source-diff-line.diff-exiting')
            )
        ) {
            return true;
        }
        cur = cur.parentElement;
    }
    return false;
}

type WhitespaceMode = 'collapse' | 'pre-line' | 'preserve';

/**
 * Classifies CSS `white-space` handling for literal Find searches so `pre-line` collapses
 * horizontal spaces (` `, `\t`, `\f`) while preserving line breaks (`\n`, `\r`), and `pre` /
 * `pre-wrap` / `break-spaces` preserve all whitespace verbatim (W23-22).
 */
function elementWhitespaceMode(el: Element | null, root: HTMLElement): WhitespaceMode {
    let cur: Element | null = el;
    while (cur && cur !== root) {
        const inlineWS = (cur as HTMLElement).style?.whiteSpace?.trim().toLowerCase() || '';
        const computedWS = inlineWS || (typeof getComputedStyle === 'function'
            ? (getComputedStyle(cur).whiteSpace?.trim().toLowerCase() || '')
            : '');
        if (computedWS === 'pre' || computedWS === 'pre-wrap' || computedWS === 'break-spaces') {
            return 'preserve';
        }
        if (computedWS === 'pre-line') {
            return 'pre-line';
        }
        if (computedWS === 'normal' || computedWS === 'nowrap') {
            return 'collapse';
        }
        if (cur.tagName === 'PRE') return 'preserve';
        cur = cur.parentElement;
    }
    return 'collapse';
}

const INLINE_ELEMENTS = new Set([
    'A', 'ABBR', 'B', 'BDI', 'BDO', 'CITE', 'CODE', 'DATA', 'DEL', 'DFN', 'EM',
    'I', 'INS', 'KBD', 'MARK', 'Q', 'RP', 'RT', 'RUBY', 'S', 'SAMP', 'SMALL',
    'SPAN', 'STRONG', 'SUB', 'SUP', 'TIME', 'U', 'VAR', 'WBR',
]);

const BLOCK_BREAK_DISPLAYS = new Set([
    'block', 'flow-root', 'flex', 'grid', 'table', 'list-item',
    'table-caption', 'table-row-group', 'table-header-group',
    'table-footer-group', 'table-row', 'table-cell',
]);

function isInlineSearchElement(el: Element): boolean {
    if (!INLINE_ELEMENTS.has(el.tagName)) return false;
    const inlineDisplay = (el as HTMLElement).style?.display?.trim().toLowerCase() || '';
    if (inlineDisplay) {
        return !BLOCK_BREAK_DISPLAYS.has(inlineDisplay);
    }
    if (typeof getComputedStyle === 'function') {
        const computedDisplay = getComputedStyle(el).display?.trim().toLowerCase() || '';
        if (computedDisplay && BLOCK_BREAK_DISPLAYS.has(computedDisplay)) {
            return false;
        }
    }
    return true;
}

const UNICODE_WORD_CHAR_RE = /[\p{L}\p{N}\p{M}_]/u;
const CJK_CHAR_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;

function isWordChar(ch: string | undefined): boolean {
    if (!ch) return false;
    try {
        return UNICODE_WORD_CHAR_RE.test(ch);
    } catch {
        return /[A-Za-z0-9_\u00C0-\u024F\u0400-\u04FF\u0590-\u08FF\u4E00-\u9FFF]/.test(ch);
    }
}

function isCJKChar(ch: string | undefined): boolean {
    if (!ch) return false;
    try {
        return CJK_CHAR_RE.test(ch);
    } catch {
        return /[\u3040-\u30FF\u4E00-\u9FFF\uAC00-\uD7AF]/.test(ch);
    }
}

function charBefore(text: string, index: number): string | undefined {
    if (index <= 0) return undefined;
    const code = text.charCodeAt(index - 1);
    if (code >= 0xDC00 && code <= 0xDFFF && index >= 2) {
        return text.slice(index - 2, index);
    }
    return text[index - 1];
}

function charAt(text: string, index: number): string | undefined {
    if (index < 0 || index >= text.length) return undefined;
    const code = text.charCodeAt(index);
    if (code >= 0xD800 && code <= 0xDBFF && index + 1 < text.length) {
        return text.slice(index, index + 2);
    }
    return text[index];
}

type WordSegmenter = {
    segment(input: string): Iterable<{ index: number; segment: string; isWordLike?: boolean }>;
};

let sharedWordSegmenter: WordSegmenter | null | undefined;

function getWordSegmenter(): WordSegmenter | null {
    if (sharedWordSegmenter !== undefined) return sharedWordSegmenter;
    const IntlWithSegmenter = Intl as typeof Intl & {
        Segmenter?: new (locale?: string, options?: { granularity: 'word' }) => WordSegmenter;
    };
    if (!IntlWithSegmenter.Segmenter) {
        sharedWordSegmenter = null;
        return null;
    }
    try {
        sharedWordSegmenter = new IntlWithSegmenter.Segmenter(undefined, { granularity: 'word' });
    } catch {
        sharedWordSegmenter = null;
    }
    return sharedWordSegmenter;
}

interface CJKBoundaryCache {
    starts: Set<number>;
    ends: Set<number>;
}

function buildCJKBoundaryCache(text: string): CJKBoundaryCache | null {
    const segmenter = getWordSegmenter();
    if (!segmenter) return null;
    try {
        const starts = new Set<number>();
        const ends = new Set<number>();
        for (const seg of segmenter.segment(text)) {
            starts.add(seg.index);
            ends.add(seg.index + seg.segment.length);
        }
        return { starts, ends };
    } catch {
        return null;
    }
}

/**
 * Unicode-aware whole-word boundary check supporting Arabic, accented Latin, Cyrillic,
 * and CJK (via cached O(N) Intl.Segmenter boundaries per text run).
 */
function svgElementWhitespaceMode(el: Element | null, root: HTMLElement): WhitespaceMode {
    let cur: Element | null = el;
    while (cur && cur !== root) {
        const inlineWS = (cur as HTMLElement).style?.whiteSpace?.trim().toLowerCase() || '';
        const computedWS = inlineWS || (typeof getComputedStyle === 'function'
            ? (getComputedStyle(cur).whiteSpace?.trim().toLowerCase() || '')
            : '');
        if (computedWS === 'pre' || computedWS === 'pre-wrap' || computedWS === 'break-spaces') {
            return 'preserve';
        }
        if (computedWS === 'pre-line') {
            return 'pre-line';
        }
        if (computedWS === 'normal' || computedWS === 'nowrap') {
            return 'collapse';
        }
        const xmlSpace = (cur.getAttribute('xml:space') || cur.getAttributeNS('http://www.w3.org/XML/1998/namespace', 'space') || '').trim().toLowerCase();
        if (xmlSpace === 'preserve') return 'preserve';
        if (xmlSpace === 'default') return 'collapse';
        if (cur.localName.toLowerCase() === 'svg') break;
        cur = cur.parentElement;
    }
    return 'collapse';
}

function normalizeRunSegmentsWhitespace(
    runText: string,
    runSegments: readonly TextSegment[],
    root: HTMLElement,
    modeResolver: (el: Element | null, root: HTMLElement) => WhitespaceMode
): { searchText: string; normRawStart: number[]; normRawEnd: number[] } {
    const normChars: string[] = [];
    const rawStarts: number[] = [];
    const rawEnds: number[] = [];
    let prevCollapsedWS = false;
    for (const seg of runSegments) {
        const wsMode = modeResolver(seg.textNode.parentElement, root);
        const segText = runText.slice(seg.start, seg.end);
        for (let i = 0; i < segText.length; i++) {
            const rawIdx = seg.start + i;
            const ch = segText[i];
            const collapsesHere =
                (wsMode === 'collapse' && (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '\f'))
                || (wsMode === 'pre-line' && (ch === ' ' || ch === '\t' || ch === '\f'));
            if (collapsesHere) {
                if (prevCollapsedWS) {
                    rawEnds[rawEnds.length - 1] = rawIdx + 1;
                } else {
                    normChars.push(' ');
                    rawStarts.push(rawIdx);
                    rawEnds.push(rawIdx + 1);
                    prevCollapsedWS = true;
                }
            } else {
                normChars.push(ch);
                rawStarts.push(rawIdx);
                rawEnds.push(rawIdx + 1);
                prevCollapsedWS = false;
            }
        }
    }
    return { searchText: normChars.join(''), normRawStart: rawStarts, normRawEnd: rawEnds };
}

function matchesWholeWordBoundary(
    text: string,
    start: number,
    end: number,
    getCache: () => CJKBoundaryCache | null
): boolean {
    if (start >= end) return false;
    const matchText = text.slice(start, end);
    const firstChar = charAt(matchText, 0);
    const lastChar = charBefore(matchText, matchText.length);
    const prev = charBefore(text, start);
    const next = charAt(text, end);

    // R46 F-13: Consult cached Intl.Segmenter boundaries whenever EITHER the matched term OR an
    // immediate neighbor is CJK so Latin/ASCII words embedded in CJK prose (e.g. `使用Markdown预览`)
    // match whole-word Find while substrings like `Markdown` inside `MarkdownEditor` stay excluded.
    if (isCJKChar(firstChar) || isCJKChar(lastChar) || isCJKChar(prev) || isCJKChar(next)) {
        const cache = getCache();
        if (cache) {
            if (cache.starts.has(start) && cache.ends.has(end)) return true;
            const leftOk = !isWordChar(firstChar)
                || !isWordChar(prev)
                || (isCJKChar(prev) !== isCJKChar(firstChar) && cache.starts.has(start));
            const rightOk = !isWordChar(lastChar)
                || !isWordChar(next)
                || (isCJKChar(next) !== isCJKChar(lastChar) && cache.ends.has(end));
            if (leftOk && rightOk) return true;
            return !isWordChar(prev) && !isWordChar(next);
        }
        const leftOk = !isWordChar(firstChar) || !isWordChar(prev) || (isCJKChar(prev) !== isCJKChar(firstChar));
        const rightOk = !isWordChar(lastChar) || !isWordChar(next) || (isCJKChar(next) !== isCJKChar(lastChar));
        return leftOk && rightOk;
    }

    const leftBounded = !isWordChar(firstChar) || !isWordChar(prev);
    const rightBounded = !isWordChar(lastChar) || !isWordChar(next);
    return leftBounded && rightBounded;
}

function isHiddenNode(element: Element, root: HTMLElement, cache?: Map<Element, boolean>): boolean {
    // Pass 1: Display / [hidden] check (non-overridable by descendants, safe to cache per ancestor).
    const chain: Element[] = [];
    let cur: Element | null = element;
    let displayHidden = false;
    while (cur && cur !== root) {
        const cached = cache?.get(cur);
        if (cached !== undefined) {
            displayHidden = cached;
            break;
        }
        chain.push(cur);
        if ((cur as HTMLElement).hidden || cur.hasAttribute('hidden')) {
            displayHidden = true;
            break;
        }
        const isCollapsedQuote = isRendererCollapsedQuote(cur)
            || (cur.matches('blockquote, .markdown-alert')
                && !!cur.previousElementSibling?.classList.contains('blockquote-placeholder')
                && isRendererOwned(cur.previousElementSibling, 'blockquote-placeholder'));
        const curStyle = (cur as HTMLElement | SVGElement).style;
        const inlineDisplay = curStyle
            ? (curStyle.display?.trim().toLowerCase() || '')
            : parseInlineStyleDeclaration(cur.getAttribute('style'), 'display');
        if (inlineDisplay === 'none') {
            if (!isCollapsedQuote) {
                displayHidden = true;
                break;
            }
        } else if (!isCollapsedQuote) {
            let computed: CSSStyleDeclaration | null = null;
            if (typeof getComputedStyle === 'function') {
                try {
                    computed = getComputedStyle(cur);
                } catch {
                    computed = null;
                }
            }
            const computedDisplay = computed?.display?.trim().toLowerCase() || '';
            if (computedDisplay === 'none') {
                displayHidden = true;
                break;
            }
            const isSvg = cur.namespaceURI === 'http://www.w3.org/2000/svg' || !!cur.closest('svg');
            if (isSvg) {
                const attrDisplay = cur.getAttribute('display')?.trim().toLowerCase();
                if (attrDisplay === 'none' && !inlineDisplay && (!computedDisplay || computedDisplay === 'inline')) {
                    displayHidden = true;
                    break;
                }
            }
        }
        cur = cur.parentElement;
    }
    if (cache) {
        for (const el of chain) cache.set(el, displayHidden);
    }
    if (displayHidden) return true;

    // Pass 2: CSS/SVG `visibility` check for BOTH HTML and SVG elements (W7-17).
    // Descendants can override inherited `visibility: hidden` with `visibility: visible`,
    // so walk upward stopping at the nearest explicit `visible` vs `hidden`/`collapse`.
    let visCur: Element | null = element;
    while (visCur && visCur !== root) {
        const isCollapsedQuote = isRendererCollapsedQuote(visCur)
            || (visCur.matches('blockquote, .markdown-alert')
                && !!visCur.previousElementSibling?.classList.contains('blockquote-placeholder')
                && isRendererOwned(visCur.previousElementSibling, 'blockquote-placeholder'));
        if (isCollapsedQuote) {
            visCur = visCur.parentElement;
            continue;
        }
        const visStyle = (visCur as HTMLElement | SVGElement).style;
        const inlineVis = visStyle
            ? (visStyle.visibility?.trim().toLowerCase() || '')
            : parseInlineStyleDeclaration(visCur.getAttribute('style'), 'visibility');
        let computed: CSSStyleDeclaration | null = null;
        if (typeof getComputedStyle === 'function') {
            try {
                computed = getComputedStyle(visCur);
            } catch {
                computed = null;
            }
        }
        const computedVis = computed?.visibility?.trim().toLowerCase() || '';
        const isSvg = visCur.namespaceURI === 'http://www.w3.org/2000/svg' || !!visCur.closest('svg');
        const attrVis = isSvg ? (visCur.getAttribute('visibility')?.trim().toLowerCase() || '') : '';

        if (inlineVis === 'visible') return false;
        if (inlineVis === 'hidden' || inlineVis === 'collapse') return true;
        if (computedVis === 'hidden' || computedVis === 'collapse') return true;
        if (isSvg && (attrVis === 'hidden' || attrVis === 'collapse') && (!computedVis || computedVis === 'visible')) {
            return true;
        }
        if (isSvg && attrVis === 'visible') return false;
        visCur = visCur.parentElement;
    }
    return false;
}

function findInlineBlockHost(element: Element, root: HTMLElement): Element {
    let cur: Element | null = element;
    while (cur && cur !== root && isInlineSearchElement(cur)) {
        cur = cur.parentElement;
    }
    return cur || root;
}

const SVG_NON_RENDERED_TAGS = new Set([
    'defs', 'symbol', 'clippath', 'mask', 'marker', 'pattern',
    'lineargradient', 'radialgradient', 'filter', 'metadata', 'title', 'desc',
]);

function isInsideNonRenderedSVG(element: Element, root: HTMLElement): boolean {
    let cur: Element | null = element;
    while (cur && cur !== root) {
        if (SVG_NON_RENDERED_TAGS.has(cur.localName.toLowerCase())) {
            if (cur.namespaceURI === 'http://www.w3.org/2000/svg' || !!cur.closest('svg')) {
                return true;
            }
        }
        cur = cur.parentElement;
    }
    return false;
}

export interface TextSegment {
    textNode: Text;
    start: number;
    end: number;
}

export interface MatchRange {
    startOffset: number;
    endOffset: number;
}

/**
 * Linear-time mapping from sorted non-overlapping match offsets in a concatenated inline text run
 * back to the underlying DOM Text node segments (W32).
 */
export function mapMatchesToSegments(
    segments: readonly TextSegment[],
    ranges: readonly MatchRange[],
    stats?: { segmentVisits: number }
): Array<Array<{ textNode: Text; startOffset: number; endOffset: number }>> {
    const mapped: Array<Array<{ textNode: Text; startOffset: number; endOffset: number }>> = [];
    let segCursor = 0;
    for (const { startOffset, endOffset } of ranges) {
        while (segCursor < segments.length && segments[segCursor].end <= startOffset) {
            segCursor++;
            if (stats) stats.segmentVisits++;
        }
        const spans: Array<{ textNode: Text; startOffset: number; endOffset: number }> = [];
        for (let s = segCursor; s < segments.length; s++) {
            if (stats) stats.segmentVisits++;
            const seg = segments[s];
            if (seg.start >= endOffset) break;
            const localStart = Math.max(0, startOffset - seg.start);
            const localEnd = Math.min(seg.end - seg.start, endOffset - seg.start);
            if (localEnd > localStart) {
                spans.push({ textNode: seg.textNode, startOffset: localStart, endOffset: localEnd });
            }
        }
        if (spans.length > 0) mapped.push(spans);
    }
    return mapped;
}

function advanceZeroLengthRegexIndex(regex: RegExp, text: string): void {
    const index = regex.lastIndex;
    if (index >= text.length) {
        regex.lastIndex = text.length + 1;
        return;
    }
    if (regex.unicode) {
        const cp = text.codePointAt(index);
        if (cp !== undefined && cp > 0xffff) {
            regex.lastIndex = index + 2;
            return;
        }
    }
    regex.lastIndex = index + 1;
}

/**
 * When a nonempty candidate fails ONLY the whole-word boundary test (e.g. `Pineapple apple apple`
 * matching `apple apple`), resume one Unicode code point after the candidate's start so a valid
 * overlapping phrase starting inside the rejected candidate is never skipped (W16-04).
 */
function advanceAfterRejectedWholeWord(regex: RegExp, text: string, startOffset: number): void {
    if (startOffset >= text.length) {
        regex.lastIndex = text.length + 1;
        return;
    }
    const cp = text.codePointAt(startOffset);
    const step = cp !== undefined && cp > 0xffff ? 2 : 1;
    regex.lastIndex = startOffset + step;
}

interface CompactSearchRun {
    kind: 'html' | 'svg' | 'svg-use' | 'math';
    owner: Element;
    runOrdinalInOwner: number;
    firstMatchIndex: number;
    matchCount: number;
    starts?: Int32Array;
    ends?: Int32Array;
    svgUseOccurrences?: SvgUseOccurrence[];
}

function closestForeignObjectInRoot(el: Element, root: HTMLElement): Element | null {
    let cur: Element | null = el;
    while (cur && cur !== root) {
        if (cur.localName.toLowerCase() === 'foreignobject') return cur;
        cur = cur.parentElement;
    }
    return null;
}

function isZeroSVGLengthList(raw: string): boolean {
    const trimmed = raw.trim();
    if (!trimmed) return true;
    const tokens = trimmed.split(/[\s,]+/).filter(Boolean);
    if (tokens.length === 0) return true;
    return tokens.every(tok => /^[+-]?(?:0+(?:\.0*)?|\.0+)(?:[a-z%]+)?$/i.test(tok));
}

function hasSVGPositioningBreakBetween(prevNode: Text, nextNode: Text, owner: Element): boolean {
    // Two text nodes inside the same SVG <text> belong to different visual words/lines when
    // `nextNode` enters a <tspan> carrying explicit `x`, `y`, or non-zero `dx`/`dy` positioning.
    // Zero-valued SVG length lists (e.g. `dx="0 0"`, `dx="-0"`, `dx="0, +0px"`) cause no displacement (WR-18).
    let cur: Element | null = nextNode.parentElement;
    while (cur && cur !== owner) {
        if (cur.localName.toLowerCase() === 'tspan' && !cur.contains(prevNode)) {
            const x = cur.getAttribute('x');
            const y = cur.getAttribute('y');
            const dx = cur.getAttribute('dx');
            const dy = cur.getAttribute('dy');
            if ((x !== null && x.trim() !== '') || (y !== null && y.trim() !== '')) return true;
            if (dx !== null && !isZeroSVGLengthList(dx)) return true;
            if (dy !== null && !isZeroSVGLengthList(dy)) return true;
        }
        cur = cur.parentElement;
    }
    return false;
}

function createSearchTextWalker(
    subtreeRoot: Node,
    docRoot: HTMLElement,
    visibilityCache: Map<Element, boolean>
): TreeWalker {
    return document.createTreeWalker(
        subtreeRoot,
        NodeFilter.SHOW_TEXT,
        {
            acceptNode: (node) => {
                const parent = node.parentElement;
                if (!parent || parent.closest(SKIP_ANCESTOR_SELECTOR) || hasSkippedRendererOrDiffAncestor(parent, docRoot)) {
                    return NodeFilter.FILTER_REJECT;
                }
                const tagName = parent.tagName.toLowerCase();
                if (['script', 'style', 'noscript', 'defs', 'title', 'desc'].includes(tagName)) {
                    return NodeFilter.FILTER_REJECT;
                }
                if (isInsideNonRenderedSVG(parent, docRoot)) {
                    return NodeFilter.FILTER_REJECT;
                }
                if (!node.textContent || node.textContent.length === 0) {
                    return NodeFilter.FILTER_REJECT;
                }
                if (isRendererOwned(parent, 'search-highlight')) {
                    return NodeFilter.FILTER_REJECT;
                }
                if (isHiddenNode(parent, docRoot, visibilityCache)) {
                    return NodeFilter.FILTER_REJECT;
                }
                return NodeFilter.FILTER_ACCEPT;
            },
        }
    );
}

export class SearchEngine {
    // W34-13: Store compact block-level offset runs (`Int32Array` starts/ends) instead of per-hit
    // DOM objects and span arrays, resolving live Text segments ONLY for the active <=400 highlight
    // window and reusing the index across window transitions without full-document rescans.
    private runs: CompactSearchRun[] = [];
    private totalMatches = 0;
    private windowMatches: SearchMatch[] = [];
    private currentIndex: number = -1;
    private searchQuery: string = '';
    private options: SearchOptions = {
        caseSensitive: false,
        wholeWord: false,
        useRegex: false
    };
    private static readonly MAX_MATERIALIZED_HIGHLIGHTS = 400;
    private highlightClassName = 'search-highlight';
    private activeHighlightClassName = 'search-highlight-active';
    private ownedSpans = new Set<HTMLElement>();
    private ownedClassTargets = new Map<Element, Set<'math-search-highlight' | 'svg-search-highlight'>>();
    private ownedRangeHighlightActive = false;
    private ownedActiveRangeHighlightActive = false;
    private activeTargets: Element[] = [];
    private activeSvgUseOverlayRect: Element | null = null;
    private materializedStart = -1;
    private materializedEnd = -1;
    private fullScanCount = 0;
    private totalMappedSpansInLastWindow = 0;

    constructor() {}

    /** Diagnostic seam for regression tests verifying compact indexing and zero rescans on window crossings (W34-13). */
    public getIndexStatsForTesting(): {
        totalMatches: number;
        runCount: number;
        materializedMatches: number;
        fullScanCount: number;
        totalMappedSpansInLastWindow: number;
    } {
        return {
            totalMatches: this.totalMatches,
            runCount: this.runs.length,
            materializedMatches: this.windowMatches.length,
            fullScanCount: this.fullScanCount,
            totalMappedSpansInLastWindow: this.totalMappedSpansInLastWindow,
        };
    }

    public search(
        query: string,
        options: SearchOptions,
        searchOpts?: { preserveIndex?: number; scroll?: boolean; revealCollapsed?: boolean }
    ): number {
        this.clear();

        if (!query) {
            return 0;
        }

        this.searchQuery = query;
        this.options = { ...options };

        const contentDiv = shellElementById('markdown-preview');
        if (!contentDiv) {
            return 0;
        }

        try {
            const indexed = this.buildIndex(contentDiv, query, options);
            this.runs = indexed.runs;
            this.totalMatches = indexed.totalMatches;

            if (this.totalMatches > 0) {
                const desired = searchOpts?.preserveIndex !== undefined && searchOpts.preserveIndex >= 0
                    ? Math.min(searchOpts.preserveIndex, this.totalMatches - 1)
                    : 0;
                this.currentIndex = desired;
                this.materializeWindowAround(desired);
                this.setActiveMatch(desired, searchOpts?.scroll !== false, searchOpts?.revealCollapsed !== false);
            }

            return this.totalMatches;
        } catch (error) {
            if (error instanceof SyntaxError && options.useRegex) {
                return -1;
            }
            throw error;
        }
    }

    public next(): void {
        if (this.totalMatches === 0) return;

        this.currentIndex = (this.currentIndex + 1) % this.totalMatches;
        this.ensureActiveMatchMaterialized();
        this.setActiveMatch(this.currentIndex);
    }

    public previous(): void {
        if (this.totalMatches === 0) return;

        this.currentIndex = (this.currentIndex - 1 + this.totalMatches) % this.totalMatches;
        this.ensureActiveMatchMaterialized();
        this.setActiveMatch(this.currentIndex);
    }

    private clearHighlightNodes(): void {
        const preview = this.ownedSpans.size > 0 ? shellElementById('markdown-preview') : null;
        // Preserve any live directional selection inside `#markdown-preview` when unwrapping
        // Find spans and normalizing text nodes (W22-23).
        const restoreSelection = preview ? captureRootSelectionRestore(preview) : null;
        for (const el of this.activeTargets) {
            if (isRendererOwned(el, 'search-active')) {
                el.classList.remove(this.activeHighlightClassName);
                unmarkRendererOwned(el, 'search-active');
            }
        }
        this.activeTargets = [];
        if (this.activeSvgUseOverlayRect) {
            unmarkRendererOwned(this.activeSvgUseOverlayRect, 'search-active');
            unmarkRendererOwned(this.activeSvgUseOverlayRect, 'ui-control');
            this.activeSvgUseOverlayRect.remove();
            this.activeSvgUseOverlayRect = null;
        }
        for (const [el, addedClasses] of this.ownedClassTargets) {
            if (addedClasses.has('math-search-highlight')) {
                el.classList.remove('math-search-highlight');
                unmarkRendererOwned(el, 'math-search-highlight');
            }
            if (addedClasses.has('svg-search-highlight')) {
                el.classList.remove('svg-search-highlight');
                unmarkRendererOwned(el, 'svg-search-highlight');
            }
            if (isRendererOwned(el, 'search-active')) {
                el.classList.remove(this.activeHighlightClassName);
                unmarkRendererOwned(el, 'search-active');
            }
        }
        this.ownedClassTargets.clear();
        if (this.ownedRangeHighlightActive || this.ownedActiveRangeHighlightActive) {
            this.ownedRangeHighlightActive = false;
            this.ownedActiveRangeHighlightActive = false;
            try {
                const cssHighlights = (globalThis as unknown as { CSS?: { highlights?: Map<string, unknown> } }).CSS?.highlights;
                cssHighlights?.delete('flux-search-range');
                cssHighlights?.delete('flux-search-range-active');
            } catch { /* ignore */ }
        }

        // Only unwrap spans created by SearchEngine (never flatten document-authored `.search-highlight`).
        const dirtyParents = new Set<Node>();
        for (const highlight of this.ownedSpans) {
            unmarkRendererOwned(highlight, 'search-highlight');
            unmarkRendererOwned(highlight, 'search-active');
            const parent = highlight.parentNode;
            if (parent) {
                const textNode = document.createTextNode(highlight.textContent || '');
                parent.replaceChild(textNode, highlight);
                dirtyParents.add(parent);
            }
        }
        this.ownedSpans.clear();
        dirtyParents.forEach(parent => parent.normalize());
        if (restoreSelection && dirtyParents.size > 0) {
            restoreSelection();
        }
        this.windowMatches = [];
        this.materializedStart = -1;
        this.materializedEnd = -1;
    }

    private findFirstRunAtOrAfter(globalIndex: number): number {
        let lo = 0;
        let hi = this.runs.length;
        while (lo < hi) {
            const mid = (lo + hi) >>> 1;
            const run = this.runs[mid];
            if (run.firstMatchIndex + run.matchCount <= globalIndex) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    private collectLiveRunsForOwner(
        owner: Element,
        kind: 'html' | 'svg',
        root: HTMLElement,
        visibilityCache: Map<Element, boolean>
    ): TextSegment[][] {
        const result: TextSegment[][] = [];
        if (!owner.isConnected || !root.contains(owner)) return result;
        const walker = createSearchTextWalker(owner, root, visibilityCache);
        let curSegments: TextSegment[] = [];
        let curTextLen = 0;

        const flush = () => {
            if (curSegments.length > 0) {
                result.push(curSegments);
                curSegments = [];
                curTextLen = 0;
            }
        };

        let node: Node | null = walker.nextNode();
        while (node) {
            const textNode = node as Text;
            const parent = textNode.parentElement!;
            const inForeignObjectHtml = parent.namespaceURI !== 'http://www.w3.org/2000/svg' && !!closestForeignObjectInRoot(parent, root);
            const isSVG = !inForeignObjectHtml && (parent.namespaceURI === 'http://www.w3.org/2000/svg' || !!parent.closest('svg'));

            if (kind === 'svg') {
                const svgOwner = isSVG ? (parent.closest('text') || parent) : null;
                if (svgOwner !== owner) {
                    flush();
                } else {
                    if (curSegments.length > 0 && hasSVGPositioningBreakBetween(curSegments[curSegments.length - 1].textNode, textNode, owner)) {
                        flush();
                    }
                    const text = textNode.textContent || '';
                    const start = curTextLen;
                    curTextLen += text.length;
                    curSegments.push({ textNode, start, end: curTextLen });
                }
            } else {
                const blockHost = isSVG ? null : findInlineBlockHost(parent, root);
                if (blockHost !== owner) {
                    flush();
                } else {
                    if (curSegments.length > 0 && hasLineBreakBetween(curSegments[curSegments.length - 1].textNode, textNode, owner, root)) {
                        flush();
                    }
                    const text = textNode.textContent || '';
                    const start = curTextLen;
                    curTextLen += text.length;
                    curSegments.push({ textNode, start, end: curTextLen });
                }
            }
            node = walker.nextNode();
        }
        flush();
        return result;
    }

    private mapSingleRangeToSegments(
        segments: readonly TextSegment[],
        startOffset: number,
        endOffset: number
    ): Array<{ textNode: Text; startOffset: number; endOffset: number }> {
        let lo = 0;
        let hi = segments.length;
        while (lo < hi) {
            const mid = (lo + hi) >>> 1;
            if (segments[mid].end <= startOffset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const spans: Array<{ textNode: Text; startOffset: number; endOffset: number }> = [];
        for (let s = lo; s < segments.length; s++) {
            const seg = segments[s];
            if (seg.start >= endOffset) break;
            const localStart = Math.max(0, startOffset - seg.start);
            const localEnd = Math.min(seg.end - seg.start, endOffset - seg.start);
            if (localEnd > localStart) {
                spans.push({ textNode: seg.textNode, startOffset: localStart, endOffset: localEnd });
            }
        }
        return spans;
    }

    private resolveMatchAt(
        globalIndex: number,
        contentDiv: HTMLElement,
        visibilityCache: Map<Element, boolean>,
        htmlOwnerCache: Map<Element, TextSegment[][]>,
        svgOwnerCache: Map<Element, TextSegment[][]>
    ): { match: SearchMatch; spanCost: number } | null {
        const rIdx = this.findFirstRunAtOrAfter(globalIndex);
        if (rIdx >= this.runs.length) return null;
        const run = this.runs[rIdx];
        if (globalIndex < run.firstMatchIndex || globalIndex >= run.firstMatchIndex + run.matchCount) {
            return null;
        }
        if (run.kind === 'math') {
            if (!run.owner.isConnected || !contentDiv.contains(run.owner)) return null;
            return {
                match: {
                    element: run.owner,
                    mathematical: true,
                    textNode: document.createTextNode(''),
                    startOffset: 0,
                    endOffset: 0,
                    index: globalIndex,
                },
                spanCost: 1,
            };
        }
        if (run.kind === 'svg-use') {
            if (!run.owner.isConnected || !contentDiv.contains(run.owner)) return null;
            const localIdx = globalIndex - run.firstMatchIndex;
            const svgUseOccurrence = run.svgUseOccurrences?.[localIdx];
            return {
                match: {
                    svgText: true,
                    element: run.owner,
                    textNode: document.createTextNode(''),
                    startOffset: 0,
                    endOffset: 0,
                    ...(svgUseOccurrence ? { svgUseOccurrence } : {}),
                    index: globalIndex,
                },
                spanCost: 1,
            };
        }
        const cache = run.kind === 'html' ? htmlOwnerCache : svgOwnerCache;
        let liveRuns = cache.get(run.owner);
        if (!liveRuns) {
            liveRuns = this.collectLiveRunsForOwner(run.owner, run.kind, contentDiv, visibilityCache);
            cache.set(run.owner, liveRuns);
        }
        const segs = liveRuns[run.runOrdinalInOwner];
        if (!segs || segs.length === 0 || !run.starts || !run.ends) return null;
        const localIdx = globalIndex - run.firstMatchIndex;
        const spans = this.mapSingleRangeToSegments(segs, run.starts[localIdx], run.ends[localIdx]);
        if (spans.length === 0) return null;
        return {
            match: {
                svgText: run.kind === 'svg',
                element: run.kind === 'svg' ? run.owner : spans[0].textNode.parentElement!,
                textNode: spans[0].textNode,
                startOffset: spans[0].startOffset,
                endOffset: spans[0].endOffset,
                spans,
                index: globalIndex,
            },
            spanCost: run.kind === 'svg' ? 1 : spans.length,
        };
    }

    private materializeWindowAround(centerIndex: number): void {
        const total = this.totalMatches;
        if (total === 0) return;
        const contentDiv = shellElementById('markdown-preview');
        if (!contentDiv) return;
        const spanBudget = SearchEngine.MAX_MATERIALIZED_HIGHLIGHTS;
        this.windowMatches = [];
        this.totalMappedSpansInLastWindow = 0;

        const visibilityCache = new Map<Element, boolean>();
        const htmlOwnerCache = new Map<Element, TextSegment[][]>();
        const svgOwnerCache = new Map<Element, TextSegment[][]>();

        // W35-07: Budget the materialized window by actual rendered DOM highlight node cost
        // (keeping the active match complete, or falling back to a single anchor span + Range
        // highlight when a single match spans > spanBudget text nodes) while keeping
        // `[materializedStart, materializedEnd)` strictly contiguous.
        const centerRes = this.resolveMatchAt(centerIndex, contentDiv, visibilityCache, htmlOwnerCache, svgOwnerCache);
        if (!centerRes) {
            this.materializedStart = centerIndex;
            this.materializedEnd = centerIndex;
            return;
        }
        let usedSpans = centerRes.spanCost;
        if (!centerRes.match.mathematical && !centerRes.match.svgText && centerRes.match.spans && centerRes.match.spans.length > spanBudget) {
            const firstSlice = centerRes.match.spans[0];
            const lastSlice = centerRes.match.spans[centerRes.match.spans.length - 1];
            centerRes.match.fallbackRange = {
                startNode: firstSlice.textNode,
                startOffset: firstSlice.startOffset,
                endNode: lastSlice.textNode,
                endOffset: lastSlice.endOffset,
            };
            centerRes.match.spans = [firstSlice];
            usedSpans = 1;
        }

        const leftMatches: SearchMatch[] = [];
        const rightMatches: SearchMatch[] = [];
        let lo = centerIndex - 1;
        let hi = centerIndex + 1;
        let leftOpen = lo >= 0;
        let rightOpen = hi < total;

        while ((leftOpen || rightOpen) && usedSpans < spanBudget) {
            let advanced = false;
            if (rightOpen) {
                const res = this.resolveMatchAt(hi, contentDiv, visibilityCache, htmlOwnerCache, svgOwnerCache);
                if (!res) {
                    hi++;
                    rightOpen = hi < total;
                    advanced = true;
                } else if (res.spanCost <= spanBudget && usedSpans + res.spanCost <= spanBudget) {
                    rightMatches.push(res.match);
                    usedSpans += res.spanCost;
                    hi++;
                    rightOpen = hi < total;
                    advanced = true;
                } else {
                    rightOpen = false;
                }
            }
            if (leftOpen && usedSpans < spanBudget) {
                const res = this.resolveMatchAt(lo, contentDiv, visibilityCache, htmlOwnerCache, svgOwnerCache);
                if (!res) {
                    lo--;
                    leftOpen = lo >= 0;
                    advanced = true;
                } else if (res.spanCost <= spanBudget && usedSpans + res.spanCost <= spanBudget) {
                    leftMatches.push(res.match);
                    usedSpans += res.spanCost;
                    lo--;
                    leftOpen = lo >= 0;
                    advanced = true;
                } else {
                    leftOpen = false;
                }
            }
            if (!advanced) break;
        }

        leftMatches.reverse();
        this.windowMatches = [...leftMatches, centerRes.match, ...rightMatches];
        this.materializedStart = lo + 1;
        this.materializedEnd = hi;

        this.highlightMatches();
    }

    private ensureActiveMatchMaterialized(): void {
        if (this.currentIndex >= this.materializedStart && this.currentIndex < this.materializedEnd) {
            return;
        }
        if (this.runs.length === 0 || !this.searchQuery) return;
        this.clearHighlightNodes();
        this.currentIndex = Math.max(0, Math.min(this.currentIndex, this.totalMatches - 1));
        this.materializeWindowAround(this.currentIndex);
    }

    public clear(): void {
        this.clearHighlightNodes();
        this.runs = [];
        this.totalMatches = 0;
        this.windowMatches = [];
        this.currentIndex = -1;
        this.searchQuery = '';
        this.fullScanCount = 0;
        this.totalMappedSpansInLastWindow = 0;
    }

    public getCurrentIndex(): number {
        return this.totalMatches > 0 ? this.currentIndex + 1 : 0;
    }

    public getMatchCount(): number {
        return this.totalMatches;
    }

    private buildIndex(
        root: HTMLElement,
        query: string,
        options: SearchOptions
    ): { runs: CompactSearchRun[]; totalMatches: number } {
        this.fullScanCount++;
        const indexedRuns: Array<{ run: CompactSearchRun; sortNode: Node }> = [];
        const regex = this.buildRegex(query, options);
        // Honor whole-word boundary checks on nonempty regex matches as well as literal searches (W15-21).
        const enforceWholeWord = options.wholeWord;
        const isSourceMode = root.classList.contains('source-mode');
        const normalizeProseWhitespace = !options.useRegex && !isSourceMode;
        const visibilityCache = new Map<Element, boolean>();
        const walker = createSearchTextWalker(root, root, visibilityCache);

        const htmlRunOrdinals = new Map<Element, number>();
        const svgRunOrdinals = new Map<Element, number>();

        // Group contiguous HTML text nodes per block host so inline markup (`**test**ing`)
        // shares word boundaries and supports cross-element matches.
        let runHost: Element | null = null;
        let runSegments: TextSegment[] = [];
        let runText = '';

        const flushHTMLRun = () => {
            if (!runHost || !runSegments.length) {
                runHost = null;
                runSegments = [];
                runText = '';
                return;
            }
            const owner = runHost;
            const ordinal = htmlRunOrdinals.get(owner) ?? 0;
            htmlRunOrdinals.set(owner, ordinal + 1);
            const firstTextNode = runSegments[0].textNode;

            const isSourceLineRun = isSourceMode && owner.classList.contains('source-diff-line');
            const isPreRun = runSegments.some(seg => elementWhitespaceMode(seg.textNode.parentElement, root) !== 'collapse');
            // Preserve nonempty whitespace runs inside source rows and preformatted content (W17-13)
            // while still ignoring synthetic empty-line `\n` height spacers and inter-block HTML whitespace.
            const isSyntheticEmptySourceRow = isSourceLineRun && (runText === '\n' || runText === '\r\n');
            const hasSearchableContent = runText.length > 0
                && !isSyntheticEmptySourceRow
                && (runText.trim().length > 0 || isSourceLineRun || isPreRun);
            if (!hasSearchableContent) {
                runHost = null;
                runSegments = [];
                runText = '';
                return;
            }
            let searchText = runText;
            let normRawStart: number[] | null = null;
            let normRawEnd: number[] | null = null;
            if (normalizeProseWhitespace) {
                // For literal prose searches, collapse ASCII whitespace runs in normal containers
                // and horizontal spaces in `pre-line` containers while preserving `pre-line` line
                // breaks and `pre`/`pre-wrap` spaces verbatim with exact raw offsets (W15-20, W23-22).
                const normChars: string[] = [];
                const rawStarts: number[] = [];
                const rawEnds: number[] = [];
                let prevCollapsedWS = false;
                for (const seg of runSegments) {
                    const wsMode = elementWhitespaceMode(seg.textNode.parentElement, root);
                    const segText = runText.slice(seg.start, seg.end);
                    for (let i = 0; i < segText.length; i++) {
                        const rawIdx = seg.start + i;
                        const ch = segText[i];
                        const collapsesHere =
                            (wsMode === 'collapse' && (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '\f'))
                            || (wsMode === 'pre-line' && (ch === ' ' || ch === '\t' || ch === '\f'));
                        if (collapsesHere) {
                            if (prevCollapsedWS) {
                                rawEnds[rawEnds.length - 1] = rawIdx + 1;
                            } else {
                                normChars.push(' ');
                                rawStarts.push(rawIdx);
                                rawEnds.push(rawIdx + 1);
                                prevCollapsedWS = true;
                            }
                        } else {
                            normChars.push(ch);
                            rawStarts.push(rawIdx);
                            rawEnds.push(rawIdx + 1);
                            prevCollapsedWS = false;
                        }
                    }
                }
                searchText = normChars.join('');
                normRawStart = rawStarts;
                normRawEnd = rawEnds;
            }

            let cjkCache: CJKBoundaryCache | null | undefined;
            const getCache = () => {
                if (cjkCache === undefined) cjkCache = buildCJKBoundaryCache(searchText);
                return cjkCache;
            };

            regex.lastIndex = 0;
            const rawStartsOut: number[] = [];
            const rawEndsOut: number[] = [];
            let match: RegExpExecArray | null = regex.exec(searchText);
            while (match) {
                const startOffset = match.index;
                const endOffset = match.index + match[0].length;
                if (endOffset > startOffset) {
                    if (!enforceWholeWord || matchesWholeWordBoundary(searchText, startOffset, endOffset, getCache)) {
                        const mappedStart = normRawStart ? normRawStart[startOffset] : startOffset;
                        const mappedEnd = normRawEnd ? normRawEnd[endOffset - 1] : endOffset;
                        rawStartsOut.push(mappedStart);
                        rawEndsOut.push(mappedEnd);
                    } else {
                        advanceAfterRejectedWholeWord(regex, searchText, startOffset);
                    }
                } else if (match.index === regex.lastIndex) {
                    advanceZeroLengthRegexIndex(regex, searchText);
                }
                match = regex.exec(searchText);
            }
            if (rawStartsOut.length > 0) {
                indexedRuns.push({
                    run: {
                        kind: 'html',
                        owner,
                        runOrdinalInOwner: ordinal,
                        firstMatchIndex: 0,
                        matchCount: rawStartsOut.length,
                        starts: Int32Array.from(rawStartsOut),
                        ends: Int32Array.from(rawEndsOut),
                    },
                    sortNode: firstTextNode,
                });
            }

            runHost = null;
            runSegments = [];
            runText = '';
        };

        let svgRunOwner: Element | null = null;
        let svgRunSegments: TextSegment[] = [];
        let svgRunText = '';

        const flushSVGRun = () => {
            if (!svgRunOwner || svgRunSegments.length === 0) {
                svgRunOwner = null;
                svgRunSegments = [];
                svgRunText = '';
                return;
            }
            const owner = svgRunOwner;
            const ordinal = svgRunOrdinals.get(owner) ?? 0;
            svgRunOrdinals.set(owner, ordinal + 1);
            const firstTextNode = svgRunSegments[0].textNode;

            if (svgRunText.trim() !== '') {
                // R46 F-14: Normalize collapsible whitespace in SVG `<text>`/`<tspan>` runs for
                // literal Find while preserving `xml:space="preserve"`, CSS `white-space:pre*`,
                // positioning breaks, and raw regex searches.
                let searchText = svgRunText;
                let normRawStart: number[] | null = null;
                let normRawEnd: number[] | null = null;
                if (normalizeProseWhitespace) {
                    const norm = normalizeRunSegmentsWhitespace(svgRunText, svgRunSegments, root, svgElementWhitespaceMode);
                    searchText = norm.searchText;
                    normRawStart = norm.normRawStart;
                    normRawEnd = norm.normRawEnd;
                }
                let svgCjkCache: CJKBoundaryCache | null | undefined;
                const getSvgCache = () => {
                    if (svgCjkCache === undefined) svgCjkCache = buildCJKBoundaryCache(searchText);
                    return svgCjkCache;
                };
                const rawStartsOut: number[] = [];
                const rawEndsOut: number[] = [];
                regex.lastIndex = 0;
                let match: RegExpExecArray | null = regex.exec(searchText);
                while (match) {
                    const startOffset = match.index;
                    const endOffset = match.index + match[0].length;
                    if (endOffset > startOffset) {
                        if (!enforceWholeWord || matchesWholeWordBoundary(searchText, startOffset, endOffset, getSvgCache)) {
                            const mappedStart = normRawStart ? normRawStart[startOffset] : startOffset;
                            const mappedEnd = normRawEnd ? normRawEnd[endOffset - 1] : endOffset;
                            rawStartsOut.push(mappedStart);
                            rawEndsOut.push(mappedEnd);
                        } else {
                            advanceAfterRejectedWholeWord(regex, searchText, startOffset);
                        }
                    } else if (match.index === regex.lastIndex) {
                        advanceZeroLengthRegexIndex(regex, searchText);
                    }
                    match = regex.exec(searchText);
                }
                if (rawStartsOut.length > 0) {
                    indexedRuns.push({
                        run: {
                            kind: 'svg',
                            owner,
                            runOrdinalInOwner: ordinal,
                            firstMatchIndex: 0,
                            matchCount: rawStartsOut.length,
                            starts: Int32Array.from(rawStartsOut),
                            ends: Int32Array.from(rawEndsOut),
                        },
                        sortNode: firstTextNode,
                    });
                }
            }
            svgRunOwner = null;
            svgRunSegments = [];
            svgRunText = '';
        };

        let node: Node | null = walker.nextNode();
        while (node) {
            const textNode = node as Text;
            const text = textNode.textContent || '';
            const parent = textNode.parentElement!;
            // W27-08: XHTML labels inside `<foreignObject>` (e.g. Mermaid HTML labels containing
            // `<b>key</b>board`) follow HTML inline-run grouping by local HTML block/foreignObject
            // host rather than splitting per SVG element, while keeping true SVG `<text>`/`<tspan>`
            // on the class-based SVG highlight path.
            const inForeignObjectHtml = parent.namespaceURI !== 'http://www.w3.org/2000/svg' && !!closestForeignObjectInRoot(parent, root);
            const isSVG = !inForeignObjectHtml && (parent.namespaceURI === 'http://www.w3.org/2000/svg' || !!parent.closest('svg'));

            if (isSVG) {
                flushHTMLRun();
                const svgTextOwner = parent.closest('text') || parent;
                if (svgRunOwner !== svgTextOwner) {
                    flushSVGRun();
                    svgRunOwner = svgTextOwner;
                } else if (svgRunSegments.length > 0) {
                    const prevNode = svgRunSegments[svgRunSegments.length - 1].textNode;
                    if (hasSVGPositioningBreakBetween(prevNode, textNode, svgTextOwner)) {
                        flushSVGRun();
                        svgRunOwner = svgTextOwner;
                    }
                }
                const start = svgRunText.length;
                svgRunText += text;
                svgRunSegments.push({ textNode, start, end: svgRunText.length });
            } else {
                flushSVGRun();
                const blockHost = findInlineBlockHost(parent, root);
                // Break inline runs across <br>, <hr>, or different block containers.
                if (runHost !== blockHost) {
                    flushHTMLRun();
                    runHost = blockHost;
                } else if (runSegments.length > 0) {
                    const prevNode = runSegments[runSegments.length - 1].textNode;
                    if (hasLineBreakBetween(prevNode, textNode, blockHost, root)) {
                        flushHTMLRun();
                        runHost = blockHost;
                    }
                }
                const start = runText.length;
                runText += text;
                runSegments.push({ textNode, start, end: runText.length });
            }

            node = walker.nextNode();
        }
        flushHTMLRun();
        flushSVGRun();

        // R46 F-15 & R59 W-F03/W-F11/W-F12/W-F13: Index visible validated local SVG `<use href="#...">`
        // instances that instantiate `<defs>`/`<symbol>` `<text>` labels using an O(1)-per-use outer-SVG
        // ID map, outermost SVG resolution, target-root visibility checks (excluding `<defs>` itself),
        // and stack-scoped cycle detection with bounded subtree memoization.
        const XLINK_NS = 'http://www.w3.org/1999/xlink';
        const outerSvgIdMaps = new WeakMap<Element, Map<string, Element>>();
        const outermostSvgFor = (el: Element): Element | null => {
            let outer = el.closest('svg');
            while (outer?.parentElement?.closest('svg')) {
                outer = outer.parentElement.closest('svg');
            }
            return outer;
        };
        const getOuterSvgIdMap = (outerSvg: Element): Map<string, Element> => {
            let map = outerSvgIdMaps.get(outerSvg);
            if (!map) {
                map = new Map<string, Element>();
                const outerId = outerSvg.getAttribute('id');
                if (outerId) map.set(outerId, outerSvg);
                for (const candidate of Array.from(outerSvg.querySelectorAll('[id]'))) {
                    const cid = candidate.getAttribute('id');
                    if (cid && !map.has(cid)) {
                        map.set(cid, candidate);
                    }
                }
                outerSvgIdMaps.set(outerSvg, map);
            }
            return map;
        };
        const resolveLocalSvgUseTarget = (useEl: Element): Element | null => {
            const hasHref = useEl.hasAttribute('href');
            const rawHref = hasHref
                ? (useEl.getAttribute('href') ?? '').trim()
                : (useEl.getAttributeNS(XLINK_NS, 'href') ?? useEl.getAttribute('xlink:href') ?? '').trim();
            // R62 W-F10: Reuse `decodeLocalSVGFragmentId` so percent-encoded local SVG fragments
            // (e.g. `#%E5%8C%BA` -> `区`, `#a%25b` -> `a%b`) match literal target IDs once without
            // double-decoding or accepting non-local/malformed references.
            const targetId = decodeLocalSVGFragmentId(rawHref);
            if (targetId === null) return null;
            const outerSvg = outermostSvgFor(useEl);
            if (!outerSvg) return null;
            return getOuterSvgIdMap(outerSvg).get(targetId) ?? null;
        };
        const isSelfDisplayHidden = (el: Element): boolean => {
            if ((el as HTMLElement).hidden || el.hasAttribute('hidden')) return true;
            const displayAttr = el.getAttribute('display')?.trim().toLowerCase();
            if (displayAttr === 'none') return true;
            const elStyle = (el as HTMLElement | SVGElement).style;
            const inlineDisplay = elStyle
                ? (elStyle.display?.trim().toLowerCase() || '')
                : parseInlineStyleDeclaration(el.getAttribute('style'), 'display');
            if (inlineDisplay === 'none') return true;
            if (typeof getComputedStyle === 'function') {
                try {
                    const computed = getComputedStyle(el);
                    if (computed?.display === 'none') return true;
                } catch {
                    // ignore disconnected or unsupported element
                }
            }
            return false;
        };
        const resolveElementVisibilityHidden = (el: Element, inheritedHidden: boolean): boolean => {
            const visAttr = el.getAttribute('visibility')?.trim().toLowerCase();
            const elStyle = (el as HTMLElement | SVGElement).style;
            const inlineVis = elStyle
                ? (elStyle.visibility?.trim().toLowerCase() || '')
                : parseInlineStyleDeclaration(el.getAttribute('style'), 'visibility');
            const explicit = inlineVis || visAttr || '';
            if (explicit === 'hidden' || explicit === 'collapse') return true;
            if (explicit === 'visible') return false;
            return inheritedHidden;
        };
        const countMatchesInRuns = (runs: ReadonlyArray<{ text: string; segments: TextSegment[] }>): number => {
            let count = 0;
            for (const tr of runs) {
                const searchText = normalizeProseWhitespace
                    ? normalizeRunSegmentsWhitespace(tr.text, tr.segments, root, svgElementWhitespaceMode).searchText
                    : tr.text;
                let useCjkCache: CJKBoundaryCache | null | undefined;
                const getUseCache = () => {
                    if (useCjkCache === undefined) useCjkCache = buildCJKBoundaryCache(searchText);
                    return useCjkCache;
                };
                regex.lastIndex = 0;
                let m: RegExpExecArray | null = regex.exec(searchText);
                while (m) {
                    const sOff = m.index;
                    const eOff = m.index + m[0].length;
                    if (eOff > sOff) {
                        if (!enforceWholeWord || matchesWholeWordBoundary(searchText, sOff, eOff, getUseCache)) {
                            count++;
                        } else {
                            advanceAfterRejectedWholeWord(regex, searchText, sOff);
                        }
                    } else if (m.index === regex.lastIndex) {
                        advanceZeroLengthRegexIndex(regex, searchText);
                    }
                    m = regex.exec(searchText);
                }
            }
            return count;
        };
        const svgUseSubtreeMemoVisible = new WeakMap<Element, Map<number, number>>();
        const svgUseSubtreeMemoHidden = new WeakMap<Element, Map<number, number>>();
        const collectTextElementRuns = (
            textEl: Element,
            textVisHidden: boolean
        ): Array<{ text: string; segments: TextSegment[] }> => {
            const runsOut: Array<{ text: string; segments: TextSegment[] }> = [];
            let acc = '';
            let segs: TextSegment[] = [];
            const flushLocal = () => {
                if (acc.trim() !== '' && segs.length > 0) {
                    runsOut.push({ text: acc, segments: segs });
                }
                acc = '';
                segs = [];
            };
            const isDescendantHidden = (p: Element): boolean => {
                const chain: Element[] = [];
                let cur: Element | null = p;
                while (cur && cur !== textEl) {
                    chain.push(cur);
                    if (isSelfDisplayHidden(cur)) return true;
                    cur = cur.parentElement;
                }
                let visHidden = textVisHidden;
                for (let idx = chain.length - 1; idx >= 0; idx--) {
                    visHidden = resolveElementVisibilityHidden(chain[idx], visHidden);
                }
                return visHidden;
            };
            const tw = document.createTreeWalker(textEl, NodeFilter.SHOW_TEXT, {
                acceptNode: (n) => {
                    const p = n.parentElement;
                    if (!p) return NodeFilter.FILTER_REJECT;
                    const tag = p.localName.toLowerCase();
                    if (['script', 'style', 'noscript', 'title', 'desc', 'defs'].includes(tag)) {
                        return NodeFilter.FILTER_REJECT;
                    }
                    if (!n.textContent) return NodeFilter.FILTER_REJECT;
                    if (isDescendantHidden(p)) return NodeFilter.FILTER_REJECT;
                    return NodeFilter.FILTER_ACCEPT;
                },
            });
            let tn: Node | null = tw.nextNode();
            while (tn) {
                const txt = tn as Text;
                if (segs.length > 0 && hasSVGPositioningBreakBetween(segs[segs.length - 1].textNode, txt, textEl)) {
                    flushLocal();
                }
                const s = acc.length;
                acc += txt.textContent || '';
                segs.push({ textNode: txt, start: s, end: acc.length });
                tn = tw.nextNode();
            }
            flushLocal();
            return runsOut;
        };
        const SVG_USE_NON_RENDERED_TAGS = new Set([
            'defs', 'marker', 'pattern', 'clippath', 'mask', 'script', 'style', 'noscript', 'title', 'desc',
        ]);
        const MAX_SVG_USE_TRAVERSAL_STEPS = 10_000;
        let svgUseTraversalBudget = MAX_SVG_USE_TRAVERSAL_STEPS;

        const countUseTargetMatches = (
            targetEl: Element,
            activePath: Set<Element>,
            useDepth: number,
            inheritedVisHidden: boolean
        ): { count: number; hitCycle: boolean; hitBudget: boolean } => {
            if (useDepth > 8) return { count: 0, hitCycle: false, hitBudget: false };
            if (svgUseTraversalBudget <= 0) return { count: 0, hitCycle: false, hitBudget: true };
            if (activePath.has(targetEl)) return { count: 0, hitCycle: true, hitBudget: false };
            if (isSelfDisplayHidden(targetEl)) return { count: 0, hitCycle: false, hitBudget: false };
            const targetTag = targetEl.localName.toLowerCase();
            if (['script', 'style', 'noscript', 'title', 'desc'].includes(targetTag)) {
                return { count: 0, hitCycle: false, hitBudget: false };
            }
            const memoTable = inheritedVisHidden ? svgUseSubtreeMemoHidden : svgUseSubtreeMemoVisible;
            const cachedByDepth = memoTable.get(targetEl);
            const cachedCount = cachedByDepth?.get(useDepth);
            if (cachedCount !== undefined) {
                return { count: cachedCount, hitCycle: false, hitBudget: false };
            }

            activePath.add(targetEl);
            let total = 0;
            let hitCycle = false;
            let hitBudget = false;
            try {
                // R60 W-F10: Traverse ordinary DOM descendants iteratively without consuming
                // `<use>`-hop depth, incrementing `useDepth` only across `<use>` reference hops
                // while retaining cycle detection and a total traversal step budget.
                const stack: Array<{ el: Element; visHidden: boolean }> = [
                    { el: targetEl, visHidden: inheritedVisHidden },
                ];
                while (stack.length > 0) {
                    if (svgUseTraversalBudget <= 0) {
                        hitBudget = true;
                        break;
                    }
                    svgUseTraversalBudget--;
                    const current = stack.pop()!;
                    const el = current.el;
                    if (el !== targetEl) {
                        if (isSelfDisplayHidden(el)) continue;
                        if (activePath.has(el)) {
                            hitCycle = true;
                            continue;
                        }
                    }
                    const elTag = el.localName.toLowerCase();
                    if (el !== targetEl && SVG_USE_NON_RENDERED_TAGS.has(elTag)) continue;
                    const effectiveVisHidden = resolveElementVisibilityHidden(el, current.visHidden);
                    if (elTag === 'use') {
                        const nested = resolveLocalSvgUseTarget(el);
                        if (nested) {
                            const addedSelf = el !== targetEl && !activePath.has(el);
                            if (addedSelf) activePath.add(el);
                            try {
                                const res = countUseTargetMatches(nested, activePath, useDepth + 1, effectiveVisHidden);
                                total += res.count;
                                hitCycle = hitCycle || res.hitCycle;
                                hitBudget = hitBudget || res.hitBudget;
                            } finally {
                                if (addedSelf) activePath.delete(el);
                            }
                        }
                    } else if (elTag === 'text') {
                        const runs = collectTextElementRuns(el, effectiveVisHidden);
                        if (runs.length > 0) {
                            total += countMatchesInRuns(runs);
                        }
                    } else {
                        const children = el.children;
                        for (let ci = children.length - 1; ci >= 0; ci--) {
                            stack.push({ el: children[ci], visHidden: effectiveVisHidden });
                        }
                    }
                }
            } finally {
                activePath.delete(targetEl);
            }
            if (!hitCycle && !hitBudget) {
                let byDepth = memoTable.get(targetEl);
                if (!byDepth) {
                    byDepth = new Map<number, number>();
                    memoTable.set(targetEl, byDepth);
                }
                byDepth.set(useDepth, total);
            }
            return { count: total, hitCycle, hitBudget };
        };
        const MAX_SVG_USE_OCCURRENCES_PER_OWNER = 512;

        const collectUseTargetOccurrences = (
            targetEl: Element,
            activePath: Set<Element>,
            useDepth: number,
            inheritedVisHidden: boolean,
            prefixHops: readonly Element[],
            out: SvgUseOccurrence[],
            budgetRef: { steps: number }
        ): void => {
            if (useDepth > 8 || budgetRef.steps <= 0 || out.length >= MAX_SVG_USE_OCCURRENCES_PER_OWNER) return;
            if (activePath.has(targetEl)) return;
            if (isSelfDisplayHidden(targetEl)) return;
            const targetTag = targetEl.localName.toLowerCase();
            if (['script', 'style', 'noscript', 'title', 'desc'].includes(targetTag)) return;

            activePath.add(targetEl);
            try {
                const stack: Array<{ el: Element; visHidden: boolean; hops: Element[] }> = [
                    { el: targetEl, visHidden: inheritedVisHidden, hops: [...prefixHops] },
                ];
                while (stack.length > 0 && budgetRef.steps > 0 && out.length < MAX_SVG_USE_OCCURRENCES_PER_OWNER) {
                    budgetRef.steps--;
                    const current = stack.pop()!;
                    const el = current.el;
                    if (el !== targetEl) {
                        if (isSelfDisplayHidden(el)) continue;
                        if (activePath.has(el)) continue;
                    }
                    const elTag = el.localName.toLowerCase();
                    if (el !== targetEl && SVG_USE_NON_RENDERED_TAGS.has(elTag)) continue;
                    const effectiveVisHidden = resolveElementVisibilityHidden(el, current.visHidden);
                    if (elTag === 'use') {
                        const nested = resolveLocalSvgUseTarget(el);
                        if (nested) {
                            const addedSelf = el !== targetEl && !activePath.has(el);
                            if (addedSelf) activePath.add(el);
                            try {
                                collectUseTargetOccurrences(
                                    nested,
                                    activePath,
                                    useDepth + 1,
                                    effectiveVisHidden,
                                    [...current.hops, el],
                                    out,
                                    budgetRef
                                );
                            } finally {
                                if (addedSelf) activePath.delete(el);
                            }
                        }
                    } else if (elTag === 'text') {
                        const runs = collectTextElementRuns(el, effectiveVisHidden);
                        if (runs.length > 0) {
                            const count = countMatchesInRuns(runs);
                            for (let occ = 0; occ < count && out.length < MAX_SVG_USE_OCCURRENCES_PER_OWNER; occ++) {
                                out.push({
                                    hops: [...current.hops],
                                    textEl: el,
                                    matchOrdinalInText: occ,
                                });
                            }
                        }
                    } else {
                        const nextHops = [...current.hops, el];
                        const children = el.children;
                        for (let ci = children.length - 1; ci >= 0; ci--) {
                            stack.push({ el: children[ci], visHidden: effectiveVisHidden, hops: nextHops });
                        }
                    }
                }
            } finally {
                activePath.delete(targetEl);
            }
        };

        for (const useEl of Array.from(root.querySelectorAll('svg use'))) {
            if (useEl.closest(SKIP_ANCESTOR_SELECTOR) || hasSkippedRendererOrDiffAncestor(useEl, root)) continue;
            if (isInsideNonRenderedSVG(useEl, root) || isHiddenNode(useEl, root, visibilityCache)) continue;
            const targetEl = resolveLocalSvgUseTarget(useEl);
            if (!targetEl) continue;
            svgUseTraversalBudget = MAX_SVG_USE_TRAVERSAL_STEPS;
            const { count: totalUseMatches } = countUseTargetMatches(targetEl, new Set<Element>([useEl]), 0, false);
            if (totalUseMatches > 0) {
                const svgUseOccurrences: SvgUseOccurrence[] = [];
                collectUseTargetOccurrences(
                    targetEl,
                    new Set<Element>([useEl]),
                    0,
                    false,
                    [useEl],
                    svgUseOccurrences,
                    { steps: MAX_SVG_USE_TRAVERSAL_STEPS }
                );
                indexedRuns.push({
                    run: {
                        kind: 'svg-use',
                        owner: useEl,
                        runOrdinalInOwner: 0,
                        firstMatchIndex: 0,
                        matchCount: totalUseMatches,
                        ...(svgUseOccurrences.length > 0 ? { svgUseOccurrences } : {}),
                    },
                    sortNode: useEl,
                });
            }
        }

        root.querySelectorAll<HTMLElement>('.flux-math-source').forEach(element => {
            if (isHiddenNode(element, root)) return;
            const source = originalMathSource(element);
            if (source === undefined) return;
            let mathCjkCache: CJKBoundaryCache | null | undefined;
            const getMathCache = () => {
                if (mathCjkCache === undefined) mathCjkCache = buildCJKBoundaryCache(source);
                return mathCjkCache;
            };
            regex.lastIndex = 0;
            let m: RegExpExecArray | null;
            let matched = false;
            while ((m = regex.exec(source)) !== null) {
                if (m[0].length > 0) {
                    if (!enforceWholeWord || matchesWholeWordBoundary(source, m.index, m.index + m[0].length, getMathCache)) {
                        matched = true;
                        break;
                    }
                    advanceAfterRejectedWholeWord(regex, source, m.index);
                } else if (m.index === regex.lastIndex) {
                    advanceZeroLengthRegexIndex(regex, source);
                }
            }
            if (!matched) return;
            indexedRuns.push({
                run: {
                    kind: 'math',
                    owner: element,
                    runOrdinalInOwner: 0,
                    firstMatchIndex: 0,
                    matchCount: 1,
                },
                sortNode: element,
            });
        });

        indexedRuns.sort((a, b) => {
            if (a.sortNode === b.sortNode) {
                return (a.run.starts?.[0] ?? 0) - (b.run.starts?.[0] ?? 0);
            }
            return a.sortNode.compareDocumentPosition(b.sortNode) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
        });

        let cursor = 0;
        const runs: CompactSearchRun[] = new Array(indexedRuns.length);
        for (let i = 0; i < indexedRuns.length; i++) {
            const run = indexedRuns[i].run;
            run.firstMatchIndex = cursor;
            cursor += run.matchCount;
            runs[i] = run;
        }
        return { runs, totalMatches: cursor };
    }

    private buildRegex(query: string, options: SearchOptions): RegExp {
        const flags = options.caseSensitive ? 'gu' : 'giu';
        if (options.useRegex) {
            try {
                return new RegExp(query, flags);
            } catch {
                // Fallback without 'u' flag for legacy regexes relying on non-Unicode escapes.
                return new RegExp(query, options.caseSensitive ? 'g' : 'gi');
            }
        }
        const escaped = query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        // Reuse Unicode flag (`gu`/`giu`) for escaped literals so supplementary-plane case folding
        // (e.g. Deseret U+10428 / U+10400) matches consistently across literal and regex Find (W17-16).
        return new RegExp(escaped, flags);
    }

    /**
     * Groups active-window match slices by Text node and builds ONE fragment per Text node so multiple
     * occurrences (and matches spanning inline markup) each receive connected highlight spans.
     */
    private highlightMatches(): void {
        interface SliceRef {
            match: SearchMatch;
            startOffset: number;
            endOffset: number;
            isPrimary: boolean;
        }
        const byTextNode = new Map<Text, SliceRef[]>();

        for (let mIdx = 0; mIdx < this.windowMatches.length; mIdx++) {
            const match = this.windowMatches[mIdx];
            if (match.mathematical) {
                if (!match.element.classList.contains('math-search-highlight')) {
                    match.element.classList.add('math-search-highlight');
                    markRendererOwned(match.element, 'math-search-highlight');
                    let set = this.ownedClassTargets.get(match.element);
                    if (!set) { set = new Set(); this.ownedClassTargets.set(match.element, set); }
                    set.add('math-search-highlight');
                }
                continue;
            }
            if (match.svgText) {
                // Never insert HTML <span> inside SVG <text> (causes SVG labels to disappear).
                // WR-08: Track preexisting class membership so authored SVG classes survive Find and export.
                if (!match.element.classList.contains('svg-search-highlight')) {
                    match.element.classList.add('svg-search-highlight');
                    markRendererOwned(match.element, 'svg-search-highlight');
                    let set = this.ownedClassTargets.get(match.element);
                    if (!set) { set = new Set(); this.ownedClassTargets.set(match.element, set); }
                    set.add('svg-search-highlight');
                }
                continue;
            }
            const slices = match.spans && match.spans.length > 0
                ? match.spans
                : [{ textNode: match.textNode, startOffset: match.startOffset, endOffset: match.endOffset }];
            match.elements = [];
            slices.forEach((slice, idx) => {
                let list = byTextNode.get(slice.textNode);
                if (!list) {
                    list = [];
                    byTextNode.set(slice.textNode, list);
                }
                list.push({
                    match,
                    startOffset: slice.startOffset,
                    endOffset: slice.endOffset,
                    isPrimary: idx === 0,
                });
            });
        }

        const preview = byTextNode.size > 0 ? shellElementById('markdown-preview') : null;
        const restoreSelection = preview ? captureRootSelectionRestore(preview) : null;
        // WR-06: Record replacement text-node segments whenever a text node is split so fallback
        // ranges whose start or end node was also split by another match map onto exact boundaries.
        const replacedTextSegments = new Map<Text, Array<{ start: number; end: number; textNode: Text }>>();
        for (const [textNode, nodeSlices] of byTextNode) {
            const parent = textNode.parentNode;
            if (!parent) continue;
            const text = textNode.textContent || '';
            nodeSlices.sort((a, b) => a.startOffset - b.startOffset);

            const fragment = document.createDocumentFragment();
            const segments: Array<{ start: number; end: number; textNode: Text }> = [];
            let cursor = 0;

            for (const slice of nodeSlices) {
                const start = Math.max(cursor, slice.startOffset);
                const end = Math.max(start, slice.endOffset);
                if (start > cursor) {
                    const beforeNode = document.createTextNode(text.slice(cursor, start));
                    segments.push({ start: cursor, end: start, textNode: beforeNode });
                    fragment.appendChild(beforeNode);
                }
                const span = document.createElement('span');
                span.className = this.highlightClassName;
                span.textContent = text.slice(start, end);
                span.dataset.matchIndex = slice.match.index.toString();
                markRendererOwned(span, 'search-highlight');
                this.ownedSpans.add(span);
                fragment.appendChild(span);
                const spanText = span.firstChild as Text | null;
                if (spanText && end > start) {
                    segments.push({ start, end, textNode: spanText });
                }

                if (slice.isPrimary) {
                    slice.match.textNode = spanText || textNode;
                    slice.match.element = span;
                }
                slice.match.elements?.push(span);
                cursor = end;
            }

            if (cursor < text.length) {
                const tailNode = document.createTextNode(text.slice(cursor));
                segments.push({ start: cursor, end: text.length, textNode: tailNode });
                fragment.appendChild(tailNode);
            }

            replacedTextSegments.set(textNode, segments);
            parent.replaceChild(fragment, textNode);
        }
        const resolveBoundary = (
            origNode: Text,
            origOffset: number,
            bias: 'start' | 'end'
        ): { node: Text; offset: number } | null => {
            if (origNode.isConnected) {
                return { node: origNode, offset: Math.max(0, Math.min(origOffset, origNode.length)) };
            }
            const segs = replacedTextSegments.get(origNode);
            if (!segs || segs.length === 0) return null;
            if (bias === 'start') {
                for (const seg of segs) {
                    if (origOffset >= seg.start && origOffset < seg.end && seg.textNode.isConnected) {
                        return { node: seg.textNode, offset: origOffset - seg.start };
                    }
                }
                const last = segs[segs.length - 1];
                if (origOffset >= last.end && last.textNode.isConnected) {
                    return { node: last.textNode, offset: last.textNode.length };
                }
                return null;
            }
            for (const seg of segs) {
                if (origOffset > seg.start && origOffset <= seg.end && seg.textNode.isConnected) {
                    return { node: seg.textNode, offset: origOffset - seg.start };
                }
            }
            if (origOffset === 0 && segs[0].textNode.isConnected) {
                return { node: segs[0].textNode, offset: 0 };
            }
            return null;
        };
        // Apply optional CSS Custom Highlight API range for any single match whose fragment count
        // exceeded MAX_MATERIALIZED_HIGHLIGHTS so full visual coverage requires only 1 DOM span (W35-07, WR-06).
        const fallbackRanges: Range[] = [];
        for (const match of this.windowMatches) {
            const fb = match.fallbackRange;
            match.resolvedFallbackRange = undefined;
            if (!fb) continue;
            try {
                const range = document.createRange();
                const resolvedStart = resolveBoundary(fb.startNode, fb.startOffset, 'start');
                if (resolvedStart) {
                    range.setStart(resolvedStart.node, resolvedStart.offset);
                } else if (match.element.isConnected) {
                    range.setStartBefore(match.element);
                } else {
                    continue;
                }
                const resolvedEnd = resolveBoundary(fb.endNode, fb.endOffset, 'end');
                if (resolvedEnd) {
                    range.setEnd(resolvedEnd.node, resolvedEnd.offset);
                } else if (match.element.isConnected) {
                    range.setEndAfter(match.element);
                } else {
                    continue;
                }
                match.resolvedFallbackRange = range;
                fallbackRanges.push(range);
            } catch { /* ignore invalid range endpoints */ }
        }
        if (fallbackRanges.length > 0) {
            try {
                const globalAny = globalThis as unknown as {
                    CSS?: { highlights?: Map<string, unknown> };
                    Highlight?: new (...ranges: Range[]) => unknown;
                };
                if (globalAny.CSS?.highlights && typeof globalAny.Highlight === 'function') {
                    globalAny.CSS.highlights.set('flux-search-range', new globalAny.Highlight(...fallbackRanges));
                    this.ownedRangeHighlightActive = true;
                }
            } catch { /* ignore */ }
        }
        // Record the exact number of rendered highlight nodes in this window (W35-07).
        this.totalMappedSpansInLastWindow = this.ownedSpans.size + this.ownedClassTargets.size;
        if (restoreSelection) {
            restoreSelection();
        }
    }

    private revealIfCollapsed(target: Element): void {
        revealCollapsedAncestors(target, { focus: false });
    }

    private setActiveMatch(index: number, shouldScroll = true, revealCollapsed = true): void {
        if (index < 0 || index >= this.totalMatches) return;

        for (const el of this.activeTargets) {
            if (isRendererOwned(el, 'search-active')) {
                el.classList.remove(this.activeHighlightClassName);
                unmarkRendererOwned(el, 'search-active');
            }
        }
        this.activeTargets = [];
        if (this.activeSvgUseOverlayRect) {
            unmarkRendererOwned(this.activeSvgUseOverlayRect, 'search-active');
            unmarkRendererOwned(this.activeSvgUseOverlayRect, 'ui-control');
            this.activeSvgUseOverlayRect.remove();
            this.activeSvgUseOverlayRect = null;
        }
        if (this.ownedActiveRangeHighlightActive) {
            this.ownedActiveRangeHighlightActive = false;
            try {
                const cssHighlights = (globalThis as unknown as { CSS?: { highlights?: Map<string, unknown> } }).CSS?.highlights;
                cssHighlights?.delete('flux-search-range-active');
            } catch { /* ignore */ }
        }

        const direct = this.windowMatches[index - this.materializedStart];
        const match = direct && direct.index === index
            ? direct
            : this.windowMatches.find(m => m.index === index);
        if (!match) return;
        const targets = match.elements && match.elements.length > 0 ? match.elements : [match.element];
        if (revealCollapsed) {
            this.revealIfCollapsed(targets[0]);
        }
        for (const target of targets) {
            // WR-08: Only mark `search-active` as renderer-owned when Find itself added the class.
            if (!target.classList.contains(this.activeHighlightClassName)) {
                target.classList.add(this.activeHighlightClassName);
                markRendererOwned(target, 'search-active');
                this.activeTargets.push(target);
            }
        }

        // R63 W-F10: For nested `<svg><use>` matches, compute the exact instance geometry along
        // the resolved hop chain and attach a transient renderer-owned SVG overlay rect (without
        // mutating shared `<defs>`) so each counted occurrence is visually distinct and scrollable.
        let svgUseTargetBox: { x: number; y: number; width: number; height: number; svg: SVGSVGElement } | null = null;
        if (match.svgUseOccurrence) {
            svgUseTargetBox = resolveSvgUseOccurrenceBounds(match.element, match.svgUseOccurrence);
            if (svgUseTargetBox) {
                const SVG_NS = 'http://www.w3.org/2000/svg';
                const overlay = document.createElementNS(SVG_NS, 'rect');
                overlay.setAttribute('class', `${this.activeHighlightClassName} svg-use-search-active-rect`);
                overlay.setAttribute('x', String(svgUseTargetBox.x));
                overlay.setAttribute('y', String(svgUseTargetBox.y));
                overlay.setAttribute('width', String(svgUseTargetBox.width));
                overlay.setAttribute('height', String(svgUseTargetBox.height));
                overlay.setAttribute('rx', '2');
                overlay.setAttribute('pointer-events', 'none');
                overlay.setAttribute('fill', 'rgba(255, 193, 7, 0.35)');
                overlay.setAttribute('stroke', '#f59e0b');
                overlay.setAttribute('stroke-width', '1.5');
                overlay.setAttribute('aria-hidden', 'true');
                markRendererOwned(overlay, 'search-active');
                markRendererOwned(overlay, 'ui-control');
                svgUseTargetBox.svg.appendChild(overlay);
                this.activeSvgUseOverlayRect = overlay;
            }
        }

        if (match.resolvedFallbackRange) {
            try {
                const globalAny = globalThis as unknown as {
                    CSS?: { highlights?: Map<string, unknown> };
                    Highlight?: new (...ranges: Range[]) => unknown;
                };
                if (globalAny.CSS?.highlights && typeof globalAny.Highlight === 'function') {
                    globalAny.CSS.highlights.set('flux-search-range-active', new globalAny.Highlight(match.resolvedFallbackRange));
                    this.ownedActiveRangeHighlightActive = true;
                }
            } catch { /* ignore */ }
        }

        if (shouldScroll) {
            // Record explicit Find navigation and track programmatic scroll frames through settle
            // so late progressive blockquote collapse never hides the active Find match (W23-09, R45 F-04, R46 F-08).
            markCommittedViewportNavigation();
            recordProgrammaticFindScroll();
            const reducedMotion = typeof window.matchMedia === 'function'
                && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
            const behavior: ScrollBehavior = (reducedMotion || isReadingRenderInProgress()) ? 'auto' : 'smooth';
            let scrolledExactSvgUse = false;
            if (svgUseTargetBox && this.activeSvgUseOverlayRect) {
                const screenY = projectSvgBoxCenterToDocumentY(svgUseTargetBox);
                if (screenY !== null && typeof window.scrollTo === 'function') {
                    const targetScrollTop = Math.max(0, Math.round(screenY - (window.innerHeight || 0) / 2));
                    try {
                        window.scrollTo({ top: targetScrollTop, left: window.scrollX, behavior });
                    } catch {
                        window.scrollTo(window.scrollX, targetScrollTop);
                    }
                    scrolledExactSvgUse = true;
                } else if (typeof this.activeSvgUseOverlayRect.scrollIntoView === 'function') {
                    this.activeSvgUseOverlayRect.scrollIntoView({ behavior, block: 'center', inline: 'nearest' });
                    scrolledExactSvgUse = true;
                }
            }
            if (!scrolledExactSvgUse && typeof targets[0].scrollIntoView === 'function') {
                targets[0].scrollIntoView({
                    behavior,
                    block: 'center',
                    inline: 'nearest'
                });
            }
            if (revealCollapsed && targets[0] instanceof Element) {
                activeFindRevealListener?.(this.activeSvgUseOverlayRect ?? targets[0]);
            }
        }
    }
}

type Affine2D = [number, number, number, number, number, number];

function multiplyAffine2D(m1: Affine2D, m2: Affine2D): Affine2D {
    return [
        m1[0] * m2[0] + m1[2] * m2[1],
        m1[1] * m2[0] + m1[3] * m2[1],
        m1[0] * m2[2] + m1[2] * m2[3],
        m1[1] * m2[2] + m1[3] * m2[3],
        m1[0] * m2[4] + m1[2] * m2[5] + m1[4],
        m1[1] * m2[4] + m1[3] * m2[5] + m1[5],
    ];
}

function parseSvgTransformToAffine(raw: string | null): Affine2D {
    let cur: Affine2D = [1, 0, 0, 1, 0, 0];
    if (!raw) return cur;
    const fnRe = /([a-zA-Z]+)\s*\(([^)]*)\)/g;
    let m: RegExpExecArray | null;
    while ((m = fnRe.exec(raw)) !== null) {
        const name = m[1].toLowerCase();
        const nums = (m[2].match(/[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?/gi) || []).map(Number);
        if (nums.some(n => !Number.isFinite(n))) continue;
        let step: Affine2D | null = null;
        if (name === 'translate' && nums.length >= 1) {
            step = [1, 0, 0, 1, nums[0], nums[1] ?? 0];
        } else if (name === 'scale' && nums.length >= 1) {
            step = [nums[0], 0, 0, nums[1] ?? nums[0], 0, 0];
        } else if (name === 'matrix' && nums.length >= 6) {
            step = [nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]];
        } else if (name === 'rotate' && nums.length >= 1) {
            const rad = (nums[0] * Math.PI) / 180;
            const cos = Math.cos(rad);
            const sin = Math.sin(rad);
            if (nums.length >= 3) {
                const cx = nums[1], cy = nums[2];
                step = multiplyAffine2D(
                    multiplyAffine2D([1, 0, 0, 1, cx, cy], [cos, sin, -sin, cos, 0, 0]),
                    [1, 0, 0, 1, -cx, -cy]
                );
            } else {
                step = [cos, sin, -sin, cos, 0, 0];
            }
        }
        if (step) cur = multiplyAffine2D(cur, step);
    }
    return cur;
}

function parseSvgNumericAttr(el: Element, attr: string): number {
    const raw = el.getAttribute(attr);
    if (!raw) return 0;
    const m = /^\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)/i.exec(raw);
    const v = m ? Number(m[1]) : 0;
    return Number.isFinite(v) ? v : 0;
}

function resolveSvgUseOccurrenceBounds(
    outerUse: Element,
    occurrence: SvgUseOccurrence
): { x: number; y: number; width: number; height: number; svg: SVGSVGElement } | null {
    const svg = outerUse.closest('svg') as SVGSVGElement | null;
    if (!svg) return null;
    // Start with ancestor transforms from outer `<svg>` down to `outerUse`'s parent.
    const outerAncestors: Element[] = [];
    for (let p: Element | null = outerUse.parentElement; p && p !== svg; p = p.parentElement) {
        outerAncestors.push(p);
    }
    outerAncestors.reverse();
    let matrix: Affine2D = [1, 0, 0, 1, 0, 0];
    for (const anc of outerAncestors) {
        matrix = multiplyAffine2D(matrix, parseSvgTransformToAffine(anc.getAttribute('transform')));
    }
    for (const hop of occurrence.hops) {
        matrix = multiplyAffine2D(matrix, parseSvgTransformToAffine(hop.getAttribute('transform')));
        if (hop.localName.toLowerCase() === 'use') {
            const ux = parseSvgNumericAttr(hop, 'x');
            const uy = parseSvgNumericAttr(hop, 'y');
            if (ux !== 0 || uy !== 0) {
                matrix = multiplyAffine2D(matrix, [1, 0, 0, 1, ux, uy]);
            }
        }
    }
    const textEl = occurrence.textEl;
    matrix = multiplyAffine2D(matrix, parseSvgTransformToAffine(textEl.getAttribute('transform')));

    let bx = parseSvgNumericAttr(textEl, 'x');
    let by = parseSvgNumericAttr(textEl, 'y');
    let bw = 0;
    let bh = 0;
    try {
        const bboxFn = (textEl as unknown as { getBBox?: () => { x: number; y: number; width: number; height: number } }).getBBox;
        if (typeof bboxFn === 'function') {
            const b = bboxFn.call(textEl);
            if (b && Number.isFinite(b.width) && Number.isFinite(b.height) && (b.width > 0 || b.height > 0)) {
                bx = b.x;
                by = b.y;
                bw = b.width;
                bh = b.height;
            }
        }
    } catch { /* ignore */ }
    if (bw <= 0 || bh <= 0) {
        const fs = parseSvgNumericAttr(textEl, 'font-size') || 16;
        const textLen = Math.max(1, (textEl.textContent || '').trim().length);
        bw = Math.max(24, Math.round(textLen * fs * 0.6));
        bh = Math.max(14, Math.round(fs * 1.2));
        // SVG `<text y="...">` places the baseline at y; place highlight box above baseline.
        by = by - Math.round(bh * 0.8);
    }

    const corners: Array<[number, number]> = [
        [bx, by],
        [bx + bw, by],
        [bx, by + bh],
        [bx + bw, by + bh],
    ];
    let minX = Number.POSITIVE_INFINITY;
    let minY = Number.POSITIVE_INFINITY;
    let maxX = Number.NEGATIVE_INFINITY;
    let maxY = Number.NEGATIVE_INFINITY;
    for (const [cx, cy] of corners) {
        const tx = matrix[0] * cx + matrix[2] * cy + matrix[4];
        const ty = matrix[1] * cx + matrix[3] * cy + matrix[5];
        if (tx < minX) minX = tx;
        if (ty < minY) minY = ty;
        if (tx > maxX) maxX = tx;
        if (ty > maxY) maxY = ty;
    }
    if (!Number.isFinite(minX) || !Number.isFinite(minY)) return null;
    return {
        x: minX,
        y: minY,
        width: Math.max(4, maxX - minX),
        height: Math.max(4, maxY - minY),
        svg,
    };
}

function projectSvgBoxCenterToDocumentY(
    box: { x: number; y: number; width: number; height: number; svg: SVGSVGElement }
): number | null {
    const svgRect = box.svg.getBoundingClientRect();
    if (!Number.isFinite(svgRect.top) || svgRect.height <= 0) return null;
    const vbRaw = box.svg.getAttribute('viewBox');
    let vbY = 0;
    let vbH = parseSvgNumericAttr(box.svg, 'height') || svgRect.height;
    if (vbRaw) {
        const parts = (vbRaw.match(/[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?/gi) || []).map(Number);
        if (parts.length === 4 && parts.every(Number.isFinite) && parts[3] > 0) {
            vbY = parts[1];
            vbH = parts[3];
        }
    }
    if (!Number.isFinite(vbH) || vbH <= 0) return null;
    const centerSvgY = box.y + box.height / 2;
    const scaleY = svgRect.height / vbH;
    return svgRect.top + window.scrollY + (centerSvgY - vbY) * scaleY;
}

const RENDERER_OR_OPAQUE_BREAK_SELECTOR = 'mjx-assistive-mml';

function isNonRenderedSubtree(el: Element): boolean {
    if (
        isRendererOwned(el, 'ui-control')
        || isRendererOwned(el, 'blockquote-placeholder')
        || (el.classList.contains('flux-math-source') && originalMathSource(el) !== undefined)
        || (el.classList.contains('source-diff-gutter') && !!el.closest('.source-mode'))
        || el.matches(RENDERER_OR_OPAQUE_BREAK_SELECTOR)
    ) {
        return false;
    }
    const isCollapsedQuote = isRendererCollapsedQuote(el)
        || (el.matches('blockquote, .markdown-alert')
            && !!el.previousElementSibling?.classList.contains('blockquote-placeholder')
            && isRendererOwned(el.previousElementSibling, 'blockquote-placeholder'));
    if (isCollapsedQuote) return false;
    if ((el as HTMLElement).hidden || el.hasAttribute('hidden')) return true;
    const inlineDisplay = (el as HTMLElement).style?.display?.trim().toLowerCase() || '';
    if (inlineDisplay === 'none') return true;
    if (typeof getComputedStyle === 'function') {
        const computedDisplay = getComputedStyle(el).display?.trim().toLowerCase() || '';
        if (computedDisplay === 'none') return true;
    }
    return false;
}

function nextNodeAfterSubtree(walker: TreeWalker, el: Element, stopAt: Element): Node | null {
    let cursor: Node | null = el;
    while (cursor && cursor !== stopAt) {
        if (cursor.nextSibling) {
            walker.currentNode = cursor.nextSibling;
            return walker.currentNode;
        }
        cursor = cursor.parentNode;
    }
    return null;
}

function hasLineBreakBetween(a: Node, b: Node, stopAt: Element, _root?: HTMLElement): boolean {
    const walker = document.createTreeWalker(stopAt, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    walker.currentNode = a;
    let cur = walker.nextNode();
    while (cur && cur !== b) {
        if (cur instanceof Element) {
            // Treat renderer-owned removed-char spans inside a source line as zero-length gaps
            // so current-source text split by a deletion (e.g. `cat<del>X</del>alog`) still matches `catalog` (W8-11).
            if (cur.classList.contains('diff-char-removed') && isRendererOwned(cur, 'diff-marker')) {
                cur = nextNodeAfterSubtree(walker, cur, stopAt);
                continue;
            }
            // Skip entire non-rendered `[hidden]` / `display:none` subtrees (including nested `<br>`)
            // as zero-width gaps so `co<span hidden>note</span>de` matches `code` consistently with
            // `display:none` while preserving breaks on visible structural elements and renderer chrome (W24-17).
            if (!cur.contains(b) && isNonRenderedSubtree(cur)) {
                cur = nextNodeAfterSubtree(walker, cur, stopAt);
                continue;
            }
            // W33-06: Crossing a visible registered math source (e.g. raw inline `$x$` when
            // KaTeX is disabled) must end the prose run so `alpha $x$ beta` never matches `alpha beta`.
            if (cur.classList.contains('flux-math-source') && originalMathSource(cur) !== undefined) {
                if (!isHiddenNode(cur, _root ?? (stopAt as HTMLElement))) {
                    return true;
                }
                cur = nextNodeAfterSubtree(walker, cur, stopAt);
                continue;
            }
            if (
                cur.tagName === 'BR'
                || cur.tagName === 'HR'
                || cur.matches(SKIP_ANCESTOR_SELECTOR)
                || isRendererOwned(cur, 'ui-control')
                || isRendererOwned(cur, 'diagnostic-notice')
                || !isInlineSearchElement(cur)
            ) {
                return true;
            }
        }
        cur = walker.nextNode();
    }
    return false;
}
