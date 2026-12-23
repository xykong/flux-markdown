import { isRendererOwned } from './renderer-owned';
import { isRendererCollapsedQuote, originalDisplayForCollapsedQuote } from './blockquote-collapse';

// Match strong RTL letters only (excluding Arabic-Indic digits, marks, and punctuation) (W9-30).
const RTL_LETTER_REGEX = /(?=\p{L})[\u0590-\u05FF\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/gu;
const LETTER_REGEX = /\p{L}/gu;
const RTL_RATIO_THRESHOLD = 0.3;

export function detectRtlContent(text: string): boolean {
    if (!text || !text.trim()) return false;

    const letters = text.match(LETTER_REGEX);
    if (!letters || letters.length === 0) return false;

    const rtlMatches = text.match(RTL_LETTER_REGEX);
    const rtlCount = rtlMatches ? rtlMatches.length : 0;

    return rtlCount / letters.length > RTL_RATIO_THRESHOLD;
}

const NON_PROSE_HTML_TAGS = new Set(['script', 'style', 'code', 'pre', 'svg', 'math', 'noscript', 'template']);
const VOID_HTML_TAGS = new Set([
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
    'link', 'meta', 'param', 'source', 'track', 'wbr',
]);

function isAuthorDisplayOrAttrHidden(el: Element): boolean {
    if (el.hasAttribute('hidden')) return true;
    const style = (el as HTMLElement).style;
    if (isRendererCollapsedQuote(el)) {
        const origDisplay = originalDisplayForCollapsedQuote(el)?.trim().toLowerCase() || '';
        return origDisplay === 'none';
    }
    const inlineDisplay = style?.display?.trim().toLowerCase() || '';
    return inlineDisplay === 'none';
}

function isAuthorVisibilityHidden(el: Element | null, boundary?: Element | null): boolean {
    let cur: Element | null = el;
    while (cur && cur !== boundary) {
        const inlineVis = (cur as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
        if (inlineVis === 'visible') return false;
        if (inlineVis === 'hidden' || inlineVis === 'collapse') return true;
        cur = cur.parentElement;
    }
    return false;
}

function isAuthorHiddenElement(el: Element): boolean {
    if (isAuthorDisplayOrAttrHidden(el)) return true;
    const style = (el as HTMLElement).style;
    const visibility = style?.visibility?.trim().toLowerCase();
    if (visibility === 'hidden' || visibility === 'collapse') return true;
    return false;
}

function isAuthorHiddenInlineOpenTag(rawTag: string): boolean {
    if (typeof document !== 'undefined') {
        const tpl = document.createElement('template');
        tpl.innerHTML = rawTag;
        const el = tpl.content.firstElementChild;
        if (el) return isAuthorHiddenElement(el);
    }
    if (/\bhidden(?=\s|=|\/|>)/i.test(rawTag)) return true;
    const styleMatch = /\bstyle\s*=\s*(?:"([^"]*)"|'([^']*)')/i.exec(rawTag);
    const styleText = styleMatch ? (styleMatch[1] ?? styleMatch[2] ?? '') : '';
    return /(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*(?:hidden|collapse))\s*(?:!important)?\s*(?:;|$)/i.test(styleText);
}

function extractVisibleTextFromHtmlSnippet(html: string): string {
    if (!html || !html.trim()) return '';
    if (typeof document !== 'undefined') {
        const tpl = document.createElement('template');
        tpl.innerHTML = html;
        const parts: string[] = [];
        const walk = (node: Node) => {
            if (node.nodeType === Node.TEXT_NODE) {
                if (node.nodeValue) parts.push(node.nodeValue);
                return;
            }
            if (node.nodeType === Node.ELEMENT_NODE) {
                const el = node as Element;
                const tag = el.tagName.toLowerCase();
                if (NON_PROSE_HTML_TAGS.has(tag)) return;
                if (isAuthorHiddenElement(el)) return;
                // Count raw HTML <img alt="..."> identically to Markdown ![alt] and mounted DOM (W19-08).
                if (tag === 'img') {
                    const alt = el.getAttribute('alt');
                    if (alt) parts.push(alt);
                    return;
                }
                for (const child of Array.from(el.childNodes)) walk(child);
            }
        };
        for (const child of Array.from(tpl.content.childNodes)) walk(child);
        return parts.join(' ');
    }
    return html.replace(/<[^>]+>/g, ' ');
}

function decodeHtmlFragmentText(rawText: string): string {
    if (!rawText || !rawText.trim()) return '';
    if (typeof document !== 'undefined' && rawText.includes('&')) {
        const tpl = document.createElement('template');
        tpl.innerHTML = rawText;
        return tpl.content.textContent || '';
    }
    return rawText;
}

/**
 * Processes an `html_block` token while maintaining cross-block suppressed-tag scope so a
 * hidden or non-prose HTML container split across blank lines (`<div hidden>\n\n...\n\n</div>`)
 * hides intervening Markdown blocks identically to the mounted DOM walker (W22-07).
 */
function processHtmlBlockWithScope(html: string, suppressedBlockTags: string[], parts: string[]): void {
    const tokenRe = /<!--[\s\S]*?-->|<\/?\s*[a-z][a-z0-9-]*(?:\s[^<>]*)?\/?>/gi;
    let lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = tokenRe.exec(html)) !== null) {
        if (match.index > lastIndex && suppressedBlockTags.length === 0) {
            const textChunk = decodeHtmlFragmentText(html.slice(lastIndex, match.index));
            if (textChunk.trim()) parts.push(textChunk);
        }
        lastIndex = tokenRe.lastIndex;
        const rawTag = match[0];
        if (rawTag.startsWith('<!--')) continue;
        const closeMatch = /^<\s*\/\s*([a-z][a-z0-9-]*)\s*>$/i.exec(rawTag);
        if (closeMatch) {
            const tag = closeMatch[1].toLowerCase();
            for (let i = suppressedBlockTags.length - 1; i >= 0; i--) {
                if (suppressedBlockTags[i] === tag) {
                    suppressedBlockTags.splice(i);
                    break;
                }
            }
            continue;
        }
        const openMatch = /^<\s*([a-z][a-z0-9-]*)(?=[\s/>])/i.exec(rawTag);
        if (!openMatch) continue;
        const tag = openMatch[1].toLowerCase();
        const selfClosing = /\/\s*>$/.test(rawTag);
        if (VOID_HTML_TAGS.has(tag) || selfClosing) {
            if (suppressedBlockTags.length === 0 && tag === 'img' && !isAuthorHiddenInlineOpenTag(rawTag)) {
                const altText = extractVisibleTextFromHtmlSnippet(rawTag);
                if (altText.trim()) parts.push(altText);
            }
            continue;
        }
        if (
            NON_PROSE_HTML_TAGS.has(tag) ||
            isAuthorHiddenInlineOpenTag(rawTag) ||
            (suppressedBlockTags.length > 0 && suppressedBlockTags[suppressedBlockTags.length - 1] === tag)
        ) {
            suppressedBlockTags.push(tag);
        }
    }
    if (lastIndex < html.length && suppressedBlockTags.length === 0) {
        const tailText = decodeHtmlFragmentText(html.slice(lastIndex));
        if (tailText.trim()) parts.push(tailText);
    }
}

