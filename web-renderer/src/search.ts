import { originalMathSource } from './math-source-store';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { expandCollapsedQuote, isRendererCollapsedQuote, revealCollapsedAncestors } from './blockquote-collapse';
import { shellElementById } from './reading-controls';
import { markCommittedViewportNavigation } from './reading-state';
import { captureRootSelectionRestore } from './selection-preserve';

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

export interface SearchMatch {
    mathematical?: boolean;
    svgText?: boolean;
    element: Element;
    elements?: Element[];
    textNode: Text;
    startOffset: number;
    endOffset: number;
    spans?: Array<{ textNode: Text; startOffset: number; endOffset: number }>;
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

    if (isCJKChar(firstChar) || isCJKChar(lastChar)) {
        const cache = getCache();
        if (cache) {
            if (cache.starts.has(start) && cache.ends.has(end)) return true;
            // Fallback for multi-character Han phrases split into smaller dictionary words.
            const prev = charBefore(text, start);
            const next = charAt(text, end);
            return !isWordChar(prev) && !isWordChar(next);
        }
    }

    const prev = charBefore(text, start);
    const next = charAt(text, end);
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
        if ((cur as HTMLElement).hidden) {
            displayHidden = true;
            break;
        }
        const isCollapsedQuote = isRendererCollapsedQuote(cur)
            || (cur.matches('blockquote, .markdown-alert')
                && !!cur.previousElementSibling?.classList.contains('blockquote-placeholder')
                && isRendererOwned(cur.previousElementSibling, 'blockquote-placeholder'));
        const inlineDisplay = (cur as HTMLElement).style?.display;
        if (inlineDisplay === 'none') {
            if (!isCollapsedQuote) {
                displayHidden = true;
                break;
            }
        } else if (!isCollapsedQuote) {
            const computed = typeof getComputedStyle === 'function' ? getComputedStyle(cur) : null;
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
        const inlineVis = (visCur as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
        const computed = typeof getComputedStyle === 'function' ? getComputedStyle(visCur) : null;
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

export class SearchEngine {
    private matches: SearchMatch[] = [];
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
    private ownedClassTargets = new Set<Element>();
    private activeTargets: Element[] = [];
    private materializedStart = -1;
    private materializedEnd = -1;

    constructor() {}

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
            this.matches = this.findMatches(contentDiv, query, options);

            if (this.matches.length > 0) {
                const desired = searchOpts?.preserveIndex !== undefined && searchOpts.preserveIndex >= 0
                    ? Math.min(searchOpts.preserveIndex, this.matches.length - 1)
                    : 0;
                this.currentIndex = desired;
                this.materializeWindowAround(desired);
                this.setActiveMatch(desired, searchOpts?.scroll !== false, searchOpts?.revealCollapsed !== false);
            }

            return this.matches.length;
        } catch (error) {
            if (error instanceof SyntaxError && options.useRegex) {
                return -1;
            }
            throw error;
        }
    }

    public next(): void {
        if (this.matches.length === 0) return;

        this.currentIndex = (this.currentIndex + 1) % this.matches.length;
        this.ensureActiveMatchMaterialized();
        this.setActiveMatch(this.currentIndex);
    }

    public previous(): void {
        if (this.matches.length === 0) return;

        this.currentIndex = (this.currentIndex - 1 + this.matches.length) % this.matches.length;
        this.ensureActiveMatchMaterialized();
        this.setActiveMatch(this.currentIndex);
    }

    private clearHighlightNodes(): void {
        const preview = this.ownedSpans.size > 0 ? shellElementById('markdown-preview') : null;
        // Preserve any live directional selection inside `#markdown-preview` when unwrapping
        // Find spans and normalizing text nodes (W22-23).
        const restoreSelection = preview ? captureRootSelectionRestore(preview) : null;
        for (const el of this.activeTargets) {
            el.classList.remove(this.activeHighlightClassName);
            unmarkRendererOwned(el, 'search-active');
        }
        this.activeTargets = [];
        for (const el of this.ownedClassTargets) {
            el.classList.remove('math-search-highlight', 'svg-search-highlight', this.activeHighlightClassName);
            unmarkRendererOwned(el, 'math-search-highlight');
            unmarkRendererOwned(el, 'svg-search-highlight');
            unmarkRendererOwned(el, 'search-active');
        }
        this.ownedClassTargets.clear();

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
        this.materializedStart = -1;
        this.materializedEnd = -1;
    }

    private materializeWindowAround(centerIndex: number): void {
        const total = this.matches.length;
        if (total === 0) return;
        const limit = SearchEngine.MAX_MATERIALIZED_HIGHLIGHTS;
        let winStart = 0;
        let winEnd = total;
        if (total > limit) {
            const half = Math.floor(limit / 2);
            winStart = Math.max(0, Math.min(centerIndex - half, total - limit));
            winEnd = Math.min(total, winStart + limit);
        }
        this.materializedStart = winStart;
        this.materializedEnd = winEnd;
        this.highlightMatches(winStart, winEnd);
    }

    private ensureActiveMatchMaterialized(): void {
        if (this.currentIndex >= this.materializedStart && this.currentIndex < this.materializedEnd) {
            return;
        }
        const contentDiv = shellElementById('markdown-preview');
        if (!contentDiv || !this.searchQuery) return;
        this.clearHighlightNodes();
        this.matches = this.findMatches(contentDiv, this.searchQuery, this.options);
        if (this.matches.length === 0) {
            this.currentIndex = -1;
            return;
        }
        this.currentIndex = Math.max(0, Math.min(this.currentIndex, this.matches.length - 1));
        this.materializeWindowAround(this.currentIndex);
    }

    public clear(): void {
        this.clearHighlightNodes();
        this.matches = [];
        this.currentIndex = -1;
        this.searchQuery = '';
    }

    public getCurrentIndex(): number {
        return this.matches.length > 0 ? this.currentIndex + 1 : 0;
    }

    public getMatchCount(): number {
        return this.matches.length;
    }

    private findMatches(root: HTMLElement, query: string, options: SearchOptions): SearchMatch[] {
        const matches: SearchMatch[] = [];
        const regex = this.buildRegex(query, options);
        // Honor whole-word boundary checks on nonempty regex matches as well as literal searches (W15-21).
        const enforceWholeWord = options.wholeWord;
        const isSourceMode = root.classList.contains('source-mode');
        const normalizeProseWhitespace = !options.useRegex && !isSourceMode;
        const visibilityCache = new Map<Element, boolean>();

        const walker = document.createTreeWalker(
            root,
            NodeFilter.SHOW_TEXT,
            {
                acceptNode: (node) => {
                    const parent = node.parentElement;
                    if (!parent || parent.closest(SKIP_ANCESTOR_SELECTOR) || hasSkippedRendererOrDiffAncestor(parent, root)) return NodeFilter.FILTER_REJECT;

                    const tagName = parent.tagName.toLowerCase();
                    if (['script', 'style', 'noscript', 'defs', 'title', 'desc'].includes(tagName)) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (isInsideNonRenderedSVG(parent, root)) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (!node.textContent || node.textContent.length === 0) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (isRendererOwned(parent, 'search-highlight')) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (isHiddenNode(parent, root, visibilityCache)) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    return NodeFilter.FILTER_ACCEPT;
                }
            }
        );

        // Group contiguous HTML text nodes per block host so inline markup (`**test**ing`)
        // shares word boundaries and supports cross-element matches.
        let matchIndex = 0;
        let runHost: Element | null = null;
        let runSegments: TextSegment[] = [];
        let runText = '';

        const flushHTMLRun = () => {
            const isSourceLineRun = isSourceMode && !!runHost?.classList.contains('source-diff-line');
            const isPreRun = runSegments.some(seg => elementWhitespaceMode(seg.textNode.parentElement, root) !== 'collapse');
            // Preserve nonempty whitespace runs inside source rows and preformatted content (W17-13)
            // while still ignoring synthetic empty-line `\n` height spacers and inter-block HTML whitespace.
            const isSyntheticEmptySourceRow = isSourceLineRun && (runText === '\n' || runText === '\r\n');
            const hasSearchableContent = runText.length > 0
                && !isSyntheticEmptySourceRow
                && (runText.trim().length > 0 || isSourceLineRun || isPreRun);
            if (!runSegments.length || !hasSearchableContent) {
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
            const matchedRanges: MatchRange[] = [];
            let match: RegExpExecArray | null = regex.exec(searchText);
            while (match) {
                const startOffset = match.index;
                const endOffset = match.index + match[0].length;
                if (endOffset > startOffset) {
                    if (!enforceWholeWord || matchesWholeWordBoundary(searchText, startOffset, endOffset, getCache)) {
                        const mappedStart = normRawStart ? normRawStart[startOffset] : startOffset;
                        const mappedEnd = normRawEnd ? normRawEnd[endOffset - 1] : endOffset;
                        matchedRanges.push({ startOffset: mappedStart, endOffset: mappedEnd });
                    } else {
                        advanceAfterRejectedWholeWord(regex, searchText, startOffset);
                    }
                } else if (match.index === regex.lastIndex) {
                    advanceZeroLengthRegexIndex(regex, searchText);
                }
                match = regex.exec(searchText);
            }
            for (const spans of mapMatchesToSegments(runSegments, matchedRanges)) {
                matches.push({
                    svgText: false,
                    element: spans[0].textNode.parentElement!,
                    textNode: spans[0].textNode,
                    startOffset: spans[0].startOffset,
                    endOffset: spans[0].endOffset,
                    spans,
                    index: matchIndex++,
                });
            }

            runHost = null;
            runSegments = [];
            runText = '';
        };

        let svgRunOwner: Element | null = null;
        let svgRunSegments: TextSegment[] = [];
        let svgRunText = '';

        const hasSVGPositioningBreak = (prevNode: Text, nextNode: Text, owner: Element): boolean => {
            // Two text nodes inside the same SVG <text> belong to different visual words/lines when
            // `nextNode` enters a <tspan> carrying explicit `x`, `y`, or non-zero `dx`/`dy` positioning.
            let cur: Element | null = nextNode.parentElement;
            while (cur && cur !== owner) {
                if (cur.localName.toLowerCase() === 'tspan' && !cur.contains(prevNode)) {
                    const x = cur.getAttribute('x');
                    const y = cur.getAttribute('y');
                    const dx = cur.getAttribute('dx');
                    const dy = cur.getAttribute('dy');
                    if ((x !== null && x.trim() !== '') || (y !== null && y.trim() !== '')) return true;
                    if (dx !== null && dx.trim() !== '' && !/^0+(?:\.0+)?[a-z%]*$/i.test(dx.trim())) return true;
                    if (dy !== null && dy.trim() !== '' && !/^0+(?:\.0+)?[a-z%]*$/i.test(dy.trim())) return true;
                }
                cur = cur.parentElement;
            }
            return false;
        };

        const flushSVGRun = () => {
            if (!svgRunOwner || svgRunSegments.length === 0) {
                svgRunOwner = null;
                svgRunSegments = [];
                svgRunText = '';
                return;
            }
            if (svgRunText.trim() !== '') {
                const owner = svgRunOwner;
                const searchText = svgRunText;
                let svgCjkCache: CJKBoundaryCache | null | undefined;
                const getSvgCache = () => {
                    if (svgCjkCache === undefined) svgCjkCache = buildCJKBoundaryCache(searchText);
                    return svgCjkCache;
                };
                const matchedRanges: Array<{ startOffset: number; endOffset: number }> = [];
                regex.lastIndex = 0;
                let match: RegExpExecArray | null = regex.exec(searchText);
                while (match) {
                    const startOffset = match.index;
                    const endOffset = match.index + match[0].length;
                    if (endOffset > startOffset) {
                        if (!enforceWholeWord || matchesWholeWordBoundary(searchText, startOffset, endOffset, getSvgCache)) {
                            matchedRanges.push({ startOffset, endOffset });
                        } else {
                            advanceAfterRejectedWholeWord(regex, searchText, startOffset);
                        }
                    } else if (match.index === regex.lastIndex) {
                        advanceZeroLengthRegexIndex(regex, searchText);
                    }
                    match = regex.exec(searchText);
                }
                for (const spans of mapMatchesToSegments(svgRunSegments, matchedRanges)) {
                    matches.push({
                        svgText: true,
                        element: owner,
                        textNode: spans[0].textNode,
                        startOffset: spans[0].startOffset,
                        endOffset: spans[0].endOffset,
                        spans,
                        index: matchIndex++,
                    });
                }
            }
            svgRunOwner = null;
            svgRunSegments = [];
            svgRunText = '';
        };

        const closestForeignObject = (el: Element): Element | null => {
            let cur: Element | null = el;
            while (cur && cur !== root) {
                if (cur.localName.toLowerCase() === 'foreignobject') return cur;
                cur = cur.parentElement;
            }
            return null;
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
            const inForeignObjectHtml = parent.namespaceURI !== 'http://www.w3.org/2000/svg' && !!closestForeignObject(parent);
            const isSVG = !inForeignObjectHtml && (parent.namespaceURI === 'http://www.w3.org/2000/svg' || !!parent.closest('svg'));

            if (isSVG) {
                flushHTMLRun();
                const svgTextOwner = parent.closest('text') || parent;
                if (svgRunOwner !== svgTextOwner) {
                    flushSVGRun();
                    svgRunOwner = svgTextOwner;
                } else if (svgRunSegments.length > 0) {
                    const prevNode = svgRunSegments[svgRunSegments.length - 1].textNode;
                    if (hasSVGPositioningBreak(prevNode, textNode, svgTextOwner)) {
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
            matches.push({
                element, mathematical: true, textNode: document.createTextNode(source), startOffset: 0,
                endOffset: source.length, index: 0
            });
        });

        matches.sort((a, b) => {
            const left: Node = a.mathematical ? a.element : a.textNode;
            const right: Node = b.mathematical ? b.element : b.textNode;
            if (left === right) return a.startOffset - b.startOffset;
            return left.compareDocumentPosition(right) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
        });
        matches.forEach((match, index) => { match.index = index; });
        return matches;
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
     * Groups match slices by Text node and builds ONE fragment per Text node so multiple
     * occurrences (and matches spanning inline markup) each receive connected highlight spans.
     */
    private highlightMatches(rangeStart = 0, rangeEnd = this.matches.length): void {
        interface SliceRef {
            match: SearchMatch;
            startOffset: number;
            endOffset: number;
            isPrimary: boolean;
        }
        const byTextNode = new Map<Text, SliceRef[]>();

        for (let mIdx = rangeStart; mIdx < rangeEnd; mIdx++) {
            const match = this.matches[mIdx];
            if (match.mathematical) {
                match.element.classList.add('math-search-highlight');
                markRendererOwned(match.element, 'math-search-highlight');
                this.ownedClassTargets.add(match.element);
                continue;
            }
            if (match.svgText) {
                // Never insert HTML <span> inside SVG <text> (causes SVG labels to disappear).
                match.element.classList.add('svg-search-highlight');
                markRendererOwned(match.element, 'svg-search-highlight');
                this.ownedClassTargets.add(match.element);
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
        for (const [textNode, nodeSlices] of byTextNode) {
            const parent = textNode.parentNode;
            if (!parent) continue;
            const text = textNode.textContent || '';
            nodeSlices.sort((a, b) => a.startOffset - b.startOffset);

            const fragment = document.createDocumentFragment();
            let cursor = 0;

            for (const slice of nodeSlices) {
                const start = Math.max(cursor, slice.startOffset);
                const end = Math.max(start, slice.endOffset);
                if (start > cursor) {
                    fragment.appendChild(document.createTextNode(text.slice(cursor, start)));
                }
                const span = document.createElement('span');
                span.className = this.highlightClassName;
                span.textContent = text.slice(start, end);
                span.dataset.matchIndex = slice.match.index.toString();
                markRendererOwned(span, 'search-highlight');
                this.ownedSpans.add(span);
                fragment.appendChild(span);

                if (slice.isPrimary) {
                    slice.match.textNode = (span.firstChild as Text) || textNode;
                    slice.match.element = span;
                }
                slice.match.elements?.push(span);
                cursor = end;
            }

            if (cursor < text.length) {
                fragment.appendChild(document.createTextNode(text.slice(cursor)));
            }

            parent.replaceChild(fragment, textNode);
        }
        if (restoreSelection) {
            restoreSelection();
        }
    }

    private revealIfCollapsed(target: Element): void {
        revealCollapsedAncestors(target, { focus: false });
    }

    private setActiveMatch(index: number, shouldScroll = true, revealCollapsed = true): void {
        if (index < 0 || index >= this.matches.length) return;

        for (const el of this.activeTargets) {
            el.classList.remove(this.activeHighlightClassName);
            unmarkRendererOwned(el, 'search-active');
        }
        this.activeTargets = [];

        const match = this.matches[index];
        const targets = match.elements && match.elements.length > 0 ? match.elements : [match.element];
        if (revealCollapsed) {
            this.revealIfCollapsed(targets[0]);
        }
        for (const target of targets) {
            target.classList.add(this.activeHighlightClassName);
            markRendererOwned(target, 'search-active');
            this.activeTargets.push(target);
        }

        if (shouldScroll) {
            if (typeof targets[0].scrollIntoView === 'function') {
                const reducedMotion = typeof window.matchMedia === 'function'
                    && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
                targets[0].scrollIntoView({
                    behavior: reducedMotion ? 'auto' : 'smooth',
                    block: 'center',
                    inline: 'nearest'
                });
            }
            // Record explicit Find navigation so a late diagram completion does not snap back (W23-09).
            markCommittedViewportNavigation();
        }
    }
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
