import { originalDiagramSource } from './diagram-source-store';
import { originalMathSource } from './math-source-store';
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

interface HtmlScopeEntry {
    tag: string;
    hardHidden: boolean;
    visibility: 'inherit' | 'hidden' | 'visible';
    closedDetails?: boolean;
    seenFirstSummary?: boolean;
    revealsClosedDetails?: boolean;
}

function inspectHtmlOpenTag(
    rawTag: string,
    tagName: string
): { hardHidden: boolean; visibility: 'inherit' | 'hidden' | 'visible'; detailsOpen: boolean } {
    if (NON_PROSE_HTML_TAGS.has(tagName)) {
        return { hardHidden: true, visibility: 'inherit', detailsOpen: false };
    }
    if (typeof document !== 'undefined') {
        const tpl = document.createElement('template');
        tpl.innerHTML = rawTag;
        const el = tpl.content.firstElementChild;
        if (el) {
            const hardHidden = isAuthorDisplayOrAttrHidden(el);
            const vis = (el as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
            const visibility: 'inherit' | 'hidden' | 'visible' =
                vis === 'visible' ? 'visible' : (vis === 'hidden' || vis === 'collapse') ? 'hidden' : 'inherit';
            return { hardHidden, visibility, detailsOpen: tagName === 'details' && el.hasAttribute('open') };
        }
    }
    const hasHiddenAttr = /\bhidden(?=\s|=|\/|>)/i.test(rawTag);
    const detailsOpen = tagName === 'details' && /\bopen(?=\s|=|\/|>)/i.test(rawTag);
    const styleMatch = /\bstyle\s*=\s*(?:"([^"]*)"|'([^']*)')/i.exec(rawTag);
    const styleText = styleMatch ? (styleMatch[1] ?? styleMatch[2] ?? '') : '';
    const hasDisplayNone = /(?:^|;)\s*display\s*:\s*none\s*(?:!important)?\s*(?:;|$)/i.test(styleText);
    const visMatches = Array.from(styleText.matchAll(/(?:^|;)\s*visibility\s*:\s*(visible|hidden|collapse)\s*(?:!important)?\s*(?=;|$)/gi));
    const lastVis = visMatches.length ? visMatches[visMatches.length - 1][1].toLowerCase() : '';
    const visibility: 'inherit' | 'hidden' | 'visible' =
        lastVis === 'visible' ? 'visible' : (lastVis === 'hidden' || lastVis === 'collapse') ? 'hidden' : 'inherit';
    return { hardHidden: hasHiddenAttr || hasDisplayNone, visibility, detailsOpen };
}

function pushHtmlScopeEntry(
    targetStack: HtmlScopeEntry[],
    immediateParent: HtmlScopeEntry | undefined,
    tag: string,
    info: { hardHidden: boolean; visibility: 'inherit' | 'hidden' | 'visible'; detailsOpen: boolean }
): void {
    // W30-10: Inside a closed `<details>`, only its first direct `<summary>` child is visible.
    if (tag === 'summary' && immediateParent?.closedDetails && !immediateParent.seenFirstSummary) {
        immediateParent.seenFirstSummary = true;
        targetStack.push({
            tag,
            hardHidden: info.hardHidden,
            visibility: info.visibility,
            revealsClosedDetails: true,
        });
        return;
    }
    targetStack.push({
        tag,
        hardHidden: info.hardHidden,
        visibility: info.visibility,
        closedDetails: tag === 'details' && !info.detailsOpen,
    });
}

function isScopeStackVisible(
    blockStack: readonly HtmlScopeEntry[],
    inlineStack: readonly HtmlScopeEntry[] = []
): boolean {
    const combinedLen = blockStack.length + inlineStack.length;
    const at = (idx: number): HtmlScopeEntry =>
        idx < blockStack.length ? blockStack[idx] : inlineStack[idx - blockStack.length];
    for (let i = 0; i < combinedLen; i++) {
        const entry = at(i);
        if (entry.hardHidden) return false;
        if (entry.closedDetails) {
            if (i + 1 >= combinedLen || !at(i + 1).revealsClosedDetails) {
                return false;
            }
        }
    }
    // Mirror DOM `isAuthorVisibilityHidden`: nearer explicit `visibility: visible` overrides
    // ancestor `visibility: hidden`/`collapse`, while `display: none`/`hidden` cannot be overridden (W23-17).
    for (let i = combinedLen - 1; i >= 0; i--) {
        const entry = at(i);
        if (entry.visibility === 'visible') return true;
        if (entry.visibility === 'hidden') return false;
    }
    return true;
}

