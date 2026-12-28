export type OwnedNodeCategory =
    | 'search-highlight'
    | 'math-search-highlight'
    | 'svg-search-highlight'
    | 'search-active'
    | 'error-node'
    | 'diagnostic-notice'
    | 'ui-control'
    | 'ui-wrapper'
    | 'overlay-shield'
    | 'blockquote-placeholder'
    | 'diff-marker'
    | 'diff-char-added'
    | 'diff-styled'
    | 'frontmatter-truncated'
    | 'frontmatter-card'
    | 'typst-placeholder'
    | 'alert-title'
    | 'rendered-root'
    | 'footnote-section'
    | 'footnote-item'
    | 'footnote-ref'
    | 'footnote-sep'
    | 'footnote-backref'
    | 'source-range';

const registries: Record<OwnedNodeCategory, WeakSet<Element>> = {
    'search-highlight': new WeakSet(),
    'math-search-highlight': new WeakSet(),
    'svg-search-highlight': new WeakSet(),
    'search-active': new WeakSet(),
    'error-node': new WeakSet(),
    'diagnostic-notice': new WeakSet(),
    'ui-control': new WeakSet(),
    'ui-wrapper': new WeakSet(),
    'overlay-shield': new WeakSet(),
    'blockquote-placeholder': new WeakSet(),
    'diff-marker': new WeakSet(),
    'diff-char-added': new WeakSet(),
    'diff-styled': new WeakSet(),
    'frontmatter-truncated': new WeakSet(),
    'frontmatter-card': new WeakSet(),
    'typst-placeholder': new WeakSet(),
    'alert-title': new WeakSet(),
    'rendered-root': new WeakSet(),
    'footnote-section': new WeakSet(),
    'footnote-item': new WeakSet(),
    'footnote-ref': new WeakSet(),
    'footnote-sep': new WeakSet(),
    'footnote-backref': new WeakSet(),
    'source-range': new WeakSet(),
};

export function markRendererOwned(element: Element, category: OwnedNodeCategory): void {
    registries[category].add(element);
}

export function unmarkRendererOwned(element: Element, category: OwnedNodeCategory): void {
    registries[category].delete(element);
}

export interface OwnedGitHubAlertInfo {
    type: string;
    customTitle?: string;
}

const ownedGitHubAlerts = new WeakMap<Element, OwnedGitHubAlertInfo>();

export function markOwnedGitHubAlert(element: Element, alertType: string, customTitle?: string): void {
    ownedGitHubAlerts.set(element, { type: alertType, customTitle });
}

export function ownedGitHubAlertType(element: Element): string | undefined {
    return ownedGitHubAlerts.get(element)?.type;
}

export function ownedGitHubAlertInfo(element: Element): OwnedGitHubAlertInfo | undefined {
    return ownedGitHubAlerts.get(element);
}

export function isRendererOwned(element: Element, category: OwnedNodeCategory): boolean {
    return registries[category].has(element);
}

/**
 * Clones `source` and returns a map from every cloned Element back to its original Element
 * so export cleanup can inspect WeakSet ownership without relying on document-controllable classes.
 */
export function cloneWithOriginMap(source: HTMLElement): { clone: HTMLElement; origins: WeakMap<Element, Element> } {
    const clone = source.cloneNode(true) as HTMLElement;
    const origins = new WeakMap<Element, Element>();
    const origStack: Element[] = [source];
    const cloneStack: Element[] = [clone];
    while (origStack.length && cloneStack.length) {
        const origEl = origStack.pop()!;
        const cloneEl = cloneStack.pop()!;
        origins.set(cloneEl, origEl);
        const origChildren = origEl.children;
        const cloneChildren = cloneEl.children;
        const len = Math.min(origChildren.length, cloneChildren.length);
        for (let i = len - 1; i >= 0; i--) {
            origStack.push(origChildren[i]);
            cloneStack.push(cloneChildren[i]);
        }
    }
    return { clone, origins };
}
