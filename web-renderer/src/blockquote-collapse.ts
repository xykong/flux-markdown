import { readingLabels, updateReadingControlsLayout, shellElementById } from './reading-controls';
import { currentRendererLanguage, type SupportedLanguage } from './renderer-strings';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';

const expandOneLabels: Record<SupportedLanguage, string> = {
    en: 'Expand quote',
    zh: '展开引用块',
    de: 'Zitat ausklappen',
    fr: 'Déplier la citation',
    es: 'Expandir cita',
    ar: 'توسيع الاقتباس',
};

interface CollapsedRecord {
    placeholder: HTMLButtonElement;
    prevDisplay: string;
    owner: BlockquoteCollapse;
}

const collapsedByTarget = new WeakMap<HTMLElement, CollapsedRecord>();
let manualBlockquoteToggleRevision = 0;
export function getBlockquoteManualToggleRevision(): number {
    return manualBlockquoteToggleRevision;
}

/**
 * Expands a blockquote collapsed by `BlockquoteCollapse` without mutating author-hidden quotes.
 * Pass `{ focus: false }` for programmatic reveals such as Find-in-Page so focus stays in the search input.
 */
export function expandCollapsedQuote(target: HTMLElement, options: { focus?: boolean } = {}): boolean {
    const record = collapsedByTarget.get(target);
    if (!record) return false;
    record.owner.expandQuote(target, options);
    return true;
}

export function isRendererCollapsedQuote(target: Element): boolean {
    return target instanceof HTMLElement && collapsedByTarget.has(target);
}

export function collapsedPlaceholderForQuote(target: Element): HTMLButtonElement | undefined {
    return target instanceof HTMLElement ? collapsedByTarget.get(target)?.placeholder : undefined;
}

/**
 * Walks up from `target` to `root` and returns the placeholder for the outermost
 * renderer-collapsed blockquote covering `target` (W21-10).
 */
export function outermostCollapsedPlaceholderForElement(target: Element, root: Element): HTMLButtonElement | undefined {
    let outermost: HTMLButtonElement | undefined;
    let cur: Element | null = target;
    while (cur && cur !== root) {
        const placeholder = collapsedPlaceholderForQuote(cur);
        if (placeholder && placeholder.parentNode === cur.parentNode) {
            outermost = placeholder;
        }
        cur = cur.parentElement;
    }
    return outermost;
}

export function originalDisplayForCollapsedQuote(target: Element): string | undefined {
    return target instanceof HTMLElement ? collapsedByTarget.get(target)?.prevDisplay : undefined;
}

/**
 * Checks whether an element (or an enclosing ancestor up to `boundary`) is hidden by author
 * markup (`hidden`, `display:none`, or CSS `visibility:hidden`/`collapse` unless overridden by
 * `visibility:visible` on a nearer node), keeping renderer-applied collapse display separate
 * from author visibility (W22-38).
 */
