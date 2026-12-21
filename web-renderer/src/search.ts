import { originalMathSource } from './math-source-store';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';

/**
 * Search engine for finding and highlighting text in the rendered markdown content.
 * - Groups multiple matches per Text node so every match gets its own connected highlight span.
 * - Highlights SVG `<text>` elements in-place without inserting invalid HTML `<span>` inside SVG.
 * - Excludes hidden/deleted/gutter/toolbar chrome and reveals collapsed blockquotes on navigation.
 * - Supports Unicode-aware whole-word matching across Latin, Arabic, CJK, and accented scripts.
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
    textNode: Text;
    startOffset: number;
    endOffset: number;
    index: number; // Global match index
}

const SKIP_ANCESTOR_SELECTOR = [
    '.diagram-tools',
    '.mermaid-tools',
    '.block-copy-tools',
    '.selection-copy-tools',
    '.flux-math-source',
    'mjx-assistive-mml',
    '.error-feedback-controls',
    '.source-diff-gutter',
    '.source-diff-line.diff-exiting',
    '.diff-char-removed',
    '.blockquote-placeholder',
    '.render-diff-deleted-marker',
    '[hidden]',
].join(', ');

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

/**
 * Unicode-aware whole-word boundary check supporting Arabic, accented Latin, Cyrillic,
 * and CJK (via Intl.Segmenter when available, with a Unicode property fallback).
 */
function matchesWholeWordBoundary(text: string, start: number, end: number): boolean {
    if (start >= end) return false;
    const matchText = text.slice(start, end);
    const firstChar = charAt(matchText, 0);
    const lastChar = charBefore(matchText, matchText.length);

    // If Intl.Segmenter is available and the match contains CJK/script without spaces, use word segments.
    const IntlWithSegmenter = Intl as typeof Intl & {
        Segmenter?: new (locale?: string, options?: { granularity: 'word' }) => {
            segment(input: string): Iterable<{ index: number; segment: string; isWordLike?: boolean }>;
        };
    };
    if (IntlWithSegmenter.Segmenter && (isCJKChar(firstChar) || isCJKChar(lastChar))) {
        try {
            const segmenter = new IntlWithSegmenter.Segmenter(undefined, { granularity: 'word' });
            let startAligned = false;
            let endAligned = false;
            for (const seg of segmenter.segment(text)) {
                const segStart = seg.index;
                const segEnd = seg.index + seg.segment.length;
                if (segStart === start) startAligned = true;
                if (segEnd === end) endAligned = true;
                if (segStart > end) break;
            }
            if (startAligned && endAligned) return true;
            // Fallback for multi-character Han phrases split into smaller dictionary words.
            const prev = charBefore(text, start);
            const next = charAt(text, end);
            return !isWordChar(prev) && !isWordChar(next);
        } catch {
            // Fall through to Unicode property boundary check.
        }
    }

    const prev = charBefore(text, start);
    const next = charAt(text, end);
    const leftBounded = !isWordChar(firstChar) || !isWordChar(prev);
    const rightBounded = !isWordChar(lastChar) || !isWordChar(next);
    return leftBounded && rightBounded;
}

