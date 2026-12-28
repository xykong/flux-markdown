import { isRendererCollapsedQuote, originalDisplayForCollapsedQuote } from './blockquote-collapse';

export function parseInlineStyleDeclaration(attr: string | null, property: 'display' | 'visibility'): string {
    if (!attr) return '';
    const cleaned = attr.replace(/\/\*[\s\S]*?\*\//g, '');
    let result = '';
    for (const part of cleaned.split(';')) {
        const colon = part.indexOf(':');
        if (colon < 0) continue;
        const prop = part.slice(0, colon).trim().toLowerCase();
        if (prop !== property) continue;
        const val = part.slice(colon + 1).replace(/!important\s*$/i, '').trim().toLowerCase();
        if (val) result = val;
    }
    return result;
}

/**
 * Checks whether `el` is permanently hidden by author markup (`[hidden]`, optional
 * `aria-hidden="true"` outside MathJax containers, author `display: none`, or effective
 * `visibility: hidden`/`collapse` without a nearer `visibility: visible` override) up to
 * `boundary` (exclusive).
 *
 * Intentionally returns `false` for revealable UI containers:
 * - Renderer-collapsed blockquotes (checks the quote's preserved original display instead)
 * - Closed `<details>` bodies (which the reader can open or reveal via navigation/search)
 */
export function isAuthorHiddenElement(
    el: Element | null,
    boundary?: Element | null,
    options?: { includeAriaHidden?: boolean }
): boolean {
    if (!el) return false;
    const includeAriaHidden = options?.includeAriaHidden === true;
    let cur: Element | null = el;
    let resolvedVisibility: 'visible' | 'hidden' | null = null;

    while (cur && cur !== boundary) {
        if (cur.hasAttribute('hidden')) return true;
        if (includeAriaHidden && cur.getAttribute('aria-hidden') === 'true' && !cur.closest('mjx-container')) {
            return true;
        }
        const styleObj = (cur as HTMLElement | SVGElement).style;
        const inlineDisplay = styleObj
            ? (styleObj.display?.trim().toLowerCase() || '')
            : parseInlineStyleDeclaration(cur.getAttribute('style'), 'display');
        const collapsedQuote = isRendererCollapsedQuote(cur);
        let computed: CSSStyleDeclaration | null | undefined;
        const getComputed = (): CSSStyleDeclaration | null => {
            if (computed !== undefined) return computed;
            if (!cur || !cur.isConnected || typeof getComputedStyle !== 'function') {
                computed = null;
                return null;
            }
            try {
                computed = getComputedStyle(cur);
            } catch {
                computed = null;
            }
            return computed;
        };
        let effectiveDisplay = collapsedQuote
            ? (originalDisplayForCollapsedQuote(cur) ?? '').trim().toLowerCase()
            : inlineDisplay;
        if (!effectiveDisplay && !collapsedQuote) {
            effectiveDisplay = getComputed()?.display.trim().toLowerCase() || '';
        }
        if (effectiveDisplay === 'none') return true;

        if (resolvedVisibility === null) {
            let vis = styleObj
                ? (styleObj.visibility?.trim().toLowerCase() || '')
                : parseInlineStyleDeclaration(cur.getAttribute('style'), 'visibility');
            if (!vis && (cur.namespaceURI === 'http://www.w3.org/2000/svg' || !!cur.closest('svg'))) {
                vis = (cur.getAttribute('visibility') || '').trim().toLowerCase();
            }
            if (!vis) {
                const compVis = getComputed()?.visibility.trim().toLowerCase() || '';
                if (compVis === 'hidden' || compVis === 'collapse') {
                    vis = compVis;
                }
            }
            if (vis === 'visible') {
                resolvedVisibility = 'visible';
            } else if (vis === 'hidden' || vis === 'collapse') {
                resolvedVisibility = 'hidden';
            }
        }
        cur = cur.parentElement;
    }
    return resolvedVisibility === 'hidden';
}

/**
 * Returns true when an ancestor above `el` (up to `boundary`) has CSS `visibility: hidden` or
 * `collapse` so controls mounted next to a `visibility: visible` override must also assert
 * `visibility: visible` to stay reachable.
 */
export function hasVisibilityHiddenAncestor(el: Element | null, boundary?: Element | null): boolean {
    let cur: Element | null = el?.parentElement ?? null;
    while (cur && cur !== boundary) {
        const styleObj = (cur as HTMLElement | SVGElement).style;
        const inlineVis = styleObj
            ? (styleObj.visibility?.trim().toLowerCase() || '')
            : parseInlineStyleDeclaration(cur.getAttribute('style'), 'visibility');
        if (inlineVis === 'visible') return false;
        if (inlineVis === 'hidden' || inlineVis === 'collapse') return true;
        if (cur.isConnected && typeof getComputedStyle === 'function') {
            try {
                const compVis = getComputedStyle(cur).visibility.trim().toLowerCase();
                if (compVis === 'hidden' || compVis === 'collapse') return true;
            } catch {
                // Ignore style computation errors.
            }
        }
        cur = cur.parentElement;
    }
    return false;
}
