import { isRendererOwned } from './renderer-owned';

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

/**
 * Extracts visible prose from parsed markdown-it tokens (keeping link labels and image alt text,
 * excluding hidden link/image destinations, Markdown syntax, code blocks/spans, and math — W16-11).
 */
export function extractVisibleProseFromTokens(tokens: ReadonlyArray<{ type: string; content?: string; children?: ReadonlyArray<any> | null }>): string {
    const parts: string[] = [];
    const visitInline = (children: ReadonlyArray<any> | null | undefined) => {
        if (!Array.isArray(children)) return;
        let suppressedTagDepth = 0;
        for (const child of children) {
            if (!child) continue;
            switch (child.type) {
                case 'text':
                    if (suppressedTagDepth === 0 && child.content) parts.push(child.content);
                    break;
                case 'image':
                    if (suppressedTagDepth === 0) {
                        if (Array.isArray(child.children) && child.children.length > 0) {
                            visitInline(child.children);
                        } else if (child.content) {
                            parts.push(child.content);
                        }
                    }
                    break;
                case 'html_inline': {
                    const raw = String(child.content || '').trim();
                    const openMatch = /^<\s*(code|pre|script|style|svg|math|noscript|template)\b[^>]*>$/i.exec(raw);
                    const closeMatch = /^<\s*\/\s*(code|pre|script|style|svg|math|noscript|template)\s*>$/i.exec(raw);
                    if (openMatch && !/\/\s*>$/.test(raw)) suppressedTagDepth++;
                    else if (closeMatch && suppressedTagDepth > 0) suppressedTagDepth--;
                    else if (suppressedTagDepth === 0 && /^<\s*img\b/i.test(raw)) {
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
                    if (Array.isArray(child.children) && child.children.length > 0) {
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
            const visible = extractVisibleTextFromHtmlSnippet(token.content);
            if (visible.trim()) parts.push(visible);
        }
    }
    return parts.join(' ');
}

/**
 * Extracts visible prose from a mounted preview root (used for incremental Follow updates where
 * the full DOM is already committed — W16-11, W17-04, W18-10).
 * Excludes renderer-owned chrome (WeakSet-tracked controls, placeholders, diff markers, error notices)
 * and generated GitHub alert titles while preserving genuine image `alt` text so incremental Follow
 * agrees with full-token RTL detection.
 */
export function extractVisibleProseFromElement(root: Element): string {
    const parts: string[] = [];
    const skipSelector = 'pre, code, script, style, noscript, template, svg, math, .flux-math, .flux-math-source, .mermaid, .vega-diagram, .graphviz-diagram, .typst-math-block, .typst-placeholder, .yaml-frontmatter, .front-matter-card, .markdown-alert-title, .diagram-tools, .mermaid-tools, .block-copy-tools, .selection-copy-tools, .error-feedback-controls, .diagram-action-error, .blockquote-placeholder, [data-flux-owned]';
    const isExcludedAncestor = (el: Element | null): boolean => {
        let cur: Element | null = el;
        while (cur && cur !== root) {
            if (
                cur.matches(skipSelector) ||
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
            // Count authored <img alt="..."> identically for loaded AND failed images (which carry
            // `error-node` for recovery controls) while still excluding UI controls and images nested
            // inside generated error notices or skipped containers (W20-11).
            if (
                el.tagName === 'IMG' &&
                !el.matches(skipSelector) &&
                !isRendererOwned(el, 'ui-control') &&
                !isExcludedAncestor(el.parentElement)
            ) {
                const alt = el.getAttribute('alt');
                if (alt) parts.push(alt);
            }
            continue;
        }
        const parent = node.parentElement;
        if (!parent || isExcludedAncestor(parent)) continue;
        if (node.nodeValue) parts.push(node.nodeValue);
    }
    return parts.join(' ');
}
