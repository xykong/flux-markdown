import TurndownService from 'turndown';
import { gfm } from 'turndown-plugin-gfm';
import { blockPlainText, directTableRows, preOriginalSnapshot, soleCodeChild } from './block-copy';
import { originalMathSource, originalNestedMathSource } from './math-source-store';
import { originalDiagramSource } from './diagram-source-store';
import { relativeImageSource } from './image-source';
import { isRendererOwned, ownedGitHubAlertInfo } from './renderer-owned';

export type CopyFormat = 'plain' | 'markdown';
export type DefaultCopyFormat = 'rich-text' | 'markdown' | 'plain-text';
const ignored = 'script,style,[hidden],[aria-hidden="true"]';
const editableInput = 'input,textarea,select,[contenteditable="true"]';
const converter = new TurndownService({ codeBlockStyle: 'fenced', emDelimiter: '*', bulletListMarker: '-' });
converter.use(gfm);
// R41 F-02: Escape literal text for enabled HTML (`<`, `>`), character references (`&`),
// math delimiters (`$`), and Markdown extensions (`~`, `^`, `==`, `++`) before Turndown
// concatenates generated syntax, while leaving real markup and code spans on their own paths.
const FLUX_MARKDOWN_ESCAPES: ReadonlyArray<readonly [RegExp, string]> = [
    [/\\/g, '\\\\'],
    [/\*/g, '\\*'],
    // R59 W-F14: Escape only a single leading hyphen here; multi-hyphen runs (`--verbose`, `---`)
    // are escaped once by the single-pass `/--+/g` rule below without double-escaping.
    [/^-(?!-)/gm, '\\-'],
    [/^(#{1,6})(?=[ \t]|$)/gm, '\\$1'],
    [/`/g, '\\`'],
    [/\[/g, '\\['],
    [/\]/g, '\\]'],
    [/_/g, '\\_'],
    [/^(\d{1,9})([.)])(?=[ \t]|$)/gm, '$1\\$2'],
    [/</g, '\\<'],
    [/>/g, '\\>'],
    [/&(?=[A-Za-z#]|$)/g, '\\&'],
    [/\$/g, '\\$'],
    [/~/g, '\\~'],
    [/\^/g, '\\^'],
];
// R45 F-07: Complete default markdown-it-emoji shortcut set (sorted longest-first) plus ZPCc
// boundary check matching markdown-it-emoji/lib/replace.js so copied literal emoticons never
// reactivate into emoji when pasted and re-rendered.
const EMOJI_SHORTCUT_LIST: readonly string[] = [
    ':,\'-(', '>:-(', ']:-(', ']:-)', 'o:-)', 'O:-)', '0:-)', ':-")',
    ':\'-(', ':,-(', ':\'-)', ':,-)', ':\'-D', ':,-D', ',:-(', ',:-)',
    ':,\'(', '>:(', ']:(', ']:)', 'o:)', 'O:)', '0:)', ':")',
    ':\'(', ':,(', ':\')', ':,)', ':\'D', ':,D', ',:(', ',:)',
    '</3', '<\\3', ':-/', ':-(', ':-*', 'x-)', 'X-)', ':-|',
    ':-o', ':-O', ':-@', ':-D', ':-)', ';-(', ':-P', '8-)',
    'B-)', ':-S', ':-Z', ':-$', ';-)',
    ':/', ':(', '<3', ':*', ':|', ':o', ':O', ':@', ':D', ':)', ';(', ':P', ':s', ':z', ':$', ';)',
];
const EMOJI_SHORTCUT_RE = new RegExp(
    EMOJI_SHORTCUT_LIST.map(s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|'),
    'g'
);
const EMOJI_BOUNDARY_RE = /[\s\p{P}\p{Cc}]/u;
const ENTITY_PLACEHOLDER_PREFIX = '\uE000FLUXENT';
const ENTITY_PLACEHOLDER_SUFFIX = '\uE001';

converter.escape = (text: string): string => {
    // Identify active markdown-it-emoji shortcuts on the raw literal text BEFORE backslash escapes
    // alter offsets, replacing one trigger punctuation character per match with a temporary
    // placeholder that becomes a numeric entity after `&` escaping (R45 F-07).
    const deferredEntities: string[] = [];
    let staged = text.replace(EMOJI_SHORTCUT_RE, (match, offset: number, src: string) => {
        if (offset > 0 && !EMOJI_BOUNDARY_RE.test(src[offset - 1])) return match;
        if (offset + match.length < src.length && !EMOJI_BOUNDARY_RE.test(src[offset + match.length])) return match;
        let targetIdx = match.indexOf(':');
        if (targetIdx < 0) targetIdx = match.indexOf(';');
        if (targetIdx < 0) targetIdx = match.indexOf('-');
        if (targetIdx < 0) targetIdx = match.indexOf('<');
        if (targetIdx < 0) return match;
        const entity = `&#${match.codePointAt(targetIdx)};`;
        const idx = deferredEntities.length;
        deferredEntities.push(entity);
        return `${match.slice(0, targetIdx)}${ENTITY_PLACEHOLDER_PREFIX}${idx}${ENTITY_PLACEHOLDER_SUFFIX}${match.slice(targetIdx + 1)}`;
    });

    let out = staged;
    for (const [pattern, replacement] of FLUX_MARKDOWN_ESCAPES) {
        out = out.replace(pattern, replacement);
    }
    // F-10: A line-leading `\[` is parsed by our display-math block rule (`\[...\]`).
    // Encode it as `&#91;` so pasted literal bracket text (`[check item]`) stays prose.
    out = out.replace(/^([ \t]*)\\\[/gm, '$1&#91;');
    out = out.replace(/=/g, (ch, offset: number, str: string) => {
        const prev = offset > 0 ? str[offset - 1] : '';
        const next = offset + 1 < str.length ? str[offset + 1] : '';
        return (!prev || !next || prev === '\n' || prev === '=' || next === '=') ? '\\=' : ch;
    });
    out = out.replace(/\+/g, (ch, offset: number, str: string) => {
        const prev = offset > 0 ? str[offset - 1] : '';
        const next = offset + 1 < str.length ? str[offset + 1] : '';
        return (!prev || !next || (prev === '\n' && next === ' ') || prev === '+' || next === '+' || next === '-') ? '\\+' : ch;
    });
    // R44 F-11: Protect literal prose triggers for enabled markdown-it-emoji (`:shortcode:`) and
    // markdown-it typographer (`(c)`/`(r)`/`(tm)`/`(p)`, `...`, `--`/`---`) so copied literal text
    // round-trips identically through the renderer without changing genuine emoji, code, or math.
    out = out.replace(/:(?=[A-Za-z0-9_+-]+:)/g, '\\:');
    out = out.replace(/\.{3,}/g, dots => dots.replace(/\./g, '\\.'));
    out = out.replace(/--+/g, dashes => dashes.replace(/-/g, '\\-'));
    out = out.replace(/\((c|r|tm|p)\)/gi, '&#40;$1&#41;');
    // R45 F-07: Protect straight double/single quotes in literal text from markdown-it typographer
    // smart-quote conversion (`"quoted"` -> `“quoted”`, `'quoted'` -> `‘quoted’`) via numeric entities.
    out = out.replace(/"/g, '&#34;').replace(/'/g, '&#39;');
    if (deferredEntities.length > 0) {
        out = out.replace(/\uE000FLUXENT(\d+)\uE001/g, (_m, idxStr: string) => deferredEntities[Number(idxStr)] ?? '');
    }
    return out;
};

export interface RelocatedFootnoteSpan {
    start: number;
    end: number;
    nestedInContainer?: boolean;
}

/** The text each root shows, and the file line just before its first line (non-zero for a tail window). */
const renderedSource = new WeakMap<Element, {
    text: string;
    firstLine: number;
    hasReferences: boolean;
    requireOwnedSourceRange: boolean;
    relocatedFootnoteSpans: readonly RelocatedFootnoteSpan[];
}>();
export function rememberRenderedSource(
    root: Element,
    text: string,
    firstLine: number,
    hasReferences = false,
    requireOwnedSourceRange = false,
    relocatedFootnoteSpans: readonly RelocatedFootnoteSpan[] = []
): void {
    renderedSource.set(root, { text, firstLine, hasReferences, requireOwnedSourceRange, relocatedFootnoteSpans });
}
export function clearRenderedSource(root: Element): void {
    renderedSource.delete(root);
}

/** Per-conversion token preventing authored `data-selection-*` attributes from forging serializer substitutions (R43 F-10). */
let selectionConversionSeq = 0;
let activeSelectionToken = '';
let activeTableCodePlaceholders: string[] = [];
const INTERNAL_SELECTION_ATTRS = [
    'data-selection-source',
    'data-selection-math',
    'data-selection-raw',
    'data-selection-code',
    'data-selection-partial',
    'data-selection-footnote',
    'data-selection-preserve-ol',
    'data-selection-token',
] as const;

function stripAuthoredSelectionAttrs(el: Element): void {
    for (const attr of INTERNAL_SELECTION_ATTRS) {
        el.removeAttribute(attr);
    }
}

function isOwnedSelectionNode(node: Node): node is HTMLElement {
    return node instanceof HTMLElement
        && activeSelectionToken.length > 0
        && node.getAttribute('data-selection-token') === activeSelectionToken;
}

function stampSelectionNode(el: HTMLElement, token: string): void {
    el.setAttribute('data-selection-token', token);
}

/** Construct only intersected content while retaining its ancestor semantics. */
export function selectedContent(root: HTMLElement, range: Range, format: CopyFormat): string | null {
    if (range.collapsed || !root.contains(range.startContainer) || !root.contains(range.endContainer)) return null;
    const prevSelectionToken = activeSelectionToken;
    const prevTableCodePlaceholders = activeTableCodePlaceholders;
    const token = `flux-sel-${++selectionConversionSeq}-${Math.random().toString(36).slice(2, 10)}`;
    activeSelectionToken = token;
    activeTableCodePlaceholders = [];
    try {
        return selectedContentInternal(root, range, format, token);
    } finally {
        activeSelectionToken = prevSelectionToken;
        activeTableCodePlaceholders = prevTableCodePlaceholders;
    }
}

function selectedContentInternal(root: HTMLElement, range: Range, format: CopyFormat, token: string): string | null {
    const source = root.classList.contains('source-mode');
    const rendered = !source && format === 'markdown' ? renderedSource.get(root) : undefined;
    // Match markdown-it line normalization (CRLF, bare CR, and LF) so CR-only files map per line.
    const lines = rendered?.text.split(/\r\n|\r|\n/);
    // R45 F-05: Track cloned elements whose source-line attributes came from genuine
    // renderer-owned elements without stamping `data-selection-token` on ordinary wrapper blocks.
    const ownedSourceClones = new WeakSet<Element>();
    const isIgnoredElement = (el: Element): boolean =>
        el.matches(ignored)
        || isRendererOwned(el, 'ui-control')
        || isRendererOwned(el, 'diagnostic-notice')
        || isRendererOwned(el, 'blockquote-placeholder')
        || isRendererOwned(el, 'diff-marker')
        || (source && (el.classList.contains('source-diff-gutter') || el.classList.contains('diff-char-removed')));
    const hasIgnoredAncestor = (el: Element | null): boolean => {
        let cur: Element | null = el;
        while (cur && cur !== root) {
            if (isIgnoredElement(cur)) return true;
            cur = cur.parentElement;
        }
        return false;
    };
    /**
     * Memoized per-call style/visibility lookup so large multi-block selections stay strictly O(N)
     * instead of re-evaluating `getComputedStyle` per ancestor across every text node (W23-14).
     */
    const computedStyleCache = new Map<Element, { display: string; visibility: string }>();
    const getCachedStyle = (el: Element): { display: string; visibility: string } => {
        let cached = computedStyleCache.get(el);
        if (!cached) {
            let st: CSSStyleDeclaration | null = null;
            if (typeof getComputedStyle === 'function') {
                try {
                    st = getComputedStyle(el);
                } catch {
                    st = null;
                }
            }
            cached = {
                display: st?.display?.trim().toLowerCase() || '',
                visibility: st?.visibility?.trim().toLowerCase() || '',
            };
            computedStyleCache.set(el, cached);
        }
        return cached;
    };
    const visibilityHiddenCache = new Map<Element, boolean>();
    const isVisibilityHidden = (el: Element | null): boolean => {
        if (!el || el === root) return false;
        const cached = visibilityHiddenCache.get(el);
        if (cached !== undefined) return cached;
        const inlineVis = (el as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
        let hidden: boolean;
        if (inlineVis === 'visible') {
            hidden = false;
        } else if (inlineVis === 'hidden' || inlineVis === 'collapse') {
            hidden = true;
        } else {
            const computedVis = getCachedStyle(el).visibility;
            const isSvg = el.namespaceURI === 'http://www.w3.org/2000/svg' || !!el.closest('svg');
            const attrVis = isSvg ? (el.getAttribute('visibility')?.trim().toLowerCase() || '') : '';
            if (computedVis === 'hidden' || computedVis === 'collapse') {
                hidden = true;
            } else if (isSvg && (attrVis === 'hidden' || attrVis === 'collapse') && (!computedVis || computedVis === 'visible')) {
                hidden = true;
            } else if (isSvg && attrVis === 'visible') {
                hidden = false;
            } else {
                hidden = isVisibilityHidden(el.parentElement);
            }
        }
        visibilityHiddenCache.set(el, hidden);
        return hidden;
    };
    /** All of the node's visible text is selected; a drag need not start before the node. */
    function wholly(node: Element): boolean {
        for (const leaf of node.querySelectorAll('img, br, hr')) {
            if (hasIgnoredAncestor(leaf) || getCachedStyle(leaf).display === 'none') continue;
            if (!source && isVisibilityHidden(leaf)) continue;
            const parent = leaf.parentNode!;
            const index = Array.prototype.indexOf.call(parent.childNodes, leaf);
            if (range.comparePoint(parent, index) !== 0 || range.comparePoint(parent, index + 1) !== 0) return false;
        }
        // Require visible textless inline SVGs (shapes/paths without visible text nodes) to be
        // covered by the selection range before using the raw block-source shortcut (W21-08).
        for (const svg of node.querySelectorAll('svg')) {
            if (svg.parentElement?.closest('svg')) continue;
            if (hasIgnoredAncestor(svg) || getCachedStyle(svg).display === 'none') continue;
            if (!source && isVisibilityHidden(svg)) continue;
            let hasVisibleSvgText = false;
            const svgWalker = document.createTreeWalker(svg, NodeFilter.SHOW_TEXT);
            for (let t = svgWalker.nextNode() as Text | null; t; t = svgWalker.nextNode() as Text | null) {
                if (!/\S/.test(t.data) || hasIgnoredAncestor(t.parentElement)) continue;
                if (t.parentElement && getCachedStyle(t.parentElement).display === 'none') continue;
                if (!source && isVisibilityHidden(t.parentElement)) continue;
                hasVisibleSvgText = true;
                break;
            }
            if (hasVisibleSvgText) continue;
            const parent = svg.parentNode!;
            const index = Array.prototype.indexOf.call(parent.childNodes, svg);
            if (range.comparePoint(parent, index) !== 0 || range.comparePoint(parent, index + 1) !== 0) return false;
        }
        const texts: Text[] = [];
        const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
        for (let text = walker.nextNode() as Text | null; text; text = walker.nextNode() as Text | null) {
            if (!/\S/.test(text.data) || hasIgnoredAncestor(text.parentElement)) continue;
            if (!source && isVisibilityHidden(text.parentElement)) continue;
            texts.push(text);
        }
        if (!texts.length) {
            const whole = document.createRange(); whole.selectNodeContents(node);
            return range.compareBoundaryPoints(Range.START_TO_START, whole) <= 0 && range.compareBoundaryPoints(Range.END_TO_END, whole) >= 0;
        }
        const first = texts[0], last = texts[texts.length - 1];
        return range.comparePoint(first, first.data.search(/\S/)) === 0 &&
            range.comparePoint(last, last.data.length - (last.data.match(/\s*$/)?.[0].length ?? 0)) === 0;
    }
    /**
     * Exact boundary check for `<pre>` code blocks where leading indentation and blank lines
     * are semantically meaningful (W10-08, W11-04): walks the exact same scope as `readPreText`
     * (`soleCodeChild(pre) ?? pre`), falls back to the selected-node path if any author hidden or
     * excluded text would leak through a restored snapshot, and requires every visible text node
     * (including leading whitespace and blank lines) to fall inside `range`.
     */
    const rendererChromeInPre = 'script,style';
    function hasDisplayNoneBetween(el: Element | null, boundary: Element): boolean {
        let cur: Element | null = el;
        while (cur && cur !== boundary) {
            if (getCachedStyle(cur).display === 'none') return true;
            cur = cur.parentElement;
        }
        return false;
    }
    function whollyPre(pre: Element): boolean {
        const codeRoot = soleCodeChild(pre) ?? pre;
        // Require visible atomic children (`img`, `hr`, and textless inline `svg`) inside a `<pre>`
        // block to be covered by the selection range before taking the raw block-source or snapshot
        // shortcut, so selecting only adjacent text never pulls in an unselected image (W28-09).
        for (const leaf of codeRoot.querySelectorAll('img, hr')) {
            if (leaf.closest(rendererChromeInPre)) continue;
            if (hasIgnoredAncestor(leaf) || getCachedStyle(leaf).display === 'none' || hasDisplayNoneBetween(leaf.parentElement, codeRoot)) continue;
            if (!source && isVisibilityHidden(leaf)) continue;
            const parent = leaf.parentNode!;
            const index = Array.prototype.indexOf.call(parent.childNodes, leaf);
            if (range.comparePoint(parent, index) !== 0 || range.comparePoint(parent, index + 1) !== 0) return false;
        }
        for (const svg of codeRoot.querySelectorAll('svg')) {
            if (svg.parentElement?.closest('svg')) continue;
            if (svg.closest(rendererChromeInPre)) continue;
            if (hasIgnoredAncestor(svg) || getCachedStyle(svg).display === 'none' || hasDisplayNoneBetween(svg.parentElement, codeRoot)) continue;
            if (!source && isVisibilityHidden(svg)) continue;
            let hasVisibleSvgText = false;
            const svgWalker = document.createTreeWalker(svg, NodeFilter.SHOW_TEXT);
            for (let t = svgWalker.nextNode() as Text | null; t; t = svgWalker.nextNode() as Text | null) {
                if (!/\S/.test(t.data) || hasIgnoredAncestor(t.parentElement)) continue;
                if (t.parentElement && getCachedStyle(t.parentElement).display === 'none') continue;
                if (!source && isVisibilityHidden(t.parentElement)) continue;
                hasVisibleSvgText = true;
                break;
            }
            if (hasVisibleSvgText) continue;
            const parent = svg.parentNode!;
            const index = Array.prototype.indexOf.call(parent.childNodes, svg);
            if (range.comparePoint(parent, index) !== 0 || range.comparePoint(parent, index + 1) !== 0) return false;
        }
        type PreToken = { kind: 'text'; node: Text } | { kind: 'br'; node: Element };
        const tokens: PreToken[] = [];
        const walker = document.createTreeWalker(codeRoot, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
        for (let cur = walker.nextNode(); cur; cur = walker.nextNode()) {
            if (cur.nodeType === Node.TEXT_NODE) {
                const text = cur as Text;
                if (!text.data.length) continue;
                if (text.parentElement?.closest(rendererChromeInPre)) continue;
                if (hasIgnoredAncestor(text.parentElement) || isVisibilityHidden(text.parentElement) || hasDisplayNoneBetween(text.parentElement, codeRoot)) {
                    return false;
                }
                tokens.push({ kind: 'text', node: text });
            } else if (cur instanceof Element && cur.tagName === 'BR') {
                if (cur.closest(rendererChromeInPre)) continue;
                if (hasIgnoredAncestor(cur) || isVisibilityHidden(cur) || hasDisplayNoneBetween(cur, codeRoot)) {
                    return false;
                }
                tokens.push({ kind: 'br', node: cur });
            }
        }
        if (!tokens.length) {
            const whole = document.createRange(); whole.selectNodeContents(codeRoot);
            return range.compareBoundaryPoints(Range.START_TO_START, whole) <= 0 && range.compareBoundaryPoints(Range.END_TO_END, whole) >= 0;
        }
        const first = tokens[0], last = tokens[tokens.length - 1];
        const coversFirst = first.kind === 'text'
            ? range.comparePoint(first.node, 0) === 0
            : (() => {
                const r = document.createRange();
                r.selectNode(first.node);
                return range.compareBoundaryPoints(Range.START_TO_START, r) <= 0;
            })();
        if (!coversFirst) return false;
        const coversLast = last.kind === 'text'
            ? range.comparePoint(last.node, last.node.data.length) === 0
            : (() => {
                const r = document.createRange();
                r.selectNode(last.node);
                return range.compareBoundaryPoints(Range.END_TO_END, r) >= 0;
            })();
        return coversLast;
    }
    /** Lazily indexed sibling `(start:end)` counts per parent so copying N blocks stays O(N) (W5-09). */
    const siblingRangeCounts = new WeakMap<Element, Map<string, number>>();
    function sourceRangeCountForParent(parent: Element, key: string): number {
        let counts = siblingRangeCounts.get(parent);
        if (!counts) {
            counts = new Map<string, number>();
            for (const sib of Array.from(parent.children)) {
                const s = sib.getAttribute('data-source-line');
                const e = sib.getAttribute('data-source-line-end');
                if (s !== null && e !== null) {
                    const k = `${s}:${e}`;
                    counts.set(k, (counts.get(k) ?? 0) + 1);
                }
            }
            siblingRangeCounts.set(parent, counts);
        }
        return counts.get(key) ?? 0;
    }

    // WR-08: Scope footnote copy special cases to renderer-owned plugin nodes whenever `root`
    // came from `renderMarkdownImpl`, so authored `<section class="footnotes">` / `.footnotes-sep` /
    // `.footnote-backref` markup is preserved verbatim.
    const useOwnedFootnotes = isRendererOwned(root, 'rendered-root');
    const isGeneratedFootnoteSection = (el: Element): boolean =>
        useOwnedFootnotes ? isRendererOwned(el, 'footnote-section') : el.matches('section.footnotes');
    const isGeneratedFootnoteItem = (el: Element): boolean =>
        useOwnedFootnotes ? isRendererOwned(el, 'footnote-item') : el.matches('li.footnote-item');
    const isGeneratedFootnoteRef = (el: Element): boolean =>
        useOwnedFootnotes ? isRendererOwned(el, 'footnote-ref') : el.matches('sup.footnote-ref');
    const isGeneratedFootnoteSep = (el: Element): boolean =>
        useOwnedFootnotes ? isRendererOwned(el, 'footnote-sep') : el.matches('hr.footnotes-sep');
    const isGeneratedFootnoteBackref = (el: Element): boolean =>
        useOwnedFootnotes ? isRendererOwned(el, 'footnote-backref') : el.matches('a.footnote-backref');

    // WR-09: Build per-selection lookup maps for footnote items and references in ONE lazy pass
    // instead of scanning `root.querySelectorAll(...)` for every inline footnote (O(N) vs O(N^2)).
    let footnoteIndexBuilt = false;
    const footnoteItemById = new Map<string, Element>();
    const footnoteRefsByTargetId = new Map<string, Element[]>();
    const ensureFootnoteIndex = (): void => {
        if (footnoteIndexBuilt) return;
        footnoteIndexBuilt = true;
        for (const section of Array.from(root.querySelectorAll('section.footnotes'))) {
            if (!isGeneratedFootnoteSection(section)) continue;
            for (const li of Array.from(section.querySelectorAll('li.footnote-item'))) {
                if (!isGeneratedFootnoteItem(li) || !li.id) continue;
                if (!footnoteItemById.has(li.id)) footnoteItemById.set(li.id, li);
            }
        }
        if (footnoteItemById.size === 0) return;
        for (const refSup of Array.from(root.querySelectorAll('sup.footnote-ref'))) {
            if (!isGeneratedFootnoteRef(refSup)) continue;
            const link = refSup.querySelector('a[href^="#"]');
            if (!link) continue;
            const targetId = (link.getAttribute('href') || '').slice(1);
            if (!targetId || !footnoteItemById.has(targetId)) continue;
            let list = footnoteRefsByTargetId.get(targetId);
            if (!list) {
                list = [];
                footnoteRefsByTargetId.set(targetId, list);
            }
            list.push(link);
        }
    };
    const findFootnoteItemById = (id: string): Element | null => {
        if (!id) return null;
        ensureFootnoteIndex();
        return footnoteItemById.get(id) ?? null;
    };

    function hasExternalReferenceDependency(node: Element, rawText: string): boolean {
        if (!rendered?.hasReferences || !rawText.includes('[')) return false;
        const hasRefLinkOrImg = (container: Element): boolean =>
            Array.from(container.querySelectorAll('a[href], img')).some(el => {
                if (el.tagName !== 'A') return true;
                const refSup = el.closest('sup.footnote-ref');
                return !(refSup && isGeneratedFootnoteRef(refSup)) && !isGeneratedFootnoteBackref(el);
            });
        if (hasRefLinkOrImg(node)) return true;
        // Include relocated inline-footnote bodies (`^[...]`) referenced from `node` so a
        // reference-style link inside an inline footnote does not take the raw-source shortcut
        // and lose its resolved destination (W26-06).
        for (const refSup of Array.from(node.querySelectorAll('sup.footnote-ref'))) {
            if (!isGeneratedFootnoteRef(refSup)) continue;
            const href = refSup.querySelector('a[href^="#"]')?.getAttribute('href') || '';
            const item = findFootnoteItemById(href.slice(1));
            if (item && item.getAttribute('data-footnote-inline') === 'true' && hasRefLinkOrImg(item)) {
                return true;
            }
        }
        return false;
    }

    const isInsideClosedDetailsBody = (node: Node): boolean => {
        let cur: Element | null = node.parentElement;
        while (cur && cur !== root) {
            if (cur.tagName === 'DETAILS' && !(cur as HTMLDetailsElement).open) {
                const firstSummary = cur.querySelector(':scope > summary');
                if (!firstSummary || !firstSummary.contains(node)) return true;
            }
            cur = cur.parentElement;
        }
        return false;
    };

    const hasConcealedClosedDetailsBody = (details: Element): boolean => {
        if (details.tagName !== 'DETAILS' || (details as HTMLDetailsElement).open) return false;
        const firstSummary = details.querySelector(':scope > summary');
        for (const child of Array.from(details.childNodes)) {
            if (child === firstSummary) continue;
            if (child.nodeType === Node.TEXT_NODE && !(child.textContent || '').trim()) continue;
            return true;
        }
        return false;
    };

    const isOwnedOpaqueElement = (el: Element): boolean =>
        isRendererOwned(el, 'ui-control')
        || isRendererOwned(el, 'blockquote-placeholder')
        || isRendererOwned(el, 'diff-marker')
        || isRendererOwned(el, 'ui-wrapper')
        || isRendererOwned(el, 'alert-title')
        || originalMathSource(el) !== undefined
        || originalDiagramSource(el) !== undefined
        || (source && el.classList.contains('source-diff-gutter'));
    const hasOwnedOpaqueAncestor = (el: Element, stopAt: Element): boolean => {
        let cur: Element | null = el;
        while (cur && cur !== stopAt) {
            if (isOwnedOpaqueElement(cur)) return true;
            cur = cur.parentElement;
        }
        return false;
    };
    const hiddenDescendantCache = new WeakMap<Element, boolean>();
    const hasAuthoredHiddenDescendant = (node: Element, visited?: Set<Element>): boolean => {
        const cached = hiddenDescendantCache.get(node);
        if (cached !== undefined) return cached;
        const check = (): boolean => {
            if (isVisibilityHidden(node)) return true;
            if (hasConcealedClosedDetailsBody(node)) return true;
            for (const el of Array.from(node.querySelectorAll('*'))) {
                if (hasOwnedOpaqueAncestor(el, node)) continue;
                if (
                    el.matches('[hidden],[aria-hidden="true"],script,style') ||
                    getCachedStyle(el).display === 'none' ||
                    isVisibilityHidden(el) ||
                    hasConcealedClosedDetailsBody(el)
                ) {
                    return true;
                }
                // WR-04: Also check relocated inline footnote bodies referenced by this block so
                // raw-source restoration never leaks hidden inline-footnote markup (`^[visible <span hidden>x</span>]`).
                if (el.matches('sup.footnote-ref') && isGeneratedFootnoteRef(el)) {
                    const href = el.querySelector('a[href^="#"]')?.getAttribute('href') || '';
                    const item = findFootnoteItemById(href.slice(1));
                    if (item && item.getAttribute('data-footnote-inline') === 'true') {
                        const seen = visited ?? new Set<Element>([node]);
                        if (!seen.has(item)) {
                            seen.add(item);
                            if (hasAuthoredHiddenDescendant(item, seen)) return true;
                        }
                    }
                }
            }
            return false;
        };
        const result = check();
        hiddenDescendantCache.set(node, result);
        return result;
    };

    /** Removes trailing blank separator lines without stripping significant trailing spaces/tabs from the last content line (W24-18). */
    function stripTrailingBlankLines(blockLines: readonly string[]): string {
        let lastNonBlank = blockLines.length;
        while (lastNonBlank > 0 && !blockLines[lastNonBlank - 1].trim()) {
            lastNonBlank--;
        }
        if (lastNonBlank === 0) return '';
        return blockLines.slice(0, lastNonBlank).join('\n');
    }

    // R61 W-F03 & R62 W-F12: Build sorted, merged interval indexes ONCE per selection for all
    // relocated footnote definition spans and for container-nested spans so every block and
    // footnote definition checks overlap in O(log K) without repeated linear parser-span scans.
    interface LineInterval { start: number; end: number }
    const mergeLineIntervals = (raw: readonly LineInterval[]): LineInterval[] => {
        if (raw.length === 0) return [];
        const sorted = raw.slice().sort((a, b) => a.start - b.start || a.end - b.end);
        const merged: LineInterval[] = [{ start: sorted[0].start, end: sorted[0].end }];
        for (let i = 1; i < sorted.length; i++) {
            const prev = merged[merged.length - 1];
            const cur = sorted[i];
            if (cur.start <= prev.end + 1) {
                if (cur.end > prev.end) prev.end = cur.end;
            } else {
                merged.push({ start: cur.start, end: cur.end });
            }
        }
        return merged;
    };
    const hasOverlappingLineInterval = (intervals: readonly LineInterval[], start: number, end: number): boolean => {
        let lo = 0;
        let hi = intervals.length;
        while (lo < hi) {
            const mid = (lo + hi) >>> 1;
            if (intervals[mid].end < start) lo = mid + 1;
            else hi = mid;
        }
        return lo < intervals.length && intervals[lo].start <= end;
    };
    let cachedRelocatedFootnoteIndex: { all: LineInterval[]; nested: LineInterval[] } | null = null;
    const getRelocatedFootnoteIndex = (): { all: LineInterval[]; nested: LineInterval[] } => {
        if (cachedRelocatedFootnoteIndex !== null) return cachedRelocatedFootnoteIndex;
        const allRaw: LineInterval[] = [];
        const nestedRaw: LineInterval[] = [];
        if (rendered?.relocatedFootnoteSpans.length) {
            for (const s of rendered.relocatedFootnoteSpans) {
                const startVal = s.start;
                const endVal = s.end;
                if (Number.isInteger(startVal) && Number.isInteger(endVal) && endVal >= startVal) {
                    allRaw.push({ start: startVal, end: endVal });
                    if (s.nestedInContainer === true) {
                        nestedRaw.push({ start: startVal, end: endVal });
                    }
                }
            }
        }
        ensureFootnoteIndex();
        for (const item of footnoteItemById.values()) {
            if (item.getAttribute('data-footnote-inline') === 'true') continue;
            let minStart = Number.POSITIVE_INFINITY;
            let maxEnd = 0;
            const candidates: Element[] = item.hasAttribute('data-source-line')
                ? [item]
                : Array.from(item.querySelectorAll('[data-source-line]'));
            for (const el of candidates) {
                const s = Number(el.getAttribute('data-source-line'));
                const e = Number(el.getAttribute('data-source-line-end') || s);
                if (Number.isInteger(s) && Number.isInteger(e) && s > (rendered?.firstLine ?? 0) && e >= s) {
                    if (s < minStart) minStart = s;
                    if (e > maxEnd) maxEnd = e;
                }
            }
            if (Number.isFinite(minStart) && maxEnd >= minStart) {
                allRaw.push({ start: minStart, end: maxEnd });
            }
        }
        cachedRelocatedFootnoteIndex = {
            all: mergeLineIntervals(allRaw),
            nested: mergeLineIntervals(nestedRaw),
        };
        return cachedRelocatedFootnoteIndex;
    };

    /** The source lines of a whole top-level block, which keep its exact Markdown. Memoized per call (WR-09). */
    const blockSourceCache = new WeakMap<Element, string | null>();
    function blockSource(node: Element): string | undefined {
        const cached = blockSourceCache.get(node);
        if (cached !== undefined) return cached === null ? undefined : cached;
        const compute = (): string | undefined => {
            if (!lines || !rendered || node.matches('tr,thead,tbody,tfoot,th,td')) return undefined;
            if (node.hasAttribute('data-nav-only-source-line')) return undefined;
            // R45 F-05: For rendered documents, trust only renderer-owned source-range metadata so
            // imported `data-source-line` attributes inside raw HTML can never hijack Copy as Markdown.
            if (rendered.requireOwnedSourceRange && !isRendererOwned(node, 'source-range')) return undefined;
            const start = Number(node.getAttribute('data-source-line')), end = Number(node.getAttribute('data-source-line-end'));
            if (!Number.isInteger(start) || !Number.isInteger(end) || start <= rendered.firstLine || end < start || end - rendered.firstLine > lines.length) return undefined;
            // R61 W-F03 & R62 W-F12: Bypass raw source restoration when any relocated footnote
            // definition overlaps this container's source line span (O(log K) interval query).
            if (hasOverlappingLineInterval(getRelocatedFootnoteIndex().all, start, end)) {
                return undefined;
            }
            // If multiple sibling top-level elements share the same source range (e.g. a multi-root HTML block),
            // do not attribute the entire multi-element source range to a single element.
            const parent = node.parentElement;
            if (parent && sourceRangeCountForParent(parent, `${start}:${end}`) > 1) {
                return undefined;
            }
            // Reject a block-level source shortcut whenever a descendant carries a source range outside
            // `[start, end]` (for example an unclosed opening HTML tag wrapping later Markdown blocks) (W7-06).
            for (const desc of Array.from(node.querySelectorAll('[data-source-line]'))) {
                const ds = Number(desc.getAttribute('data-source-line'));
                const de = Number(desc.getAttribute('data-source-line-end') || ds);
                if (Number.isInteger(ds) && (ds < start || (Number.isInteger(de) && de > end))) {
                    return undefined;
                }
            }
            // Bypass raw source restoration when the block contains authored hidden/ignored descendants
            // so selecting only visible text never leaks unselected hidden markup (W18-03, WR-04).
            if (hasAuthoredHiddenDescendant(node)) return undefined;
            const text = stripTrailingBlankLines(lines.slice(start - 1 - rendered.firstLine, end - rendered.firstLine));
            // Reference links and images can depend on definitions outside this block.
            // Convert the rendered selection so its destinations survive a standalone paste,
            // ignoring generated footnote reference/backref anchors which do not use link definitions (W8-03).
            if (hasExternalReferenceDependency(node, text)) return undefined;
            // For preformatted `<pre>` blocks (or blocks containing a `<pre>`), require exact
            // whitespace-aware `whollyPre` coverage so a partial indented selection never restores
            // unselected leading spaces or blank lines in Copy as Markdown (W20-15).
            const fullySelected = node.tagName === 'PRE'
                ? whollyPre(node)
                : (wholly(node) && Array.from(node.querySelectorAll('pre')).every(pre => whollyPre(pre)));
            return text && fullySelected ? text : undefined;
        };
        const value = compute();
        blockSourceCache.set(node, value ?? null);
        return value;
    }
    const emittedInlineFootnoteIds = new Set<string>();
    const recordInlineFootnotesInSubtree = (container: Element, visited = new Set<Element>()): void => {
        if (visited.has(container)) return;
        visited.add(container);
        for (const refSup of Array.from(container.querySelectorAll('sup.footnote-ref'))) {
            if (!isGeneratedFootnoteRef(refSup)) continue;
            const href = refSup.querySelector('a[href^="#"]')?.getAttribute('href') || '';
            const targetItem = findFootnoteItemById(href.slice(1));
            if (targetItem && targetItem.getAttribute('data-footnote-inline') === 'true' && targetItem.id) {
                emittedInlineFootnoteIds.add(targetItem.id);
                recordInlineFootnotesInSubtree(targetItem, visited);
            }
        }
    };
    /**
     * Converts a footnote `<li>` item to Markdown while walking ORIGINAL DOM nodes so WeakMap-backed
     * math and diagram raw sources survive before Turndown runs (W9-05, W9-06, R62 W-F03).
     */
    const convertFootnoteItemBody = (item: Element, visitedItems = new Set<Element>([item])): string => {
        const cloneItemNode = (node: Node): Node | null => {
            if (isInsideClosedDetailsBody(node)) return null;
            if (node.nodeType === Node.TEXT_NODE) {
                if (isVisibilityHidden(node.parentElement)) return null;
                return document.createTextNode(node.textContent || '');
            }
            if (!(node instanceof Element) || isIgnoredElement(node) || isGeneratedFootnoteBackref(node)) {
                return null;
            }
            if (getCachedStyle(node).display === 'none') return null;
            if (isRendererOwned(node, 'ui-wrapper')) {
                const frag = document.createDocumentFragment();
                for (const child of Array.from(node.childNodes)) {
                    const converted = cloneItemNode(child);
                    if (converted) frag.append(converted);
                }
                return frag.childNodes.length ? frag : null;
            }
            const diagram = originalDiagramSource(node);
            if (diagram) {
                if (isVisibilityHidden(node)) return null;
                const pre = document.createElement('pre'), code = document.createElement('code');
                code.className = `language-${diagram.language}`;
                code.textContent = diagram.source;
                pre.append(code);
                return pre;
            }
            const math = originalNestedMathSource(node) ?? originalMathSource(node);
            if (math !== undefined) {
                if (isVisibilityHidden(node)) return null;
                const span = document.createElement('span');
                span.textContent = math;
                span.dataset.selectionMath = math;
                stampSelectionNode(span, token);
                return span;
            }
            if (node.tagName === 'BR' || node.tagName === 'HR') {
                if (isVisibilityHidden(node)) return null;
            }
            if (node.tagName === 'IMG') {
                if (isVisibilityHidden(node)) return null;
                const src = node.getAttribute('src') || '';
                const relative = relativeImageSource(node.getAttribute('data-original-image-source'));
                const dataHeader = /^data:image\/[^,]*,/i.exec(src);
                const isOversizedDataURI = !!dataHeader && (src.length - dataHeader[0].length > 200);
                if (relative || /^local-md:/i.test(src) || isOversizedDataURI) {
                    if (!relative) return null;
                    const image = node.cloneNode(false) as Element;
                    stripAuthoredSelectionAttrs(image);
                    image.setAttribute('src', relative);
                    return image;
                }
            }
            if (node.matches('sup.footnote-ref') && isGeneratedFootnoteRef(node)) {
                if (isVisibilityHidden(node)) return null;
                const href = node.querySelector('a[href^="#"]')?.getAttribute('href') || '';
                const targetItem = findFootnoteItemById(href.slice(1));
                if (targetItem && targetItem !== item && !visitedItems.has(targetItem)) {
                    if (targetItem.getAttribute('data-footnote-inline') === 'true') {
                        const nextVisited = new Set(visitedItems);
                        nextVisited.add(targetItem);
                        const inlineMd = inlineFootnoteMarkdown(targetItem, nextVisited);
                        if (inlineMd) {
                            if (targetItem.id) emittedInlineFootnoteIds.add(targetItem.id);
                            const span = document.createElement('span');
                            span.textContent = inlineMd;
                            span.dataset.selectionRaw = inlineMd;
                            stampSelectionNode(span, token);
                            return span;
                        }
                    } else {
                        const refLabel = targetItem.getAttribute('data-footnote-label');
                        if (refLabel) {
                            const span = document.createElement('span');
                            span.textContent = `[^${refLabel}]`;
                            span.dataset.selectionRaw = `[^${refLabel}]`;
                            stampSelectionNode(span, token);
                            return span;
                        }
                    }
                }
            }
            const copy = node.cloneNode(false) as Element;
            stripAuthoredSelectionAttrs(copy);
            for (const child of Array.from(node.childNodes)) {
                const converted = cloneItemNode(child);
                if (converted) copy.append(converted);
            }
            if (isVisibilityHidden(node) && copy.childNodes.length === 0) return null;
            if (node.tagName === 'CODE' && !node.closest('pre')) {
                protectInlineCodeElement(copy, token);
            }
            return copy;
        };
        const wrapper = document.createElement('div');
        for (const child of Array.from(item.childNodes)) {
            const converted = cloneItemNode(child);
            if (converted) wrapper.append(converted);
        }
        prepareFragmentForTurndown(wrapper, token);
        return converter.turndown(wrapper).trim();
    };
    const inlineFootnoteMarkdown = (item: Element, visitedItems?: Set<Element>): string | null => {
        const body = convertFootnoteItemBody(item, visitedItems);
        return body ? `^[${body}]` : null;
    };
    const namedFootnoteMarkdown = (item: Element): string | null => {
        const label = item.getAttribute('data-footnote-label');
        if (!label) return null;
        const body = convertFootnoteItemBody(item);
        if (!body) return null;
        const bodyLines = body.split('\n');
        const indented = bodyLines.map((ln, idx) => (idx === 0 || ln === '' ? ln : `    ${ln}`)).join('\n');
        return `[^${label}]: ${indented}`;
    };
    function clone(node: Node, nested = false): Node | null {
        if (!range.intersectsNode(node)) return null;
        if (!source && isInsideClosedDetailsBody(node)) return null;
        if (node.nodeType === Node.TEXT_NODE) {
            if (!source && isVisibilityHidden(node.parentElement)) return null;
            const start = node === range.startContainer ? range.startOffset : 0;
            const end = node === range.endContainer ? range.endOffset : node.textContent?.length;
            return document.createTextNode((node.textContent || '').slice(start, end));
        }
        if (!(node instanceof Element) || isIgnoredElement(node)) return null;
        if (source && node.matches('.source-diff-line:not([data-source-line])')) return null;
        if (getCachedStyle(node).display === 'none') return null;
        if (!source && (node.tagName === 'IMG' || node.tagName === 'BR' || node.tagName === 'HR') && isVisibilityHidden(node)) {
            return null;
        }
        // Flatten renderer-owned UI wrappers (e.g. .block-copy-host around <pre> or math) so enabling
        // copy buttons never alters top-level source-line block mapping or paragraph spacing (W29).
        if (isRendererOwned(node, 'ui-wrapper')) {
            const frag = document.createDocumentFragment();
            for (const child of Array.from(node.childNodes)) {
                const selected = clone(child, nested);
                if (selected) frag.append(selected);
            }
            return frag.childNodes.length ? frag : null;
        }
        // In Markdown copy, skip markdown-it-footnote's synthetic separator/backref, avoid duplicating
        // inline footnotes (`^[...]`) already restored in the body, and capture the full multi-block
        // source range of each definition footnote (`[^id]: ...`) (W5-20, W6-19, WR-08, WR-09).
        if (!source && format === 'markdown') {
            if (isGeneratedFootnoteSep(node) || isGeneratedFootnoteBackref(node)) return null;
            if (isGeneratedFootnoteSection(node)) {
                if (lines && rendered) {
                    const items = Array.from(node.querySelectorAll('li.footnote-item'))
                        .filter(item => isGeneratedFootnoteItem(item) && range.intersectsNode(item));
                    if (items.length === 0) return null;

                    const isInlineAlreadyRestoredInBody = (item: Element): boolean => {
                        if (item.getAttribute('data-footnote-inline') !== 'true') return false;
                        if (!item.id) return false;
                        if (emittedInlineFootnoteIds.has(item.id)) return true;
                        ensureFootnoteIndex();
                        const refLinks = footnoteRefsByTargetId.get(item.id) ?? [];
                        return refLinks.some(link => {
                            if (node.contains(link)) return false;
                            // R62 W-F03: Walk all ancestors up to `root` so inline footnotes
                            // inside nested mapped elements (such as a `<tr>` inside a verbatim
                            // `<table>`) recognize their enclosing raw-restored block.
                            let cur: Element | null = link.parentElement;
                            while (cur && cur !== root) {
                                if (cur.hasAttribute('data-source-line') && range.intersectsNode(cur) && blockSource(cur) !== undefined) {
                                    return true;
                                }
                                cur = cur.parentElement;
                            }
                            return false;
                        });
                    };

                    const resolveFootnoteLineRange = (item: Element): { start: number; end: number } | null => {
                        let minStart = Number.POSITIVE_INFINITY;
                        let maxEnd = 0;
                        const candidates: Element[] = item.hasAttribute('data-source-line')
                            ? [item]
                            : Array.from(item.querySelectorAll('[data-source-line]'));
                        for (const el of candidates) {
                            const s = Number(el.getAttribute('data-source-line'));
                            const e = Number(el.getAttribute('data-source-line-end') || s);
                            if (Number.isInteger(s) && Number.isInteger(e) && s > rendered.firstLine && e >= s && e - rendered.firstLine <= lines.length) {
                                if (s < minStart) minStart = s;
                                if (e > maxEnd) maxEnd = e;
                            }
                        }
                        if (!Number.isFinite(minStart) || maxEnd < minStart) return null;
                        return { start: minStart, end: maxEnd };
                    };

                    // R62 W-F03: Resolve complete named definitions FIRST so any inline footnote
                    // nested inside a named definition (`[^a]: note ^[inline]`) is marked owned
                    // before evaluating remaining inline items, and independently complete named
                    // definitions survive even if another item in the selection is partial.
                    const seenRanges = new Set<string>();
                    const resolvedNamedByItem = new Map<Element, { start?: number; end?: number; text: string }>();
                    const restoredBlocks: Array<{ start: number; end: number; text: string }> = [];
                    const nestedRelocatedIntervals = getRelocatedFootnoteIndex().nested;

                    for (const item of items) {
                        if (item.getAttribute('data-footnote-inline') === 'true' || !wholly(item)) continue;
                        const span = resolveFootnoteLineRange(item);
                        let fnText: string | null = null;
                        if (span) {
                            const key = `${span.start}:${span.end}`;
                            if (seenRanges.has(key)) {
                                // Duplicate item for an already-captured span: treat as accounted for.
                                resolvedNamedByItem.set(item, { start: span.start, end: span.end, text: '' });
                                continue;
                            }
                            seenRanges.add(key);
                            const rawFn = stripTrailingBlankLines(lines.slice(span.start - 1 - rendered.firstLine, span.end - rendered.firstLine));
                            if (rawFn) {
                                // Apply the same hidden-descendant, pre-coverage, and external-reference
                                // eligibility checks as `blockSource` before restoring raw footnote lines (W9-05, W22-26).
                                // R61 W-F03 & R62 W-F12: Convert from DOM when the footnote definition
                                // lived inside a container using the O(log K) nested-span index.
                                const fnLabel = item.getAttribute('data-footnote-label') ?? '';
                                const escapedFnLabel = fnLabel.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                                const hasTopLevelHeader = fnLabel.length > 0
                                    ? new RegExp(`^ {0,3}\\[\\^${escapedFnLabel}\\]:`).test(rawFn)
                                    : /^ {0,3}\[\^[^\s\]]+\]:/.test(rawFn);
                                const nestedInContainer = hasOverlappingLineInterval(nestedRelocatedIntervals, span.start, span.end);
                                const preFullySelected = Array.from(item.querySelectorAll('pre')).every(pre => whollyPre(pre));
                                const mustConvertFromDom = nestedInContainer
                                    || !hasTopLevelHeader
                                    || hasAuthoredHiddenDescendant(item)
                                    || !preFullySelected
                                    || hasExternalReferenceDependency(item, rawFn);
                                fnText = mustConvertFromDom ? namedFootnoteMarkdown(item) : rawFn;
                            }
                        } else {
                            fnText = namedFootnoteMarkdown(item);
                        }
                        if (fnText) {
                            recordInlineFootnotesInSubtree(item);
                            resolvedNamedByItem.set(item, { start: span?.start, end: span?.end, text: fnText });
                            if (span) {
                                restoredBlocks.push({ start: span.start, end: span.end, text: fnText });
                            }
                        }
                    }

                    let skippedInlineCount = 0;
                    let allAccountedFor = true;
                    for (const item of items) {
                        if (resolvedNamedByItem.has(item)) continue;
                        if (isInlineAlreadyRestoredInBody(item)) {
                            skippedInlineCount++;
                            continue;
                        }
                        allAccountedFor = false;
                    }

                    const makeNamedFootnoteBlock = (text: string, start?: number, end?: number): HTMLElement => {
                        const block = document.createElement('div');
                        block.textContent = text;
                        block.dataset.selectionSource = text;
                        block.dataset.selectionFootnote = 'true';
                        ownedSourceClones.add(block);
                        stampSelectionNode(block, token);
                        if (start !== undefined && end !== undefined) {
                            block.setAttribute('data-source-line', String(start));
                            block.setAttribute('data-source-line-end', String(end));
                        }
                        return block;
                    };

                    if (allAccountedFor && resolvedNamedByItem.size === restoredBlocks.length) {
                        if (restoredBlocks.length === 0) return null;
                        restoredBlocks.sort((a, b) => a.start - b.start);
                        const frag = document.createDocumentFragment();
                        for (const fn of restoredBlocks) {
                            frag.append(makeNamedFootnoteBlock(fn.text, fn.start, fn.end));
                        }
                        return frag;
                    }
                    if (skippedInlineCount > 0 || resolvedNamedByItem.size > 0) {
                        // Mixed selection: keep independently complete named definitions intact
                        // while cloning only remaining unowned/partial items and skipping
                        // already-restored inline footnotes.
                        const frag = document.createDocumentFragment();
                        let partialList: HTMLOListElement | null = null;
                        const flushPartialList = () => {
                            if (partialList && partialList.childNodes.length > 0) {
                                frag.append(partialList);
                            }
                            partialList = null;
                        };
                        for (const item of items) {
                            const named = resolvedNamedByItem.get(item);
                            if (named) {
                                flushPartialList();
                                if (named.text) {
                                    frag.append(makeNamedFootnoteBlock(named.text, named.start, named.end));
                                }
                                continue;
                            }
                            if (isInlineAlreadyRestoredInBody(item)) continue;
                            const clonedItem = clone(item, true);
                            if (clonedItem) {
                                if (!partialList) {
                                    partialList = document.createElement('ol');
                                    partialList.className = 'footnotes-list';
                                }
                                partialList.append(clonedItem);
                            }
                        }
                        flushPartialList();
                        return frag.childNodes.length ? frag : null;
                    }
                }
            }
        }
        // When selecting an entire code block (including leading indentation & blank lines) as plain text,
        // read the pre-line-number snapshot from the original <pre> so trailing LF matches block-copy (W5-19, W10-08).
        if (!source && format === 'plain' && node.tagName === 'PRE' && whollyPre(node)) {
            const rawCode = preOriginalSnapshot(node);
            if (rawCode !== undefined) {
                const pre = document.createElement('pre');
                pre.textContent = rawCode;
                return pre;
            }
        }
        // Blocks inside a partly selected block keep its markers in their lines; they convert instead.
        const sourceBlock = !nested && node.hasAttribute('data-source-line')
            && (!rendered?.requireOwnedSourceRange || isRendererOwned(node, 'source-range'));
        const raw = sourceBlock ? blockSource(node) : undefined;
        if (raw !== undefined) {
            recordInlineFootnotesInSubtree(node);
            const block = document.createElement('div'); block.textContent = raw; block.dataset.selectionSource = raw;
            ownedSourceClones.add(block);
            stampSelectionNode(block, token);
            block.setAttribute('data-source-line', node.getAttribute('data-source-line')!);
            block.setAttribute('data-source-line-end', node.getAttribute('data-source-line-end')!);
            return block;
        }
        // WR-03 & F-07: When raw source restoration is bypassed (e.g. reference links or hidden content)
        // on a wholly selected renderer-generated GitHub alert, reconstruct `> [!TYPE]` (including
        // any visible author-supplied custom title while omitting generated default titles and icons)
        // with resolved body Markdown, quoting every body line.
        const alertInfo = (!source && format === 'markdown') ? ownedGitHubAlertInfo(node) : undefined;
        if (alertInfo && wholly(node) && Array.from(node.querySelectorAll('pre')).every(pre => whollyPre(pre))) {
            if (isVisibilityHidden(node)) return null;
            let visibleCustomTitle = '';
            const bodyContainer = document.createElement('div');
            for (const child of Array.from(node.childNodes)) {
                if (child instanceof Element && isRendererOwned(child, 'alert-title')) {
                    if (alertInfo.customTitle && !isVisibilityHidden(child) && getCachedStyle(child).display !== 'none') {
                        const titleClone = document.createElement('div');
                        for (const tChild of Array.from(child.childNodes)) {
                            if (tChild instanceof Element && tChild.namespaceURI === 'http://www.w3.org/2000/svg') continue;
                            const clonedPart = clone(tChild, true);
                            if (clonedPart) titleClone.append(clonedPart);
                        }
                        // R61 W-F15: Escape HTML-sensitive characters in the reconstructed visible
                        // alert title so literal tags (e.g. `Custom <client>`) survive re-rendering.
                        visibleCustomTitle = blockPlainText(titleClone)
                            .replace(/\s+/g, ' ')
                            .trim()
                            .replace(/&/g, '&amp;')
                            .replace(/</g, '&lt;')
                            .replace(/>/g, '&gt;');
                    }
                    continue;
                }
                const selected = clone(child, true);
                if (selected) bodyContainer.append(selected);
            }
            prepareFragmentForTurndown(bodyContainer, token);
            const bodyMd = converter.turndown(bodyContainer).trimEnd();
            const quotedLines = bodyMd
                ? bodyMd.split('\n').map(line => (line.length > 0 ? `> ${line}` : '>'))
                : [];
            const headerLine = visibleCustomTitle
                ? `> [!${alertInfo.type}] ${visibleCustomTitle}`
                : `> [!${alertInfo.type}]`;
            const alertMd = [headerLine, ...quotedLines].join('\n');
            const block = document.createElement('div');
            block.textContent = alertMd;
            block.dataset.selectionSource = alertMd;
            stampSelectionNode(block, token);
            const startAttr = node.getAttribute('data-source-line');
            const endAttr = node.getAttribute('data-source-line-end');
            if (startAttr !== null && endAttr !== null) {
                block.setAttribute('data-source-line', startAttr);
                block.setAttribute('data-source-line-end', endAttr);
            }
            return block;
        }
        // A whole rendered diagram copies as its fenced source in Markdown and as a preformatted
        // source block in plain text so complete diagrams are never dropped from plain-text copy (W16-03).
        const diagram = !source ? originalDiagramSource(node) : undefined;
        if (diagram && wholly(node)) {
            if (isVisibilityHidden(node)) return null;
            const pre = document.createElement('pre');
            if (format === 'markdown') {
                const code = document.createElement('code');
                code.className = `language-${diagram.language}`;
                code.textContent = diagram.source;
                pre.append(code);
            } else {
                pre.textContent = diagram.source;
            }
            return pre;
        }
        if (!source && format === 'markdown' && node.tagName === 'IMG') {
            // A relative path from the file always wins. Without one, long embedded data
            // (whether base64 or percent-encoded UTF-8 SVG) and internal preview URLs are
            // omitted; web addresses and short data URIs stay.
            const src = node.getAttribute('src') || '';
            const relative = relativeImageSource(node.getAttribute('data-original-image-source'));
            const dataHeader = /^data:image\/[^,]*,/i.exec(src);
            const isOversizedDataURI = !!dataHeader && (src.length - dataHeader[0].length > 200);
            if (relative || /^local-md:/i.test(src) || isOversizedDataURI) {
                if (!relative) return null;
                const image = node.cloneNode(false) as Element;
                stripAuthoredSelectionAttrs(image);
                image.setAttribute('src', relative);
                return image;
            }
        }
        // When converting a block containing footnote references (e.g. mixed with a reference link),
        // preserve inline footnotes as `^[...]` and named references as `[^label]` instead of `[\[1\]](#fn1)` (W8-03, WR-08).
        if (!source && format === 'markdown' && node.matches('sup.footnote-ref') && isGeneratedFootnoteRef(node)) {
            if (isVisibilityHidden(node)) return null;
            const href = node.querySelector('a[href^="#"]')?.getAttribute('href') || '';
            const targetId = href.slice(1);
            const item = findFootnoteItemById(targetId);
            if (item) {
                if (item.getAttribute('data-footnote-inline') === 'true') {
                    const inlineMd = inlineFootnoteMarkdown(item);
                    if (inlineMd) {
                        emittedInlineFootnoteIds.add(item.id);
                        const span = document.createElement('span');
                        span.textContent = inlineMd;
                        span.dataset.selectionRaw = inlineMd;
                        stampSelectionNode(span, token);
                        return span;
                    }
                } else {
                    const label = item.getAttribute('data-footnote-label');
                    if (label) {
                        const refMd = `[^${label}]`;
                        const span = document.createElement('span');
                        span.textContent = refMd;
                        span.dataset.selectionRaw = refMd;
                        stampSelectionNode(span, token);
                        return span;
                    }
                }
            }
        }
        const math = originalMathSource(node);
        if (math !== undefined) {
            if (!source && isVisibilityHidden(node)) return null;
            if (wholly(node)) {
                // When copying display math inside a partially selected list item or blockquote
                // (or when a parent list/quote bypassed blockSource due to reference links),
                // prefer the container-relative math source so Turndown never duplicates outer
                // list markers (`-   - $$`, `1.  1. $$`) or blockquote prefixes (`> > $$`) (W13-10, WR-09).
                let mathForClone = math;
                if (nested) {
                    let quoteDepth = 0;
                    let insideListItem = false;
                    let ancestor = node.parentElement;
                    while (ancestor && ancestor !== root) {
                        if (ancestor.tagName === 'BLOCKQUOTE') quoteDepth++;
                        if (ancestor.tagName === 'LI') insideListItem = true;
                        ancestor = ancestor.parentElement;
                    }
                    const nestedMath = (insideListItem || quoteDepth > 0) ? originalNestedMathSource(node) : undefined;
                    if (nestedMath !== undefined) {
                        mathForClone = nestedMath;
                    } else if (quoteDepth > 0) {
                        mathForClone = mathForClone
                            .split(/\r\n|\r|\n/)
                            .map(line => {
                                let stripped = line;
                                for (let i = 0; i < quoteDepth; i++) {
                                    stripped = stripped.replace(/^[ \t]*>[ \t]?/, '');
                                }
                                return stripped;
                            })
                            .join('\n');
                    }
                }
                const span = document.createElement('span'); span.textContent = mathForClone;
                // Raw math must survive Markdown escaping.
                span.dataset.selectionMath = mathForClone;
                stampSelectionNode(span, token);
                return span;
            }
        }
        const SVG_NS = 'http://www.w3.org/2000/svg';
        const SVG_NON_VISIBLE_TAGS = new Set([
            'defs', 'metadata', 'title', 'desc', 'style', 'script',
            'symbol', 'clippath', 'mask', 'pattern', 'marker',
            'lineargradient', 'radialgradient', 'filter',
        ]);
        if (node.namespaceURI === SVG_NS) {
            const localTag = node.localName.toLowerCase();
            if (SVG_NON_VISIBLE_TAGS.has(localTag)) return null;
            if (!source && format === 'plain') {
                // Convert selected visible SVG labels to HTML wrappers in partial plain-text
                // selections so `blockPlainText` keeps SVG/diagram labels instead of dropping `<svg>` (W18-05).
                const htmlTag = (localTag === 'svg' || localTag === 'text' || localTag === 'foreignobject') ? 'div' : 'span';
                const copy = document.createElement(htmlTag);
                for (const child of Array.from(node.childNodes)) {
                    const selected = clone(child, nested || sourceBlock);
                    if (selected) copy.append(selected);
                }
                return copy.childNodes.length ? copy : null;
            }
        }
        const copy = node.cloneNode(false) as Element;
        stripAuthoredSelectionAttrs(copy);
        if (!nested && rendered?.requireOwnedSourceRange && isRendererOwned(node, 'source-range')) {
            ownedSourceClones.add(copy);
        }
        // R44 F-04 & R45 F-06: When copying a partial ordered list as Markdown, compute exact
        // ordinals for every direct `<li>` (respecting `start`, `reversed`, and explicit `<li value>`).
        // Contiguous ascending (+1) slices serialize as plain Markdown with `start`; descending or
        // non-contiguous (`reversed`, mid-list `value` jump) slices preserve exact ordinals as a
        // minimal HTML `<ol>` with adjusted `start`, `reversed`, and required `value` attributes.
        let olOrdinals: WeakMap<Element, number> | null = null;
        let olWasReversed = false;
        const survivingLis: Array<{ clonedLi: Element; ordinal: number }> = [];
        if (!source && format === 'markdown' && node.tagName === 'OL') {
            const directLis = Array.from(node.children).filter(child => child.tagName === 'LI');
            olWasReversed = node.hasAttribute('reversed');
            const parsedStart = Number.parseInt(node.getAttribute('start') ?? '', 10);
            let ordinal = Number.isFinite(parsedStart) ? parsedStart : (olWasReversed ? directLis.length : 1);
            olOrdinals = new WeakMap<Element, number>();
            for (const li of directLis) {
                const parsedValue = Number.parseInt(li.getAttribute('value') ?? '', 10);
                if (Number.isFinite(parsedValue)) ordinal = parsedValue;
                olOrdinals.set(li, ordinal);
                ordinal += olWasReversed ? -1 : 1;
            }
        }
        for (const child of Array.from(node.childNodes)) {
            const selected = clone(child, nested || sourceBlock);
            if (selected) {
                if (olOrdinals && child instanceof Element && child.tagName === 'LI' && selected instanceof Element && selected.tagName === 'LI') {
                    const ord = olOrdinals.get(child);
                    if (ord !== undefined) survivingLis.push({ clonedLi: selected, ordinal: ord });
                }
                copy.append(selected);
            }
        }
        if (survivingLis.length > 0 && copy.tagName === 'OL') {
            const firstOrd = survivingLis[0].ordinal;
            // R46 F-17: CommonMark ordered list markers only allow non-negative integers `0..999999999`;
            // negative start values (e.g. `<ol start="-1">`) would render as paragraphs in Markdown,
            // so preserve them via the HTML `<ol>` serializer instead.
            const isContiguousAscending = firstOrd >= 0
                && firstOrd <= 999999999
                && survivingLis.every((entry, idx) => entry.ordinal === firstOrd + idx);
            if (isContiguousAscending) {
                copy.removeAttribute('reversed');
                if (firstOrd === 1) {
                    copy.removeAttribute('start');
                } else {
                    copy.setAttribute('start', String(firstOrd));
                }
                for (const entry of survivingLis) {
                    entry.clonedLi.removeAttribute('value');
                }
            } else {
                const isContiguousDescending = survivingLis.length >= 2
                    && survivingLis.every((entry, idx) => entry.ordinal === firstOrd - idx);
                const useReversed = isContiguousDescending || olWasReversed;
                if (useReversed) {
                    copy.setAttribute('reversed', '');
                    if (firstOrd === survivingLis.length) {
                        copy.removeAttribute('start');
                    } else {
                        copy.setAttribute('start', String(firstOrd));
                    }
                } else {
                    copy.removeAttribute('reversed');
                    if (firstOrd === 1) {
                        copy.removeAttribute('start');
                    } else {
                        copy.setAttribute('start', String(firstOrd));
                    }
                }
                let expectedOrd = firstOrd;
                for (const entry of survivingLis) {
                    if (entry.ordinal !== expectedOrd) {
                        entry.clonedLi.setAttribute('value', String(entry.ordinal));
                        expectedOrd = entry.ordinal;
                    } else {
                        entry.clonedLi.removeAttribute('value');
                    }
                    expectedOrd += useReversed ? -1 : 1;
                }
                copy.setAttribute('data-selection-preserve-ol', 'true');
                stampSelectionNode(copy as HTMLElement, token);
            }
        }
        if (!source && isVisibilityHidden(node) && copy.childNodes.length === 0) return null;
        if (node.tagName === 'A' && node.querySelector('img') && !copy.textContent?.trim() && !copy.querySelector('img')) return null;
        if (!source && format === 'markdown' && node.tagName === 'CODE' && !node.closest('pre')) {
            protectInlineCodeElement(copy, token);
        }
        if (node.tagName === 'TR' && copy.children.length !== node.children.length) {
            copy.setAttribute('data-selection-partial', 'true');
            stampSelectionNode(copy as HTMLElement, token);
        }
        return copy;
    }
    const fragment = clone(root) as HTMLElement | null;
    if (!fragment) return null;
    if (source) {
        const lines = fragment.querySelectorAll('.source-diff-line');
        if (!lines.length) return fragment.textContent;
        // WebKit needs a newline inside empty rows for native selection copying.
        // Source rows represent individual lines, so only the join adds line breaks here.
        return Array.from(lines, line => {
            const text = line.textContent || '';
            return text === '\n' ? '' : text;
        }).join('\n');
    }
    if (format === 'plain') {
        // Reuse the single table-aware serializer (`blockPlainText`) so nested tables in
        // YAML frontmatter never duplicate inner rows (W9-08).
        return blockPlainText(fragment);
    }
    if (lines && rendered) {
        const hasDirectText = Array.from(fragment.childNodes).some(
            child => child.nodeType === Node.TEXT_NODE && /\S/.test(child.textContent || ''),
        );
        const topElements = Array.from(fragment.children);
        // WR-07: Return exact stored Markdown directly for a single fully-mapped block (e.g. a
        // standalone indented code block with a significant trailing tab) rather than falling
        // through to Turndown's trailing whitespace trim.
        if (!hasDirectText && topElements.length === 1) {
            const exactSingle = isOwnedSelectionNode(topElements[0]) ? topElements[0].getAttribute('data-selection-source') : null;
            if (exactSingle !== null) return exactSingle;
        }
        if (!hasDirectText && topElements.length > 1) {
            const pieces: Array<{ text: string; start: number; end: number; isFootnote: boolean }> = [];
            let allMapped = true;
            for (const element of topElements) {
                if (rendered.requireOwnedSourceRange && !ownedSourceClones.has(element)) {
                    allMapped = false;
                    break;
                }
                const start = Number(element.getAttribute('data-source-line'));
                const end = Number(element.getAttribute('data-source-line-end'));
                if (!Number.isInteger(start) || !Number.isInteger(end) || start <= rendered.firstLine || end < start || end - rendered.firstLine > lines.length) {
                    allMapped = false;
                    break;
                }
                // Turndown converts the children of its input. Include the block
                // itself so partial headings, lists and quotes retain their markers.
                let pieceText = isOwnedSelectionNode(element) ? element.getAttribute('data-selection-source') : null;
                if (pieceText === null) {
                    const wrapper = document.createDocumentFragment();
                    wrapper.append(element.cloneNode(true));
                    prepareFragmentForTurndown(wrapper, token);
                    pieceText = converter.turndown(wrapper).trimEnd();
                }
                if (pieceText) {
                    pieces.push({
                        text: pieceText,
                        start,
                        end,
                        isFootnote: isOwnedSelectionNode(element) && element.getAttribute('data-selection-footnote') === 'true',
                    });
                }
            }
            if (allMapped && pieces.length > 0) {
                // Restore relocated footnote definitions into original source-line order so a
                // top-of-document definition never collapses into a trailing blockquote (W13-09).
                if (pieces.some(p => p.isFootnote)) {
                    pieces.sort((a, b) => a.start - b.start || a.end - b.end);
                }
                let joined = pieces[0].text;
                for (let i = 1; i < pieces.length; i++) {
                    const prev = pieces[i - 1], curr = pieces[i];
                    let prevLastLine = prev.end;
                    while (prevLastLine > prev.start && !lines[prevLastLine - 1 - rendered.firstLine].trim()) {
                        prevLastLine--;
                    }
                    const gap = curr.start - prevLastLine;
                    // When a footnote definition is adjacent to or relocated past a block, guarantee
                    // a full blank-line Markdown block separator rather than a lazy continuation newline.
                    const minSep = (prev.isFootnote || curr.isFootnote || gap <= 0) ? 2 : 1;
                    const newlineCount = Math.max(minSep, gap);
                    joined += '\n'.repeat(newlineCount) + curr.text;
                }
                return joined;
            }
        }
    }
    prepareFragmentForTurndown(fragment, token);
    return converter.turndown(fragment);
}

const BLOCK_BOUNDARY_TAGS = new Set([
    'P', 'DIV', 'LI', 'UL', 'OL', 'BLOCKQUOTE', 'PRE', 'TABLE', 'THEAD', 'TBODY', 'TFOOT',
    'TR', 'TD', 'TH', 'CAPTION', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'DL', 'DT', 'DD',
    'SECTION', 'ARTICLE', 'HEADER', 'FOOTER', 'ASIDE', 'MAIN', 'NAV', 'FIGURE', 'FIGCAPTION', 'HR', 'DETAILS', 'SUMMARY',
]);
const TRANSPARENT_INLINE_TAGS = new Set([
    'SPAN', 'FONT', 'U', 'ABBR', 'SMALL', 'BIG', 'CITE', 'TIME', 'DATA', 'BDI', 'BDO', 'WBR', 'DFN', 'Q', 'VAR', 'SAMP', 'KBD',
]);

/**
 * Finds the immediately preceding significant inline node before `target` within the same block,
 * descending through transparent inline wrappers (like bare `<span>`) that emit no Markdown
 * delimiter, while stopping at delimited inline containers (`<em>`, `<strong>`, `<a>`, etc.).
 */
function previousSignificantInlineNode(target: Node, stopAt?: ParentNode): Node | null {
    let cur: Node | null = target;
    while (cur && cur !== stopAt) {
        let prev = cur.previousSibling;
        while (prev) {
            if (prev.nodeType === Node.TEXT_NODE) {
                if ((prev.nodeValue || '').length > 0) return prev;
                prev = prev.previousSibling;
                continue;
            }
            if (prev instanceof Element) {
                if (BLOCK_BOUNDARY_TAGS.has(prev.tagName)) return null;
                if (isOwnedSelectionNode(prev)) return prev;
                if (TRANSPARENT_INLINE_TAGS.has(prev.tagName)) {
                    const lastInner = lastSignificantInlineDescendant(prev);
                    if (lastInner) return lastInner;
                    prev = prev.previousSibling;
                    continue;
                }
                return prev;
            }
            prev = prev.previousSibling;
        }
        const parent: Node | null = cur.parentNode;
        if (!parent || parent === stopAt) return null;
        if (parent instanceof Element) {
            if (BLOCK_BOUNDARY_TAGS.has(parent.tagName)) return null;
            if (!TRANSPARENT_INLINE_TAGS.has(parent.tagName)) return null;
        }
        cur = parent;
    }
    return null;
}

function lastSignificantInlineDescendant(el: Element): Node | null {
    for (let child = el.lastChild; child; child = child.previousSibling) {
        if (child.nodeType === Node.TEXT_NODE) {
            if ((child.nodeValue || '').length > 0) return child;
            continue;
        }
        if (child instanceof Element) {
            if (BLOCK_BOUNDARY_TAGS.has(child.tagName)) return null;
            if (isOwnedSelectionNode(child)) return child;
            if (TRANSPARENT_INLINE_TAGS.has(child.tagName)) {
                const nested = lastSignificantInlineDescendant(child);
                if (nested) return nested;
                continue;
            }
            return child;
        }
    }
    return null;
}

/**
 * R43 F-07: Preserves exact inline `<code>` text (repeated spaces, tabs, newlines) in a
 * serializer-owned attribute BEFORE Turndown's whitespace collapse runs.
 */
function protectInlineCodeElement(copy: Element, token: string): void {
    if (copy.querySelector('a, img, br, strong, b, em, i, del, s, strike, ins, mark, sub, sup, [data-selection-token]')) {
        return;
    }
    const rawCode = copy.textContent ?? '';
    if (!rawCode.length) return;
    copy.setAttribute('data-selection-code', rawCode);
    stampSelectionNode(copy as HTMLElement, token);
    // Keep whitespace-only inline code spans (e.g. `` `  ` ``) non-blank so Turndown's blankRule
    // never drops them before `flux-inline-code` runs.
    if (!/\S/.test(rawCode)) {
        copy.textContent = 'x';
    }
}

function escapeInlineHtmlCode(raw: string): string {
    return raw.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function formatSafeInlineCodeMarkdown(raw: string, forceInlineHtml: boolean): string {
    if (forceInlineHtml || /[\r\n]/.test(raw)) {
        return `<code>${escapeInlineHtmlCode(raw)}</code>`;
    }
    const usedLengths = new Set<number>();
    const matches = raw.match(/`+/g);
    if (matches) {
        for (const run of matches) usedLengths.add(run.length);
    }
    let fenceLen = 1;
    while (usedLengths.has(fenceLen)) fenceLen++;
    const fence = '`'.repeat(fenceLen);
    const needsPadding = raw.startsWith('`')
        || raw.endsWith('`')
        || (raw.startsWith(' ') && raw.endsWith(' ') && /[^ ]/.test(raw));
    return needsPadding ? `${fence} ${raw} ${fence}` : `${fence}${raw}${fence}`;
}

/**
 * R43 F-09: Escapes a literal `!` immediately preceding a generated Markdown link (`<a href>`)
 * so `prefix \![docs](manual.md)` never turns into an image `![docs](manual.md)` on copy.
 */
function escapeExclamationBeforeLinks(container: ParentNode, token: string): void {
    const anchors = Array.from(container.querySelectorAll('a[href]'));
    for (const anchor of anchors) {
        if (!anchor.getAttribute('href')?.trim()) continue;
        if (!anchor.textContent?.trim() && !anchor.querySelector('img')) continue;
        if (anchor.closest('pre, code, [data-selection-token]')) continue;
        const prev = previousSignificantInlineNode(anchor, container);
        if (!prev || prev.nodeType !== Node.TEXT_NODE) continue;
        if (prev.parentElement?.closest('pre, code, [data-selection-token]')) continue;
        const val = prev.nodeValue || '';
        if (!val.endsWith('!')) continue;
        prev.nodeValue = val.slice(0, -1);
        const escapedBang = document.createElement('span');
        escapedBang.textContent = '!';
        escapedBang.dataset.selectionRaw = '\\!';
        stampSelectionNode(escapedBang, token);
        prev.parentNode?.insertBefore(escapedBang, prev.nextSibling);
    }
}

/**
 * R62 W-F11: Copies explicit CSS `text-align` on cloned `<th>` elements to the `align` attribute
 * read by `turndown-plugin-gfm` so table column alignment survives DOM-converted Markdown copies.
 */
function syncTableHeaderAlignForTurndown(container: ParentNode): void {
    for (const th of Array.from(container.querySelectorAll('th'))) {
        if (th.hasAttribute('align')) continue;
        const textAlign = (th as HTMLElement).style?.textAlign?.trim().toLowerCase() || '';
        if (textAlign === 'left' || textAlign === 'center' || textAlign === 'right') {
            th.setAttribute('align', textAlign);
        }
    }
}

function prepareFragmentForTurndown(container: ParentNode, token: string): void {
    coalesceAdjacentEmphasis(container);
    escapeExclamationBeforeLinks(container, token);
    syncTableHeaderAlignForTurndown(container);
}

/**
 * F-11: Coalesces adjacent equivalent emphasis siblings (`<strong>foo</strong><strong>bar</strong>`
 * or `<em>one</em><em>two</em>`) on a temporary selection fragment before Turndown runs so
 * normalized Markdown delimiters (`**foo****bar**` / `*one**two*`) never introduce visible asterisks.
 */
function coalesceAdjacentEmphasis(container: ParentNode): void {
    const emphasisGroup = (node: Node): 'STRONG' | 'EM' | null => {
        if (node.nodeType !== Node.ELEMENT_NODE) return null;
        const el = node as Element;
        if (isOwnedSelectionNode(el) || el.hasAttribute('id')) {
            return null;
        }
        const tag = el.tagName;
        if (tag === 'STRONG' || tag === 'B') return 'STRONG';
        if (tag === 'EM' || tag === 'I') return 'EM';
        return null;
    };
    let child = container.firstChild;
    while (child) {
        const group = emphasisGroup(child);
        if (group) {
            let next = child.nextSibling;
            while (next && emphasisGroup(next) === group) {
                const following = next.nextSibling;
                while (next.firstChild) {
                    child.appendChild(next.firstChild);
                }
                next.parentNode?.removeChild(next);
                next = following;
            }
        }
        if (child.nodeType === Node.ELEMENT_NODE) {
            coalesceAdjacentEmphasis(child as Element);
        }
        child = child.nextSibling;
    }
}
converter.addRule('selection-source', {
    filter: node => isOwnedSelectionNode(node) && node.hasAttribute('data-selection-source'),
    replacement: (_content, node) => '\n\n' + ((node as HTMLElement).dataset.selectionSource || '') + '\n\n',
});
converter.addRule('selection-math', {
    filter: node => isOwnedSelectionNode(node) && node.hasAttribute('data-selection-math'),
    replacement: (_content, node) => {
        const raw = (node as HTMLElement).dataset.selectionMath || '';
        // R63 W-F03: Protect original table-cell math lexemes (which already hold their exact
        // table-level pipe escaping from `math-syntax.ts`) from parity-based generic cell escaping.
        if (activeSelectionToken && (node as Element).closest?.('td, th')) {
            const idx = activeTableCodePlaceholders.length;
            activeTableCodePlaceholders.push(raw);
            return `\uE000FLUXTCODE${activeSelectionToken}:${idx}\uE001`;
        }
        return raw;
    },
});
converter.addRule('selection-raw', {
    filter: node => isOwnedSelectionNode(node) && node.hasAttribute('data-selection-raw'),
    replacement: (_content, node) => (node as HTMLElement).dataset.selectionRaw || '',
});
function escapeSelectionHtmlText(value: string): string {
    return value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function escapeSelectionHtmlAttr(value: string): string {
    return escapeSelectionHtmlText(value).replace(/"/g, '&quot;');
}

/**
 * Serializes an already-filtered selected `<li>` subtree as valid, escaped HTML for preserved
 * `<ol>` blocks (`reversed`, `value` jump, or negative `start`) so inline formatting (`<strong>`,
 * `<a>`, `<code>`, etc.) survives re-rendering instead of turning into unparsed Markdown inside an
 * HTML block (R46 F-10).
 */
function serializePreservedHtmlListItemInner(li: Element): string {
    const SAFE_TAGS = new Set([
        'a', 'abbr', 'b', 'bdi', 'bdo', 'blockquote', 'br', 'cite', 'code', 'dd', 'del', 'dfn',
        'div', 'dl', 'dt', 'em', 'hr', 'i', 'img', 'ins', 'kbd', 'li', 'mark', 'ol', 'p', 'pre',
        'q', 'rp', 'rt', 'ruby', 's', 'samp', 'small', 'span', 'strong', 'sub', 'sup', 'table',
        'tbody', 'td', 'tfoot', 'th', 'thead', 'time', 'tr', 'u', 'ul', 'var', 'wbr',
    ]);
    const VOID_TAGS = new Set(['br', 'hr', 'img', 'wbr']);
    const SAFE_ATTRS_BY_TAG: Record<string, Set<string>> = {
        a: new Set(['href', 'title']),
        img: new Set(['src', 'alt', 'title', 'width', 'height']),
        ol: new Set(['start', 'reversed']),
        li: new Set(['value']),
        td: new Set(['colspan', 'rowspan']),
        th: new Set(['colspan', 'rowspan']),
    };
    const isSafeHref = (url: string): boolean => {
        const trimmed = url.trim();
        if (!trimmed) return false;
        if (trimmed.startsWith('#') || trimmed.startsWith('/') || trimmed.startsWith('./') || trimmed.startsWith('../')) return true;
        return /^(?:https?:|mailto:|tel:)/i.test(trimmed) || !/^[a-z][a-z0-9+.-]*:/i.test(trimmed);
    };
    const serializeNode = (n: Node): string => {
        if (n.nodeType === Node.TEXT_NODE) {
            return escapeSelectionHtmlText(n.textContent || '');
        }
        if (n.nodeType !== Node.ELEMENT_NODE) return '';
        const el = n as HTMLElement;
        if (isOwnedSelectionNode(el)) {
            if (el.hasAttribute('data-selection-code')) {
                return `<code>${escapeSelectionHtmlText(el.getAttribute('data-selection-code') ?? '')}</code>`;
            }
            if (el.hasAttribute('data-selection-math')) {
                return escapeSelectionHtmlText(el.dataset.selectionMath || '');
            }
            if (el.hasAttribute('data-selection-raw')) {
                return escapeSelectionHtmlText(el.dataset.selectionRaw || '');
            }
            if (el.hasAttribute('data-selection-source')) {
                return `<pre><code>${escapeSelectionHtmlText(el.dataset.selectionSource || '')}</code></pre>`;
            }
        }
        const tag = el.tagName.toLowerCase();
        const childrenHtml = Array.from(el.childNodes).map(serializeNode).join('');
        if (!SAFE_TAGS.has(tag)) {
            return childrenHtml;
        }
        const allowedAttrs = SAFE_ATTRS_BY_TAG[tag];
        const attrParts: string[] = [];
        if (allowedAttrs) {
            for (const attr of Array.from(el.attributes)) {
                const name = attr.name.toLowerCase();
                if (!allowedAttrs.has(name)) continue;
                if (name === 'reversed') {
                    attrParts.push('reversed');
                    continue;
                }
                if ((name === 'href' || name === 'src') && !isSafeHref(attr.value)) continue;
                attrParts.push(`${name}="${escapeSelectionHtmlAttr(attr.value)}"`);
            }
        }
        const attrSuffix = attrParts.length > 0 ? ` ${attrParts.join(' ')}` : '';
        if (VOID_TAGS.has(tag)) return `<${tag}${attrSuffix}>`;
        return `<${tag}${attrSuffix}>${childrenHtml}</${tag}>`;
    };
    return Array.from(li.childNodes).map(serializeNode).join('').trim();
}

converter.addRule('flux-preserve-ordered-list', {
    filter: node => isOwnedSelectionNode(node) && node.nodeName === 'OL' && node.hasAttribute('data-selection-preserve-ol'),
    replacement: (_content, node) => {
        const ol = node as HTMLElement;
        const attrs: string[] = [];
        const startAttr = ol.getAttribute('start');
        if (startAttr !== null && /^-?\d+$/.test(startAttr)) attrs.push(`start="${startAttr}"`);
        if (ol.hasAttribute('reversed')) attrs.push('reversed');
        const itemsHtml = Array.from(ol.children)
            .filter(child => child.tagName === 'LI')
            .map(li => {
                const innerHtml = serializePreservedHtmlListItemInner(li);
                const valAttr = li.getAttribute('value');
                const liOpen = valAttr !== null && /^-?\d+$/.test(valAttr) ? `<li value="${valAttr}">` : '<li>';
                return `${liOpen}${innerHtml}</li>`;
            })
            .join('');
        const openTag = attrs.length > 0 ? `<ol ${attrs.join(' ')}>` : '<ol>';
        return `\n\n${openTag}${itemsHtml}</ol>\n\n`;
    },
});
converter.addRule('flux-inline-code', {
    filter: node => isOwnedSelectionNode(node) && node.nodeName === 'CODE' && node.hasAttribute('data-selection-code') && !node.closest('pre'),
    replacement: (_content, node) => {
        const raw = (node as HTMLElement).getAttribute('data-selection-code') ?? '';
        const prev = previousSignificantInlineNode(node);
        const adjacentCode = prev instanceof Element && prev.tagName === 'CODE';
        const formatted = formatSafeInlineCodeMarkdown(raw, adjacentCode);
        // R62 W-F04: Protect inline code spans inside GFM table cells from parity-based generic
        // cell escaping and add exactly one table escape (`\|`) per literal code pipe so any
        // number of preceding backslashes (`x|y`, `x\|y`, `x\\|y`, `x\\\|y`) round-trips verbatim.
        if (activeSelectionToken && (node as Element).closest?.('td, th')) {
            const idx = activeTableCodePlaceholders.length;
            activeTableCodePlaceholders.push(formatted.replace(/\|/g, '\\|'));
            return `\uE000FLUXTCODE${activeSelectionToken}:${idx}\uE001`;
        }
        return formatted;
    },
});
// F-03 & R41 F-03: Preserve ordinary superscript/subscript semantics (e.g. `10^3^`, `H~2~O`)
// during DOM-to-Markdown conversion when children are plain text only, falling back to safe
// inline `<sup>`/`<sub>` for structured children (`<em>`, `<code>`, `<a>`) or ambiguous syntax.
function serializeInlineScript(tag: 'sup' | 'sub', delimiter: '^' | '~', content: string, node: Node): string {
    if (!content) return '';
    const el = node as Element;
    const plainTextOnly = Array.from(el.childNodes).every(child => child.nodeType === Node.TEXT_NODE);
    const prevText = el.previousSibling?.textContent ?? '';
    const nextText = el.nextSibling?.textContent ?? '';
    const touchesSameDelimiter = prevText.endsWith(delimiter) || nextText.startsWith(delimiter);
    const simpleSafe = plainTextOnly
        && !touchesSameDelimiter
        && !content.includes(delimiter)
        && !/[\s\\<>]/.test(content);
    if (simpleSafe) {
        return `${delimiter}${content}${delimiter}`;
    }
    return `<${tag}>${content}</${tag}>`;
}
converter.addRule('flux-superscript', {
    filter: node => node.nodeName === 'SUP' && !(node.classList.contains('footnote-ref') && isRendererOwned(node, 'footnote-ref')),
    replacement: (content, node) => serializeInlineScript('sup', '^', content, node),
});
converter.addRule('flux-subscript', {
    filter: node => node.nodeName === 'SUB',
    replacement: (content, node) => serializeInlineScript('sub', '~', content, node),
});
// R40 F-11: Preserve double-tilde strikethrough (`~~`), insertion (`++`), and highlight (`==`)
// semantics during DOM-to-Markdown conversion so deleted text never degrades into `~sub~` and
// insertion/mark semantics survive round-tripping, falling back to inline HTML on delimiter collisions.
function serializeInlineDelimited(
    tag: 'del' | 's' | 'ins' | 'mark',
    delimiter: '~~' | '++' | '==',
    content: string,
    node: Node
): string {
    if (!content) return '';
    const ch = delimiter[0];
    const el = node as Element;
    const prevText = el.previousSibling?.textContent ?? '';
    const nextText = el.nextSibling?.textContent ?? '';
    const touchesSameDelimiter = prevText.endsWith(ch) || nextText.startsWith(ch);
    const simpleSafe = !touchesSameDelimiter
        && !content.includes(delimiter)
        && !content.startsWith(ch)
        && !content.endsWith(ch)
        && !/^\s|\s$|\r|\n/.test(content);
    if (simpleSafe) {
        return `${delimiter}${content}${delimiter}`;
    }
    return `<${tag}>${content}</${tag}>`;
}
converter.addRule('flux-strikethrough', {
    filter: node => node.nodeName === 'DEL' || node.nodeName === 'S' || node.nodeName === 'STRIKE',
    replacement: (content, node) => serializeInlineDelimited(node.nodeName === 'S' ? 's' : 'del', '~~', content, node),
});
converter.addRule('flux-insertion', {
    filter: node => node.nodeName === 'INS',
    replacement: (content, node) => serializeInlineDelimited('ins', '++', content, node),
});
converter.addRule('flux-highlight', {
    filter: node => node.nodeName === 'MARK',
    replacement: (content, node) => serializeInlineDelimited('mark', '==', content, node),
});
function escapeGfmTableCellContent(content: string): string {
    // WR-02: Escape unescaped `|` characters (preceded by an even number of backslashes) so
    // literal pipes in text and inline code spans never split GFM table columns on paste while
    // preserving already-escaped `\|` (including in raw math cells). Collapse raw newlines so
    // cell content stays on a single GFM row.
    return content
        .replace(/^\n+|\n+$/g, '')
        .replace(/\r?\n/g, ' ')
        .replace(/(\\*)(\|)/g, (_match, slashes: string, pipe: string) =>
            slashes.length % 2 === 0 ? `${slashes}\\${pipe}` : `${slashes}${pipe}`
        );
}
function restoreTableCodePlaceholders(content: string): string {
    if (!activeSelectionToken || activeTableCodePlaceholders.length === 0 || !content.includes('\uE000FLUXTCODE')) {
        return content;
    }
    const prefix = `\uE000FLUXTCODE${activeSelectionToken}:`;
    let out = '';
    let pos = 0;
    while (pos < content.length) {
        const start = content.indexOf(prefix, pos);
        if (start < 0) {
            out += content.slice(pos);
            break;
        }
        const end = content.indexOf('\uE001', start + prefix.length);
        if (end < 0) {
            out += content.slice(pos);
            break;
        }
        const idx = Number(content.slice(start + prefix.length, end));
        out += content.slice(pos, start);
        out += Number.isInteger(idx) && idx >= 0 && idx < activeTableCodePlaceholders.length
            ? activeTableCodePlaceholders[idx]
            : content.slice(start, end + 1);
        pos = end + 1;
    }
    return out;
}
converter.addRule('gfm-table-cell-escaped', {
    filter: ['th', 'td'],
    replacement: (content, node) => {
        const parent = node.parentNode;
        const index = parent ? Array.prototype.indexOf.call(parent.childNodes, node) : 0;
        const prefix = index === 0 ? '| ' : ' ';
        return prefix + restoreTableCodePlaceholders(escapeGfmTableCellContent(content)) + ' |';
    },
});
converter.addRule('partial-selection-table', {
    filter: node => node.tagName === 'TABLE' && (!node.querySelector('tr > th') || Array.from(node.querySelectorAll('[data-selection-partial]')).some(el => isOwnedSelectionNode(el))),
    replacement: (_content, node) => {
        const table = node as Element;
        // F-08: Preserve any selected, visible direct `<caption>` ahead of selected rows so
        // caption-only or caption-plus-cell selections keep units and table context in Markdown copy.
        const caption = Array.from(table.children).find(child => child.tagName === 'CAPTION');
        const captionText = caption ? converter.escape(blockPlainText(caption).trim()) : '';
        const rows = directTableRows(table).map(row =>
            Array.from(row.children).map(cell => converter.escape(blockPlainText(cell))).join('\t'));
        const serialized = [...(captionText ? [captionText] : []), ...rows];
        return serialized.length ? `\n\n${serialized.join('  \n')}\n\n` : '';
    },
});

function isEditableInput(node: Node | null): boolean {
    const element = node instanceof Element ? node : node?.parentElement;
    return !!element?.closest(editableInput);
}

/** Clamp a selection range (e.g. Select All on document.body) to the bounds of `root`. */
export function clampRangeToRoot(root: HTMLElement, range: Range): Range | null {
    if (range.collapsed || !range.intersectsNode(root)) return null;
    const whole = document.createRange();
    whole.selectNodeContents(root);
    const clamped = range.cloneRange();
    if (clamped.compareBoundaryPoints(Range.START_TO_START, whole) < 0) {
        clamped.setStart(whole.startContainer, whole.startOffset);
    }
    if (clamped.compareBoundaryPoints(Range.END_TO_END, whole) > 0) {
        clamped.setEnd(whole.endContainer, whole.endOffset);
    }
    if (clamped.collapsed || !root.contains(clamped.startContainer) || !root.contains(clamped.endContainer)) {
        return null;
    }
    return clamped;
}

/**
 * In Source View, native WebKit copy writes styled HTML/RTF alongside plain text.
 * Rich-text paste targets that prefer HTML can strip CSS block layout or carry
 * source styles, merging adjacent lines. Writing only `text/plain` keeps Cmd+C
 * faithful to the raw source across all paste targets.
 */
export function copySourceSelectionAsPlainText(event: ClipboardEvent, root: HTMLElement | null): boolean {
    if (!root?.classList.contains('source-mode') || !root.querySelector('.source-diff-content') || !event.clipboardData) return false;
    if (isEditableInput(event.target as Node | null) || isEditableInput(document.activeElement)) return false;
    const selection = window.getSelection();
    if (!selection?.rangeCount || selection.isCollapsed) return false;
    if (isEditableInput(selection.anchorNode) || isEditableInput(selection.focusNode)) return false;
    const clamped = clampRangeToRoot(root, selection.getRangeAt(0));
    if (!clamped) return false;
    const text = selectedContent(root, clamped, 'plain');
    if (!text) {
        // A valid selection inside the source surface that filtered to empty (e.g. only deleted diff
        // text or gutter numbers) must be cancelled rather than falling through to WebKit native copy (W9-10).
        if (clamped.toString().length > 0) {
            event.preventDefault();
            return true;
        }
        return false;
    }
    event.preventDefault();
    event.clipboardData.setData('text/plain', text);
    return true;
}

/**
 * Handles native Cmd+C according to view mode and user preference:
 * - Source View always writes plain text without HTML/RTF.
 * - Rendered View keeps native rich-text copy for `rich-text`, or writes plain-text
 *   Markdown source / plain text when configured via `defaultCopyFormat`.
 */
export function copySelectionWithFormat(
    event: ClipboardEvent,
    root: HTMLElement | null,
    defaultCopyFormat: DefaultCopyFormat = 'rich-text',
): boolean {
    if (!root || !event.clipboardData) return false;
    if (root.classList.contains('source-mode')) {
        return copySourceSelectionAsPlainText(event, root);
    }
    if (defaultCopyFormat === 'rich-text') return false;
    if (isEditableInput(event.target as Node | null) || isEditableInput(document.activeElement)) return false;
    const selection = window.getSelection();
    if (!selection?.rangeCount || selection.isCollapsed) return false;
    if (isEditableInput(selection.anchorNode) || isEditableInput(selection.focusNode)) return false;
    const clamped = clampRangeToRoot(root, selection.getRangeAt(0));
    if (!clamped) return false;
    const format: CopyFormat = defaultCopyFormat === 'markdown' ? 'markdown' : 'plain';
    const text = selectedContent(root, clamped, format);
    if (!text) return false;
    event.preventDefault();
    event.clipboardData.setData('text/plain', text);
    return true;
}