/**
 * Extracts visible prose from parsed markdown-it tokens (keeping link labels and image alt text,
 * excluding hidden link/image destinations, Markdown syntax, code blocks/spans, math, and
 * author-hidden HTML subtrees — including split multi-block HTML containers — W16-11, W21-12, W22-07).
 */
export function extractVisibleProseFromTokens(tokens: ReadonlyArray<{ type: string; content?: string; children?: ReadonlyArray<any> | null }>): string {
    const parts: string[] = [];
    const suppressedBlockTags: string[] = [];
    const visitInline = (children: ReadonlyArray<any> | null | undefined) => {
        if (!Array.isArray(children)) return;
        const suppressedTags: string[] = [];
        const isSuppressed = () => suppressedBlockTags.length > 0 || suppressedTags.length > 0;
        for (const child of children) {
            if (!child) continue;
            switch (child.type) {
                case 'text':
                    if (!isSuppressed() && child.content) parts.push(child.content);
                    break;
                case 'image':
                    if (!isSuppressed()) {
                        if (Array.isArray(child.children) && child.children.length > 0) {
                            visitInline(child.children);
                        } else if (child.content) {
                            parts.push(child.content);
                        }
                    }
                    break;
                case 'html_inline': {
                    const raw = String(child.content || '').trim();
                    const openMatch = /^<\s*([a-z][a-z0-9-]*)(?=[\s/>])[^>]*>$/i.exec(raw);
                    const closeMatch = /^<\s*\/\s*([a-z][a-z0-9-]*)\s*>$/i.exec(raw);
                    if (openMatch && !/\/\s*>$/.test(raw)) {
                        const tag = openMatch[1].toLowerCase();
                        if (VOID_HTML_TAGS.has(tag)) {
                            if (!isSuppressed() && tag === 'img') {
                                const visible = extractVisibleTextFromHtmlSnippet(raw);
                                if (visible.trim()) parts.push(visible);
                            }
                        } else if (
                            NON_PROSE_HTML_TAGS.has(tag) ||
                            isAuthorHiddenInlineOpenTag(raw) ||
                            (suppressedTags.length > 0 && suppressedTags[suppressedTags.length - 1] === tag)
                        ) {
                            suppressedTags.push(tag);
                        }
                    } else if (closeMatch) {
                        const tag = closeMatch[1].toLowerCase();
                        let matchedInline = false;
                        for (let i = suppressedTags.length - 1; i >= 0; i--) {
                            if (suppressedTags[i] === tag) {
                                suppressedTags.splice(i);
                                matchedInline = true;
                                break;
                            }
                        }
                        if (!matchedInline) {
                            for (let i = suppressedBlockTags.length - 1; i >= 0; i--) {
                                if (suppressedBlockTags[i] === tag) {
                                    suppressedBlockTags.splice(i);
                                    break;
                                }
                            }
                        }
                    } else if (!isSuppressed() && /^<\s*img\b/i.test(raw)) {
                        const visible = extractVisibleTextFromHtmlSnippet(raw);
                        if (visible.trim()) parts.push(visible);
                    }
                    break;
                }
                case 'code_inline':
                case 'flux_math_inline':
                case 'flux_math_block':
                    break;
                default:
                    if (!isSuppressed() && Array.isArray(child.children) && child.children.length > 0) {
                        visitInline(child.children);
                    }
                    break;
            }
        }
    };
    for (const token of tokens) {
        if (token.type === 'inline') {
            visitInline(token.children);
        } else if (token.type === 'html_block' && token.content) {
            processHtmlBlockWithScope(token.content, suppressedBlockTags, parts);
        }
    }
    return parts.join(' ');
}