function isHiddenNode(element: Element, root: HTMLElement): boolean {
    let cur: Element | null = element;
    while (cur && cur !== root) {
        if ((cur as HTMLElement).hidden) return true;
        const inlineDisplay = (cur as HTMLElement).style?.display;
        if (inlineDisplay === 'none') {
            // Allow searching inside collapsed blockquotes (which have a preceding placeholder)
            // so we can reveal them on navigation; skip genuinely hidden non-collapsible elements.
            const isCollapsedQuote = cur.matches('blockquote, .markdown-alert')
                && !!cur.previousElementSibling?.classList.contains('blockquote-placeholder');
            if (!isCollapsedQuote) return true;
        }
        cur = cur.parentElement;
    }
    return false;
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
    private highlightClassName = 'search-highlight';
    private activeHighlightClassName = 'search-highlight-active';
    private ownedSpans = new Set<HTMLElement>();
    private ownedClassTargets = new Set<Element>();
    private activeTarget: Element | null = null;

    constructor() {}

    public search(query: string, options: SearchOptions): number {
        this.clear();

        if (!query) {
            return 0;
        }

        this.searchQuery = query;
        this.options = { ...options };

        const contentDiv = document.getElementById('markdown-preview');
        if (!contentDiv) {
            return 0;
        }

        try {
            this.matches = this.findMatches(contentDiv, query, options);
            this.highlightMatches();

            if (this.matches.length > 0) {
                this.currentIndex = 0;
                this.setActiveMatch(0);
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
        this.setActiveMatch(this.currentIndex);
    }

    public previous(): void {
        if (this.matches.length === 0) return;

        this.currentIndex = (this.currentIndex - 1 + this.matches.length) % this.matches.length;
        this.setActiveMatch(this.currentIndex);
    }

    public clear(): void {
        if (this.activeTarget) {
            this.activeTarget.classList.remove(this.activeHighlightClassName);
            unmarkRendererOwned(this.activeTarget, 'search-active');
            this.activeTarget = null;
        }
        for (const el of this.ownedClassTargets) {
            el.classList.remove('math-search-highlight', 'svg-search-highlight', this.activeHighlightClassName);
            unmarkRendererOwned(el, 'math-search-highlight');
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
        const enforceWholeWord = !options.useRegex && options.wholeWord;

        const walker = document.createTreeWalker(
            root,
            NodeFilter.SHOW_TEXT,
            {
                acceptNode: (node) => {
                    const parent = node.parentElement;
                    if (!parent || parent.closest(SKIP_ANCESTOR_SELECTOR)) return NodeFilter.FILTER_REJECT;

                    const tagName = parent.tagName.toLowerCase();
                    if (['script', 'style', 'noscript', 'defs', 'title', 'desc'].includes(tagName)) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (!node.textContent || node.textContent.trim() === '') {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (isRendererOwned(parent, 'search-highlight')) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    if (isHiddenNode(parent, root)) {
                        return NodeFilter.FILTER_REJECT;
                    }

                    return NodeFilter.FILTER_ACCEPT;
                }
            }
        );

        let matchIndex = 0;
        let node: Node | null = walker.nextNode();

        while (node) {
            const textNode = node as Text;
            const text = textNode.textContent || '';
            const parent = textNode.parentElement!;
            const isSVG = parent.namespaceURI === 'http://www.w3.org/2000/svg' || !!parent.closest('svg');
            const svgTextOwner = isSVG ? (parent.closest('text') || parent) : null;

            regex.lastIndex = 0;
            let match: RegExpExecArray | null = regex.exec(text);
            while (match) {
                const startOffset = match.index;
                const endOffset = match.index + match[0].length;
                if (!enforceWholeWord || matchesWholeWordBoundary(text, startOffset, endOffset)) {
                    matches.push({
                        svgText: isSVG,
                        element: svgTextOwner || parent,
                        textNode,
                        startOffset,
                        endOffset,
                        index: matchIndex++
                    });
                }

                if (match.index === regex.lastIndex) {
                    regex.lastIndex++;
                }

                match = regex.exec(text);
            }

            node = walker.nextNode();
        }

        root.querySelectorAll<HTMLElement>('.flux-math-source').forEach(element => {
            if (isHiddenNode(element, root)) return;
            const source = originalMathSource(element);
            if (source === undefined) return;
            regex.lastIndex = 0;
            let m: RegExpExecArray | null;
            let matched = false;
            while ((m = regex.exec(source)) !== null) {
                if (!enforceWholeWord || matchesWholeWordBoundary(source, m.index, m.index + m[0].length)) {
                    matched = true;
                    break;
                }
                if (m.index === regex.lastIndex) regex.lastIndex++;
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
        return new RegExp(escaped, options.caseSensitive ? 'g' : 'gi');
    }

    /**
     * Groups matches by Text node and builds ONE fragment per Text node so multiple
     * occurrences inside the same node each receive their own connected highlight span.
     */
    private highlightMatches(): void {
        const byTextNode = new Map<Text, SearchMatch[]>();

        for (const match of this.matches) {
            if (match.mathematical) {
                match.element.classList.add('math-search-highlight');
                markRendererOwned(match.element, 'math-search-highlight');
                this.ownedClassTargets.add(match.element);
                continue;
            }
            if (match.svgText) {
                // Never insert HTML <span> inside SVG <text> (causes SVG labels to disappear).
                match.element.classList.add('svg-search-highlight');
                markRendererOwned(match.element, 'math-search-highlight');
                this.ownedClassTargets.add(match.element);
                continue;
            }
            let list = byTextNode.get(match.textNode);
            if (!list) {
                list = [];
                byTextNode.set(match.textNode, list);
            }
            list.push(match);
        }

        for (const [textNode, nodeMatches] of byTextNode) {
            const parent = textNode.parentNode;
            if (!parent) continue;
            const text = textNode.textContent || '';
            nodeMatches.sort((a, b) => a.startOffset - b.startOffset);

            const fragment = document.createDocumentFragment();
            let cursor = 0;

            for (const match of nodeMatches) {
                const start = Math.max(cursor, match.startOffset);
                const end = Math.max(start, match.endOffset);
                if (start > cursor) {
                    fragment.appendChild(document.createTextNode(text.slice(cursor, start)));
                }
                const span = document.createElement('span');
                span.className = this.highlightClassName;
                span.textContent = text.slice(start, end);
                span.dataset.matchIndex = match.index.toString();
                markRendererOwned(span, 'search-highlight');
                this.ownedSpans.add(span);
                fragment.appendChild(span);

                match.textNode = (span.firstChild as Text) || textNode;
                match.element = span;
                cursor = end;
            }

            if (cursor < text.length) {
                fragment.appendChild(document.createTextNode(text.slice(cursor)));
            }

            parent.replaceChild(fragment, textNode);
        }
    }

    private revealIfCollapsed(target: Element): void {
        let cur: HTMLElement | null = target instanceof HTMLElement ? target : target.parentElement;
        while (cur && cur.id !== 'markdown-preview') {
            if (cur.matches('blockquote, .markdown-alert') && cur.style.display === 'none') {
                const placeholder = cur.previousElementSibling;
                if (placeholder?.classList.contains('blockquote-placeholder')) {
                    placeholder.dispatchEvent(new MouseEvent('click', { bubbles: true }));
                } else {
                    cur.style.display = '';
                }
            }
            cur = cur.parentElement;
        }
    }

    private setActiveMatch(index: number): void {
        if (index < 0 || index >= this.matches.length) return;

        if (this.activeTarget) {
            this.activeTarget.classList.remove(this.activeHighlightClassName);
            unmarkRendererOwned(this.activeTarget, 'search-active');
            this.activeTarget = null;
        }

        const match = this.matches[index];
        const target = match.element;
        this.revealIfCollapsed(target);
        target.classList.add(this.activeHighlightClassName);
        markRendererOwned(target, 'search-active');
        this.activeTarget = target;

        if (typeof target.scrollIntoView === 'function') {
            target.scrollIntoView({
                behavior: 'smooth',
                block: 'center',
                inline: 'nearest'
            });
        }
    }
}