function extractVisibleTextFromHtmlSnippet(html: string, inheritedVisibilityHidden = false): string {
    if (!html || !html.trim()) return '';
    if (typeof document !== 'undefined') {
        const tpl = document.createElement('template');
        tpl.innerHTML = html;
        const parts: string[] = [];
        const walk = (node: Node, visHidden: boolean) => {
            if (node.nodeType === Node.TEXT_NODE) {
                if (!visHidden && node.nodeValue) parts.push(node.nodeValue);
                return;
            }
            if (node.nodeType === Node.ELEMENT_NODE) {
                const el = node as Element;
                const tag = el.tagName.toLowerCase();
                if (NON_PROSE_HTML_TAGS.has(tag)) return;
                if (isAuthorDisplayOrAttrHidden(el)) return;
                const inlineVis = (el as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
                const nextVisHidden = inlineVis === 'visible'
                    ? false
                    : (inlineVis === 'hidden' || inlineVis === 'collapse') ? true : visHidden;
                // Count raw HTML <img alt="..."> identically to Markdown ![alt] and mounted DOM (W19-08).
                if (tag === 'img') {
                    if (!nextVisHidden) {
                        const alt = el.getAttribute('alt');
                        if (alt) parts.push(alt);
                    }
                    return;
                }
                for (const child of Array.from(el.childNodes)) walk(child, nextVisHidden);
            }
        };
        for (const child of Array.from(tpl.content.childNodes)) walk(child, inheritedVisibilityHidden);
        return parts.join(' ');
    }
    return inheritedVisibilityHidden ? '' : html.replace(/<[^>]+>/g, ' ');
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
 * Quote-aware HTML tag end scanner starting at `<` (W24-06).
 * Ignores `>` inside single- or double-quoted attribute values so `<div title="x > y">`
 * is tokenized as one complete tag without leaking attribute text into visible prose.
 */
function findHtmlTagEnd(html: string, start: number): number {
    let quote: '"' | "'" | null = null;
    for (let i = start + 1; i < html.length; i++) {
        const ch = html[i];
        if (quote !== null) {
            if (ch === quote) quote = null;
            continue;
        }
        if (ch === '"' || ch === "'") {
            quote = ch;
            continue;
        }
        if (ch === '>') {
            return i;
        }
    }
    return -1;
}

/**
 * Processes an `html_block` token while maintaining cross-block scope for both hard exclusions
 * (`display:none`, `[hidden]`, non-prose tags) and overridable `visibility` so split containers
 * match the mounted DOM walker identically (W22-07, W23-17, W24-06).
 */
function processHtmlBlockWithScope(html: string, blockStack: HtmlScopeEntry[], parts: string[]): void {
    let pos = 0;
    let textStart = 0;
    const len = html.length;
    const flushText = (end: number) => {
        if (end > textStart && isScopeStackVisible(blockStack)) {
            const textChunk = decodeHtmlFragmentText(html.slice(textStart, end));
            if (textChunk.trim()) parts.push(textChunk);
        }
    };

    while (pos < len) {
        const lt = html.indexOf('<', pos);
        if (lt < 0) break;

        // HTML comment `<!-- ... -->`
        if (html.startsWith('<!--', lt)) {
            const commentEnd = html.indexOf('-->', lt + 4);
            flushText(lt);
            pos = commentEnd >= 0 ? commentEnd + 3 : len;
            textStart = pos;
            continue;
        }

        const afterLt = html.slice(lt + 1);
        const closeHead = /^\s*\/\s*([a-z][a-z0-9-]*)\s*>/i.exec(afterLt);
        if (closeHead) {
            flushText(lt);
            const tag = closeHead[1].toLowerCase();
            for (let i = blockStack.length - 1; i >= 0; i--) {
                if (blockStack[i].tag === tag) {
                    blockStack.splice(i);
                    break;
                }
            }
            pos = lt + 1 + closeHead[0].length;
            textStart = pos;
            continue;
        }

        const openHead = /^\s*([a-z][a-z0-9-]*)(?=[\s/>])/i.exec(afterLt);
        if (openHead) {
            const tagEnd = findHtmlTagEnd(html, lt);
            if (tagEnd >= 0) {
                flushText(lt);
                const rawTag = html.slice(lt, tagEnd + 1);
                const tag = openHead[1].toLowerCase();
                const selfClosing = /\/\s*>$/.test(rawTag);
                const info = inspectHtmlOpenTag(rawTag, tag);
                if (VOID_HTML_TAGS.has(tag) || selfClosing) {
                    if (tag === 'img' && !info.hardHidden) {
                        const imgStack = info.visibility === 'inherit'
                            ? blockStack
                            : [...blockStack, { tag, hardHidden: false, visibility: info.visibility }];
                        if (isScopeStackVisible(imgStack)) {
                            const altText = extractVisibleTextFromHtmlSnippet(rawTag, false);
                            if (altText.trim()) parts.push(altText);
                        }
                    }
                } else {
                    pushHtmlScopeEntry(blockStack, blockStack[blockStack.length - 1], tag, info);
                }
                pos = tagEnd + 1;
                textStart = pos;
                continue;
            }
        }

        pos = lt + 1;
    }

    flushText(len);
}

const imageAltProseByElement = new WeakMap<Element, string>();

/** Records the token-derived visible prose label for a Markdown-generated `<img>` element (R44 F-16). */
export function rememberImageAltProse(el: Element, prose: string): void {
    imageAltProseByElement.set(el, prose);
}

/**
 * Extracts visible prose from a Markdown image token's inline children once so full-render token
 * detection and incremental Follow DOM detection agree identically, omitting raw HTML tag names
 * (`![<strong>مرحبا</strong>](img.png)`) while preserving literal escaped angle-bracket text (R44 F-16).
 */
export function extractVisibleImageAltProseFromTokens(children: ReadonlyArray<any> | null | undefined): string {
    if (!Array.isArray(children) || children.length === 0) return '';
    const parts: string[] = [];
    const visit = (list: ReadonlyArray<any>): void => {
        for (const child of list) {
            if (!child) continue;
            switch (child.type) {
                case 'text':
                case 'text_special':
                    if (child.content) parts.push(String(child.content));
                    break;
                case 'softbreak':
                case 'hardbreak':
                    parts.push(' ');
                    break;
                case 'html_inline':
                case 'code_inline':
                case 'flux_math_inline':
                case 'flux_math_block':
                case 'flux_mathml_inline':
                    break;
                default:
                    if (Array.isArray(child.children) && child.children.length > 0) {
                        visit(child.children);
                    }
                    break;
            }
        }
    };
    visit(children);
    return parts.join('');
}

/**
 * Extracts visible prose from parsed markdown-it tokens (keeping link labels and image alt text,
 * excluding hidden link/image destinations, Markdown syntax, code blocks/spans, math, and
 * author-hidden HTML subtrees — including split multi-block HTML containers and overridable
 * `visibility:hidden` -> `visibility:visible` overrides — W16-11, W21-12, W22-07, W23-17, R44 F-16).
 */
export function extractVisibleProseFromTokens(tokens: ReadonlyArray<{ type: string; content?: string; children?: ReadonlyArray<any> | null }>): string {
    const parts: string[] = [];
    const blockStack: HtmlScopeEntry[] = [];
    const visitInline = (children: ReadonlyArray<any> | null | undefined) => {
        if (!Array.isArray(children)) return;
        const inlineStack: HtmlScopeEntry[] = [];
        const isVisible = () => isScopeStackVisible(blockStack, inlineStack);
        for (const child of children) {
            if (!child) continue;
            switch (child.type) {
                case 'text':
                case 'text_special':
                    if (isVisible() && child.content) parts.push(child.content);
                    break;
                case 'image':
                    if (isVisible()) {
                        if (Array.isArray(child.children) && child.children.length > 0) {
                            const altProse = extractVisibleImageAltProseFromTokens(child.children);
                            if (altProse) parts.push(altProse);
                        } else if (child.content) {
                            parts.push(child.content);
                        }
                    }
                    break;
                case 'html_inline': {
                    const raw = String(child.content || '').trim();
                    const openHead = /^<\s*([a-z][a-z0-9-]*)(?=[\s/>])/i.exec(raw);
                    const isCompleteOpenTag = !!openHead && findHtmlTagEnd(raw, 0) === raw.length - 1;
                    const closeMatch = /^<\s*\/\s*([a-z][a-z0-9-]*)\s*>$/i.exec(raw);
                    if (isCompleteOpenTag && openHead && !/\/\s*>$/.test(raw)) {
                        const tag = openHead[1].toLowerCase();
                        const info = inspectHtmlOpenTag(raw, tag);
                        if (VOID_HTML_TAGS.has(tag)) {
                            if (tag === 'img' && !info.hardHidden) {
                                const imgInline = info.visibility === 'inherit'
                                    ? inlineStack
                                    : [...inlineStack, { tag, hardHidden: false, visibility: info.visibility }];
                                if (isScopeStackVisible(blockStack, imgInline)) {
                                    const visible = extractVisibleTextFromHtmlSnippet(raw, false);
                                    if (visible.trim()) parts.push(visible);
                                }
                            }
                        } else {
                            const parentEntry = inlineStack.length > 0
                                ? inlineStack[inlineStack.length - 1]
                                : blockStack[blockStack.length - 1];
                            pushHtmlScopeEntry(inlineStack, parentEntry, tag, info);
                        }
                    } else if (closeMatch) {
                        const tag = closeMatch[1].toLowerCase();
                        let matchedInline = false;
                        for (let i = inlineStack.length - 1; i >= 0; i--) {
                            if (inlineStack[i].tag === tag) {
                                inlineStack.splice(i);
                                matchedInline = true;
                                break;
                            }
                        }
                        if (!matchedInline) {
                            for (let i = blockStack.length - 1; i >= 0; i--) {
                                if (blockStack[i].tag === tag) {
                                    blockStack.splice(i);
                                    break;
                                }
                            }
                        }
                    } else if (/^<\s*img\b/i.test(raw)) {
                        const info = inspectHtmlOpenTag(raw, 'img');
                        if (!info.hardHidden) {
                            const imgInline = info.visibility === 'inherit'
                                ? inlineStack
                                : [...inlineStack, { tag: 'img', hardHidden: false, visibility: info.visibility }];
                            if (isScopeStackVisible(blockStack, imgInline)) {
                                const visible = extractVisibleTextFromHtmlSnippet(raw, false);
                                if (visible.trim()) parts.push(visible);
                            }
                        }
                    }
                    break;
                }
                case 'code_inline':
                case 'flux_math_inline':
                case 'flux_math_block':
                    break;
                default:
                    if (isVisible() && Array.isArray(child.children) && child.children.length > 0) {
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
            processHtmlBlockWithScope(token.content, blockStack, parts);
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
    // Exclude generated diagram/Typst hosts, generated math containers, generated front-matter
    // cards, generated GitHub alert titles, and renderer chrome ONLY via WeakMap/WeakSet ownership
    // (never unowned class names or document-controllable attributes like `[data-flux-owned]`) so
    // authored prose matches `extractVisibleProseFromTokens` across Follow appends (W25-15..W35-15, WR-07).
    const skipSelector = 'pre, code, script, style, noscript, template, svg, math';
    const isExcludedAncestor = (el: Element | null): boolean => {
        let cur: Element | null = el;
        while (cur && cur !== root) {
            if (
                cur.matches(skipSelector) ||
                originalMathSource(cur) !== undefined ||
                originalDiagramSource(cur) !== undefined ||
                isRendererOwned(cur, 'frontmatter-card') ||
                isRendererOwned(cur, 'frontmatter-truncated') ||
                isRendererOwned(cur, 'typst-placeholder') ||
                isRendererOwned(cur, 'alert-title') ||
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
                !isExcludedAncestor(el.parentElement) &&
                !isInsideClosedDetailsBody(el)
            ) {
                const alt = imageAltProseByElement.has(el)
                    ? imageAltProseByElement.get(el)
                    : el.getAttribute('alt');
                if (alt) parts.push(alt);
            }
            continue;
        }
        const parent = node.parentElement;
        if (!parent || isExcludedAncestor(parent) || isAuthorVisibilityHidden(parent, root) || isInsideClosedDetailsBody(node)) continue;
        if (node.nodeValue) parts.push(node.nodeValue);
    }
    return parts.join(' ');
}