/**
 * Extracts visible prose from a mounted preview root (used for incremental Follow updates where
 * the full DOM is already committed — W16-11, W17-04, W18-10, W21-12, W22-38).
 * Excludes renderer-owned chrome (WeakSet-tracked controls, placeholders, diff markers, error notices),
 * author-hidden subtrees (including visibility:hidden quotes), and generated GitHub alert titles while
 * preserving genuine image `alt` text and renderer-collapsed visible blockquotes.
 */
export function extractVisibleProseFromElement(root: Element): string {
    const parts: string[] = [];
    const skipSelector = 'pre, code, script, style, noscript, template, svg, math, .flux-math, .flux-math-source, .mermaid, .vega-diagram, .graphviz-diagram, .typst-math-block, .typst-placeholder, .yaml-frontmatter, .front-matter-card, .markdown-alert-title, .diagram-tools, .mermaid-tools, .block-copy-tools, .selection-copy-tools, .error-feedback-controls, .diagram-action-error, .blockquote-placeholder, [data-flux-owned]';
    const isExcludedAncestor = (el: Element | null): boolean => {
        let cur: Element | null = el;
        while (cur && cur !== root) {
            if (
                cur.matches(skipSelector) ||
                isAuthorDisplayOrAttrHidden(cur) ||
                isRendererOwned(cur, 'ui-control') ||
                isRendererOwned(cur, 'blockquote-placeholder') ||
                isRendererOwned(cur, 'diff-marker') ||
                isRendererOwned(cur, 'error-node')
            ) {
                return true;
            }
            cur = cur.parentElement;
        }
        return false;
    };
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
    let node: Node | null;
    while ((node = walker.nextNode())) {
        if (node.nodeType === Node.ELEMENT_NODE) {
            const el = node as Element;
            if (
                el.tagName === 'IMG' &&
                !el.matches(skipSelector) &&
                !isAuthorDisplayOrAttrHidden(el) &&
                !isAuthorVisibilityHidden(el, root) &&
                !isRendererOwned(el, 'ui-control') &&
                !isExcludedAncestor(el.parentElement)
            ) {
                const alt = el.getAttribute('alt');
                if (alt) parts.push(alt);
            }
            continue;
        }
        const parent = node.parentElement;
        if (!parent || isExcludedAncestor(parent) || isAuthorVisibilityHidden(parent, root)) continue;
        if (node.nodeValue) parts.push(node.nodeValue);
    }
    return parts.join(' ');
}
