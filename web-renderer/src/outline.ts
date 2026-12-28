/**
 * Outline extraction module
 * Extracts heading structure from markdown-it tokens to build a table of contents
 */

const SHELL_RESERVED_IDS = new Set([
    'loading-status',
    'reading-controls',
    'reading-toolbar',
    'reading-status',
    'reading-navigation',
    'collapse-btn-container',
    'toc-button-container',
    'search-container',
    'reading-layout',
    'markdown-preview',
    'toc-container',
    'toc-navigation',
    'link-status-bar',
    'zoom-feedback',
    'diagram-focus',
    'help-overlay',
    'help-overlay-close',
    'help-cmd-hold-checkbox',
    'help-toast',
    'flux-link-open-failure-notice',
    'flux-math-styles',
    'hljs-override-theme',
]);

export function isShellReservedId(id: string): boolean {
    return SHELL_RESERVED_IDS.has(id.toLowerCase());
}

let clobberingNamesCache: Set<string> | null = null;
function getDOMClobberingNames(): Set<string> {
    if (clobberingNamesCache) return clobberingNamesCache;
    const names = new Set<string>([
        // Explicit fallback list matching DOMPurify's DOM-clobbering guard on document/form properties.
        'title', 'body', 'head', 'name', 'id', 'action', 'method', 'submit', 'reset', 'elements',
        'length', 'forms', 'images', 'links', 'scripts', 'embeds', 'plugins', 'anchors', 'applets',
        'cookie', 'domain', 'referrer', 'url', 'location', 'children', 'attributes', 'parentnode',
        'firstchild', 'lastchild', 'nextsibling', 'previoussibling', 'ownerdocument', 'nodename',
        'nodetype', 'nodevalue', 'textcontent', 'innerhtml', 'outerhtml', 'style', 'dataset',
        'implementation', 'documentelement', 'defaultview', 'activeelement', 'stylesheets',
        'scrollingelement', 'currentscript', 'compatmode', 'characterset', 'charset', 'contenttype',
        'doctype', 'dir', 'designmode', 'hidden', 'visibilitystate', 'readystate', 'lastmodified',
        'fonts', 'timeline', 'adoptedstylesheets', 'fullscreenenabled', 'fullscreenelement',
        'pointerlockelement', 'pictureinpictureelement', 'pictureinpictureenabled',
        'constructor', 'prototype', '__proto__', 'tostring', 'valueof', 'hasownproperty',
    ]);
    if (typeof document !== 'undefined') {
        for (let obj: object | null = document; obj && obj !== Object.prototype; obj = Object.getPrototypeOf(obj)) {
            for (const key of Object.getOwnPropertyNames(obj)) names.add(key.toLowerCase());
        }
    }
    if (typeof HTMLFormElement !== 'undefined' && HTMLFormElement.prototype) {
        for (let obj: object | null = HTMLFormElement.prototype; obj && obj !== Object.prototype; obj = Object.getPrototypeOf(obj)) {
            for (const key of Object.getOwnPropertyNames(obj)) names.add(key.toLowerCase());
        }
    }
    clobberingNamesCache = names;
    return names;
}

/**
 * Returns a DOMPurify-safe, shell-safe DOM `id` for a generated heading slug.
 * Slugs that would be stripped by DOMPurify's DOM-clobbering protection (such as
 * `title`, `body`, `name`) or collide with renderer shell IDs receive a stable `heading-` prefix,
 * while the original slug is preserved in `data-heading-slug` for anchor navigation.
 */
export function safeHeadingDomId(slug: string): string {
    const lower = slug.toLowerCase();
    if (SHELL_RESERVED_IDS.has(lower) || getDOMClobberingNames().has(lower)) {
        return `heading-${slug}`;
    }
    return slug;
}

/** Preserve existing nonempty anchors; give non-Latin-only titles a usable fallback. */
export function headingSlug(text: string): string {
    const legacy = text.toLowerCase().replace(/[^\w\u4e00-\u9fa5]+/g, '-').replace(/^-+|-+$/g, '');
    return legacy || text.toLowerCase().replace(/[^\p{L}\p{N}_]+/gu, '-').replace(/^-+|-+$/g, '') || 'section';
}