export function isAuthorHiddenQuoteElement(el: Element, boundary?: Element | null): boolean {
    let cur: Element | null = el;
    let resolvedVisibility: string | null = null;
    while (cur && cur !== boundary) {
        if (cur.hasAttribute('hidden')) return true;
        const collapsedRecord = cur instanceof HTMLElement ? collapsedByTarget.get(cur) : undefined;
        const inlineDisplay = (cur as HTMLElement).style?.display?.trim().toLowerCase() || '';
        const effectiveDisplay = collapsedRecord
            ? collapsedRecord.prevDisplay.trim().toLowerCase()
            : inlineDisplay;
        if (effectiveDisplay === 'none') return true;
        if (resolvedVisibility === null) {
            const inlineVis = (cur as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
            if (inlineVis === 'visible') {
                resolvedVisibility = 'visible';
            } else if (inlineVis === 'hidden' || inlineVis === 'collapse') {
                resolvedVisibility = inlineVis;
            }
        }
        cur = cur.parentElement;
    }
    return resolvedVisibility === 'hidden' || resolvedVisibility === 'collapse';
}

/**
 * Reveals any collapsed `<details>` or renderer-collapsed blockquote ancestors of `target`
 * without overriding author-hidden elements (`hidden` or author `display:none`).
 */
export function revealCollapsedAncestors(target: Element, options: { focus?: boolean } = {}): void {
    const root = shellElementById('markdown-preview');
    let cur: HTMLElement | null = target instanceof HTMLElement ? target : target.parentElement;
    let changed = false;
    while (cur && cur !== root) {
        // A closed `<details>` element itself (and its first direct `<summary>`) is already visible;
        // open it ONLY when the requested target lies inside its concealed body (W29-16).
        if (cur !== target && cur.tagName === 'DETAILS' && !(cur as HTMLDetailsElement).open) {
            const summary = cur.querySelector(':scope > summary');
            if (!summary || !summary.contains(target)) {
                (cur as HTMLDetailsElement).open = true;
                changed = true;
            }
        }
        if (cur.matches('blockquote, .markdown-alert') && cur.style.display === 'none') {
            if (expandCollapsedQuote(cur, options)) {
                changed = true;
            } else {
                const placeholder = cur.previousElementSibling;
                if (placeholder?.classList.contains('blockquote-placeholder') && isRendererOwned(placeholder, 'blockquote-placeholder')) {
                    cur.style.display = '';
                    cur.removeAttribute('data-flux-collapsed');
                    placeholder.remove();
                    changed = true;
                }
            }
        }
        cur = cur.parentElement;
    }
    if (changed) {
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
    }
}

export class BlockquoteCollapse {
    private container: HTMLElement;
    private preview: HTMLElement;
    private collapsed: boolean = false;
    private button: HTMLButtonElement;
    private ownedRecords = new Map<HTMLElement, CollapsedRecord>();
    private trackedTargets = new Set<HTMLElement>();

    constructor(containerId: string, previewId: string) {
        const containerEl = shellElementById(containerId);
        if (!containerEl) {
            throw new Error(`BlockquoteCollapse: container element not found: ${containerId}`);
        }
        const previewEl = shellElementById(previewId);
        if (!previewEl) {
            throw new Error(`BlockquoteCollapse: preview element not found: ${previewId}`);
        }
        this.container = containerEl;
        this.preview = previewEl;
        this.button = this.createButton();
        this.container.appendChild(this.button);
    }

    private createButton(): HTMLButtonElement {
        const button = document.createElement('button');
        button.type = 'button';
        button.className = 'blockquote-collapse-toggle reading-tool-button';
        button.setAttribute('aria-label', readingLabels().collapse);
        button.textContent = readingLabels().collapse;
        button.addEventListener('click', () => this.toggle());
        return button;
    }

    setInitialState(collapsed: boolean): void {
        this.collapsed = collapsed;
        this.trackedTargets.clear();
        for (const el of this.targets()) {
            this.trackedTargets.add(el);
        }
        this.applyState();
    }

    /**
     * Synchronizes newly appended blockquotes during incremental Follow updates without overriding
     * explicit per-quote expand/collapse choices on surviving nodes (W17-05).
     */
    syncIncremental(defaultCollapsed: boolean): void {
        this.pruneOrphans();
        const allTargets = this.targets();
        for (const el of allTargets) {
            if (this.trackedTargets.has(el)) continue;
            this.trackedTargets.add(el);
            if (defaultCollapsed && !this.ownedRecords.has(el) && !isAuthorHiddenQuoteElement(el, this.preview)) {
                this.collapseTarget(el);
            }
        }
        const visibleTargets = allTargets.filter(el =>
            (this.ownedRecords.has(el) && !isAuthorHiddenQuoteElement(el, this.preview))
            || !isAuthorHiddenQuoteElement(el, this.preview)
        );
        this.container.hidden = visibleTargets.length === 0 || document.documentElement.dataset.context === 'finder';
        this.syncAggregateButtonState();
        updateReadingControlsLayout();
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
    }

    toggle(): void {
        manualBlockquoteToggleRevision++;
        this.collapsed = !this.collapsed;
        this.applyState();
    }

    isCollapsed(): boolean {
        return this.collapsed;
    }

    /** Releases all owned quote references and hides the toggle control (used on surface reset / TSV source). */
    reset(): void {
        for (const [target, record] of Array.from(this.ownedRecords.entries())) {
            unmarkRendererOwned(record.placeholder, 'blockquote-placeholder');
            record.placeholder.remove();
            collapsedByTarget.delete(target);
            this.ownedRecords.delete(target);
        }
        this.collapsed = false;
        this.trackedTargets.clear();
        const labels = readingLabels();
        this.button.setAttribute('aria-label', labels.collapse);
        this.button.textContent = labels.collapse;
        this.button.classList.remove('active');
        this.button.setAttribute('aria-expanded', 'true');
        this.container.hidden = true;
        updateReadingControlsLayout();
    }

    /** Disposes this instance's mounted toggle button and collapsed-quote records cleanly (R43 F-18). */
    dispose(): void {
        this.reset();
        this.button.remove();
    }

    public expandQuote(target: HTMLElement, options: { focus?: boolean } = {}): void {
        const record = this.ownedRecords.get(target);
        if (!record) return;
        this.ownedRecords.delete(target);
        collapsedByTarget.delete(target);
        target.style.display = record.prevDisplay;
        target.removeAttribute('data-flux-collapsed');
        unmarkRendererOwned(record.placeholder, 'blockquote-placeholder');
        record.placeholder.remove();
        this.syncAggregateButtonState();
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
        if (options.focus) {
            if (!target.hasAttribute('tabindex')) target.setAttribute('tabindex', '-1');
            target.focus({ preventScroll: true });
        }
    }

    private pruneOrphans(): void {
        for (const [target, record] of Array.from(this.ownedRecords.entries())) {
            const targetInPreview = this.preview.contains(target);
            const placeholderInPreview = this.preview.contains(record.placeholder);
            const sameParent = targetInPreview && placeholderInPreview && target.parentNode === record.placeholder.parentNode;
            if (!targetInPreview || !placeholderInPreview || !sameParent) {
                // If the quote itself is still connected in the preview, restore its display
                // before dropping the orphaned placeholder so a DOM edit never traps hidden content (W11-01).
                if (targetInPreview && target.getAttribute('data-flux-collapsed') === 'true') {
                    target.style.display = record.prevDisplay;
                    target.removeAttribute('data-flux-collapsed');
                }
                unmarkRendererOwned(record.placeholder, 'blockquote-placeholder');
                record.placeholder.remove();
                this.ownedRecords.delete(target);
                collapsedByTarget.delete(target);
            }
        }
        for (const tracked of Array.from(this.trackedTargets)) {
            if (!this.preview.contains(tracked)) {
                this.trackedTargets.delete(tracked);
            }
        }
    }

    private targets(): HTMLElement[] {
        return Array.from(this.preview.querySelectorAll<HTMLElement>('blockquote, .markdown-alert'));
    }

    private syncAggregateButtonState(): void {
        this.pruneOrphans();
        const remainingPlaceholders = this.ownedRecords.size;
        const labels = readingLabels();
        if (remainingPlaceholders === 0) {
            this.collapsed = false;
            this.button.setAttribute('aria-label', labels.collapse);
            this.button.textContent = labels.collapse;
            this.button.classList.remove('active');
            this.button.setAttribute('aria-expanded', 'true');
        } else {
            this.collapsed = true;
            this.button.setAttribute('aria-label', labels.expand);
            this.button.textContent = labels.expand;
            this.button.classList.add('active');
            this.button.setAttribute('aria-expanded', 'false');
        }
    }

    private collapseTarget(el: HTMLElement): void {
        if (this.ownedRecords.has(el)) return;
        // Never override author-hidden blockquotes (`hidden`, `display:none`, `visibility:hidden`/`collapse`) (W22-38).
        if (isAuthorHiddenQuoteElement(el, this.preview)) return;
        const prevDisplay = el.style.display;
        const placeholder = this.createPlaceholder(el);
        const record: CollapsedRecord = { placeholder, prevDisplay, owner: this };
        this.ownedRecords.set(el, record);
        collapsedByTarget.set(el, record);
        el.before(placeholder);
        el.setAttribute('data-flux-collapsed', 'true');
        el.style.display = 'none';
    }

    private collapseAll(): void {
        this.pruneOrphans();
        this.targets().forEach(el => {
            this.trackedTargets.add(el);
            this.collapseTarget(el);
        });
        const labels = readingLabels();
        this.button.setAttribute('aria-label', labels.expand);
        this.button.textContent = labels.expand;
        this.button.classList.add('active');
    }

    private expandAll(): void {
        this.pruneOrphans();
        for (const [target, record] of Array.from(this.ownedRecords.entries())) {
            if (this.preview.contains(target)) {
                target.style.display = record.prevDisplay;
                target.removeAttribute('data-flux-collapsed');
            }
            unmarkRendererOwned(record.placeholder, 'blockquote-placeholder');
            record.placeholder.remove();
            this.ownedRecords.delete(target);
            collapsedByTarget.delete(target);
        }
        // Clean up any detached renderer-owned placeholders left in preview.
        this.preview.querySelectorAll<HTMLElement>('.blockquote-placeholder').forEach(p => {
            if (isRendererOwned(p, 'blockquote-placeholder')) p.remove();
        });
        const labels = readingLabels();
        this.button.setAttribute('aria-label', labels.collapse);
        this.button.textContent = labels.collapse;
        this.button.classList.remove('active');
    }

    private createPlaceholder(target: HTMLElement): HTMLButtonElement {
        const ph = document.createElement('button');
        ph.type = 'button';
        ph.className = 'blockquote-placeholder';
        const label = expandOneLabels[currentRendererLanguage()];
        ph.setAttribute('aria-label', label);
        ph.setAttribute('aria-expanded', 'false');
        ph.title = label;
        markRendererOwned(ph, 'blockquote-placeholder');
        ph.addEventListener('click', () => {
            this.expandQuote(target, { focus: true });
        });
        return ph;
    }

    private applyState(): void {
        this.pruneOrphans();
        const visibleTargets = this.targets().filter(el => !isAuthorHiddenQuoteElement(el, this.preview));
        this.container.hidden = visibleTargets.length === 0 || document.documentElement.dataset.context === 'finder';
        this.button.setAttribute('aria-expanded', String(!this.collapsed));
        if (this.collapsed) {
            this.collapseAll();
        } else {
            this.expandAll();
        }
        updateReadingControlsLayout();
        document.dispatchEvent(new CustomEvent('reading-visibility-changed'));
    }
}