/**
 * Full Unicode-aware heading slug preserving accented Latin, Cyrillic, Greek, Arabic, and
 * mixed-script letters (e.g. `# Café` -> `café`, `# Глава 1` -> `глава-1`) for alias resolution
 * without changing existing DOM heading `id` values (R45 F-09).
 */
export function headingUnicodeSlug(text: string): string {
    return text
        .normalize('NFC')
        .toLowerCase()
        .replace(/[^\p{L}\p{M}\p{N}_]+/gu, '-')
        .replace(/^-+|-+$/g, '');
}

export interface HeadingNode {
    level: number;        // 1-6 for h1-h6
    text: string;         // Heading text content
    id: string;           // Anchor ID for navigation
    children: HeadingNode[];
}

/**
 * Builds a clean visible plain-text label from resolved markdown-it inline tokens so Contents
 * shows the same text as the rendered heading (keeping code, math, emoji, and image alt text
 * while excluding raw Markdown syntax and link URLs — W16-12).
 */
function plainTextFromInlineTokens(children: any[] | null | undefined): string {
    if (!Array.isArray(children) || children.length === 0) return '';
    let out = '';
    for (const child of children) {
        if (!child) continue;
        switch (child.type) {
            case 'text':
            case 'code_inline':
            case 'emoji':
                out += child.content || '';
                break;
            case 'flux_math_inline':
            case 'flux_math_block':
                out += child.meta?.raw ?? child.content ?? '';
                break;
            case 'image':
                out += plainTextFromInlineTokens(child.children) || child.content || '';
                break;
            case 'softbreak':
            case 'hardbreak':
                out += ' ';
                break;
            default:
                if (Array.isArray(child.children) && child.children.length > 0) {
                    out += plainTextFromInlineTokens(child.children);
                }
                break;
        }
    }
    return out;
}

/**
 * Extract headings from markdown-it tokens
 * @param tokens - Parsed markdown-it tokens
 * @returns Flat array of heading nodes
 */
export function extractHeadings(tokens: any[]): HeadingNode[] {
    const headings: HeadingNode[] = [];
    
    for (let i = 0; i < tokens.length; i++) {
        const token = tokens[i];
        
        if (token.type === 'heading_open') {
            const level = parseInt(token.tag.substring(1)); // h1 -> 1, h2 -> 2, etc.
            
            // Find the inline token that contains the text
            const inlineToken = tokens[i + 1];
            let text = '';
            if (inlineToken && inlineToken.type === 'inline') {
                const resolved = plainTextFromInlineTokens(inlineToken.children).replace(/\s+/g, ' ').trim();
                text = resolved || inlineToken.content;
            }
            
            // Find the id attribute set by markdown-it-anchor
            let id = '';
            if (token.attrs) {
                const idAttr = token.attrs.find((attr: [string, string]) => attr[0] === 'id');
                if (idAttr) {
                    id = idAttr[1];
                }
            }
            
            // If no id found, generate one (fallback)
            if (!id) {
                id = headingSlug(text);
            }
            
            headings.push({
                level,
                text,
                id,
                children: []
            });
        }
    }
    
    return headings;
}

/**
 * Build hierarchical tree structure from flat heading list
 * @param headings - Flat array of headings
 * @returns Root-level headings with nested children
 */
export function buildHeadingTree(headings: HeadingNode[]): HeadingNode[] {
    if (headings.length === 0) return [];
    
    const root: HeadingNode[] = [];
    const stack: HeadingNode[] = [];
    
    for (const heading of headings) {
        // Pop from stack until we find a valid parent (lower level number)
        while (stack.length > 0 && stack[stack.length - 1].level >= heading.level) {
            stack.pop();
        }
        
        if (stack.length === 0) {
            // Top-level heading
            root.push(heading);
        } else {
            // Nested heading - add to parent's children
            stack[stack.length - 1].children.push(heading);
        }
        
        stack.push(heading);
    }
    
    return root;
}

/**
 * Extract and build complete outline structure from markdown content
 * @param markdownIt - Configured markdown-it instance
 * @param content - Markdown source text
 * @returns Hierarchical heading tree
 */
export function extractOutline(markdownIt: any, content: string): HeadingNode[] {
    const tokens = markdownIt.parse(content, {});
    const flatHeadings = extractHeadings(tokens);
    return buildHeadingTree(flatHeadings);
}
