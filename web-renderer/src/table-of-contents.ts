import { readingRect, viewportScrollMarginTop } from './reading-geometry';
import { jumpToReadingTarget } from './reading-state';
import type { HeadingNode } from './outline';
import { readingLabels, updateReadingControlsLayout, captureReadingAnchor, restoreReadingAnchor, ReadingAnchor, shellElementById, isHeadingVisible } from './reading-controls';
import { findElementByAnchor } from './anchor-navigation';

export class TableOfContents {
    private container: HTMLElement;
    private button: HTMLButtonElement;
    private buttonSlot: HTMLElement;
    private navEl: HTMLElement | null = null;
    private dockedPreference: boolean | null = null;
    private overlayVisible = false;
    private overlayOpenOrder = 0;
    private wide = window.innerWidth >= 900;
    private hasHeadings = false;
    private headings: HTMLElement[] = [];
    private lastActiveHeadingId: string | null = null;
    private lastVisibleHeadingSignature = '';
    private userScrollUntil = 0;
    private frame: number | null = null;
    private anchor: ReadingAnchor | null = null;
    private disposed = false;
    private linkNavigator: ((targetId: string, finishJump: (target: HTMLElement) => void) => void) | null = null;
    private readonly resizeHandler = () => this.updateLayout(true);
    private readonly scrollHandler = () => {
        if (this.frame !== null) return;
        this.frame = requestAnimationFrame(() => {
            this.frame = null;
            this.anchor = captureReadingAnchor();
            this.updateActiveHeading();
        });
    };
    private readonly outsideHandler = (event: MouseEvent) => {
        const target = event.target as Node;
        if (this.overlayVisible && !this.container.contains(target) && !this.buttonSlot.contains(target)) this.closeOverlay(false);
    };
    private readonly visibilityHandler = () => {
        this.lastActiveHeadingId = null;
        this.lastVisibleHeadingSignature = '';
        this.updateActiveHeading();
    };
    private readonly keyHandler = (event: KeyboardEvent) => {
        if (event.key === 'Escape' && !event.defaultPrevented && this.overlayVisible && document.documentElement.dataset.context === 'app') {
            // Yield to IME composition, active editable inputs, Find panel, and higher-priority modals (W5-22, W23-21).
            if (event.isComposing || event.keyCode === 229) {
                return;
            }
            if (document.querySelector('#help-overlay.help-overlay-visible, body > section#diagram-focus[role="dialog"]')) {
                return;
            }
            const targetEl = event.target instanceof Element ? event.target : null;
            const activeEl = document.activeElement instanceof Element ? document.activeElement : null;
            const searchContainer = shellElementById('search-container');
            const isElementVisible = (el: Element | null): boolean => {
                if (!el || !el.isConnected) return false;
                if (el.closest('[hidden]')) return false;
                let cur: Element | null = el;
                while (cur) {
                    if ((cur as HTMLElement).style?.display === 'none') return false;
                    cur = cur.parentElement;
                }
                return typeof getComputedStyle !== 'function' || getComputedStyle(el).display !== 'none';
            };
            const searchVisible = !!searchContainer && searchContainer.style.display === 'flex' && isElementVisible(searchContainer);
            // Always yield during active Find IME composition (W23-21).
            if (searchVisible && searchContainer?.dataset.composing === 'true') {
                return;
            }
            // Yield when Find opened AFTER Contents (topmost overlay order), while allowing Contents
            // opened on top of Find to dismiss first on non-composing Escape (W23-21).
            if (searchVisible) {
                const searchOrder = Number(searchContainer?.dataset.overlayOrder) || 0;
                if (searchOrder > this.overlayOpenOrder) {
                    return;
                }
            }
            // Also yield to any other visible editable input outside Find (e.g. authored form controls).
            const editableSelector = 'input, textarea, select, [contenteditable="true"]';
            const editableTarget = targetEl?.closest(editableSelector) ?? null;
            const editableActive = activeEl?.closest(editableSelector) ?? null;
            const isNonSearchEditable = (el: Element | null) =>
                !!el && isElementVisible(el) && (!searchContainer || !searchContainer.contains(el));
            if (isNonSearchEditable(editableTarget) || isNonSearchEditable(editableActive)) {
                return;
            }
            event.preventDefault(); event.stopPropagation(); this.closeOverlay(true);
        }
    };

    constructor(containerId: string) {
        const element = shellElementById(containerId);
        if (!element) throw new Error(`TOC container element not found: ${containerId}`);
        this.container = element;
        this.buttonSlot = shellElementById('toc-button-container') || element;
        this.button = document.createElement('button');
        this.button.type = 'button';
        this.button.className = 'toc-toggle reading-tool-button';
        this.button.setAttribute('aria-controls', 'toc-navigation');
        this.button.addEventListener('click', () => this.toggle());
        this.buttonSlot.appendChild(this.button);
        window.addEventListener('resize', this.resizeHandler);
        window.addEventListener('scroll', this.scrollHandler, { passive: true });
        document.addEventListener('click', this.outsideHandler);
        document.addEventListener('keydown', this.keyHandler, true);
        document.addEventListener('reading-visibility-changed', this.visibilityHandler);
    }

    isMounted(): boolean { return this.container.isConnected && this.button.isConnected; }

    public setLinkNavigator(navigator: ((targetId: string, finishJump: (target: HTMLElement) => void) => void) | null): void {
        this.linkNavigator = navigator;
    }

    public render(headings: HeadingNode[]): void {
        this.hasHeadings = headings.length > 0;
        const labels = readingLabels();
        this.button.textContent = labels.contents;
        this.button.setAttribute('aria-label', labels.contents);
        if (!this.hasHeadings) {
            this.overlayVisible = false;
            this.headings = [];
            this.lastActiveHeadingId = null;
            this.lastVisibleHeadingSignature = '';
            this.navEl?.remove();
            this.navEl = null;
            this.container.querySelector('.toc-nav')?.remove();
            this.updateLayout();
            return;
        }
        const nav = document.createElement('nav');
        this.navEl?.remove();
        this.navEl = nav;
        nav.id = 'toc-navigation'; nav.className = 'toc-nav';
        nav.setAttribute('aria-label', labels.contents);
        const header = document.createElement('div'); header.className = 'toc-header';
        const title = document.createElement('span'); title.className = 'toc-title'; title.textContent = labels.contents;
        const close = document.createElement('button'); close.type = 'button'; close.className = 'toc-close reading-tool-button';
        close.textContent = '×'; close.setAttribute('aria-label', labels.close);
        close.addEventListener('click', () => { this.hide(); if (document.documentElement.dataset.context === 'app') this.button.focus(); });
        header.append(title, close); nav.appendChild(header);
        const levels: number[] = [];
        const collect = (nodes: HeadingNode[]) => nodes.forEach(node => { levels.push(node.level); collect(node.children); });
        collect(headings);
        nav.appendChild(this.renderList(headings, levels.reduce((minimum, level) => Math.min(minimum, level), 6)));
        // One listener for every link: thousands of per-link listeners slow a large outline.
        nav.addEventListener('click', event => {
            const link = (event.target as Element | null)?.closest?.<HTMLAnchorElement>('a.toc-link');
            if (!link || link.dataset.target === undefined) return;
            event.preventDefault();
            const targetId = link.dataset.target;
            const finishJump = (target: HTMLElement): void => {
                // Only close the narrow overlay and update aria-current when the jump succeeds (W9-15).
                if (!jumpToReadingTarget(target)) return;
                if (!this.wide) this.closeOverlay(document.documentElement.dataset.context === 'app');
                this.setActiveItem(target.id);
            };
            if (this.linkNavigator) {
                this.linkNavigator(targetId, finishJump);
                return;
            }
            const preview = shellElementById('markdown-preview');
            let target: HTMLElement | null = null;
            if (targetId) {
                // Resolve TOC links against heading elements first so diagram SVG IDs can never
                // shadow a heading target (W14-04).
                target = this.headings.find(h => h.id === targetId && h.isConnected) ?? null;
                if (!target && preview) {
                    const escaped = typeof CSS !== 'undefined' && typeof CSS.escape === 'function' ? CSS.escape(targetId) : targetId;
                    try {
                        target = preview.querySelector<HTMLElement>(
                            `h1#${escaped}, h2#${escaped}, h3#${escaped}, h4#${escaped}, h5#${escaped}, h6#${escaped}`
                        ) ?? preview.querySelector<HTMLElement>(`#${escaped}`);
                    } catch { /* fallback below */ }
                }
            }
            if (!target) target = findElementByAnchor(targetId);
            if (!target) return;
            finishJump(target);
        });
        for (const event of ['wheel', 'touchstart', 'pointerdown', 'keydown']) {
            nav.addEventListener(event, () => { this.userScrollUntil = Date.now() + 2000; }, { passive: true });
        }
        this.container.querySelector('.toc-nav')?.remove();
        this.container.appendChild(nav);
        // dir=auto follows the first strong character. Ask the browser only for text with
        // right-to-left letters: a style read per link costs about 70 ms at 1,500 headings.
        // Text with other letters is left-to-right; text without letters inherits.
        // Reads are batched before writes. Physical CSS fallbacks also cover Safari 14.0.
        const rightToLeft = /[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/;
        let inherited: string | undefined;
        const directions = Array.from(nav.querySelectorAll<HTMLAnchorElement>('.toc-link')).map(link => {
            const text = link.textContent || '';
            const direction = rightToLeft.test(text) ? getComputedStyle(link).direction
                : /\p{L}/u.test(text) ? 'ltr' : (inherited ??= getComputedStyle(nav).direction);
            return { link, direction };
        });
        for (const { link, direction } of directions) link.dataset.textDirection = direction === 'rtl' ? 'rtl' : 'ltr';
        // Track only headings present in the TOC navigation inventory so unlisted raw HTML
        // headings never clear the TOC's active item or desync the breadcrumb (W22-33).
        const listedHeadingIds = new Set<string>();
        const collectIds = (nodes: HeadingNode[]) => nodes.forEach(node => {
            if (node.id) listedHeadingIds.add(node.id);
            collectIds(node.children);
        });
        collectIds(headings);
        const preview = shellElementById('markdown-preview');
        this.headings = preview
            ? Array.from(preview.querySelectorAll<HTMLElement>('h1[id], h2[id], h3[id], h4[id], h5[id], h6[id]'))
                .filter(h => listedHeadingIds.has(h.id))
            : [];
        this.lastActiveHeadingId = null;
        this.lastVisibleHeadingSignature = '';
        this.updateLayout();
        // In the next frame: reading heading positions now would force a layout of the
        // whole document in this task (about 150 ms at 2,800 headings).
        this.scrollHandler();
    }

    private renderList(headings: HeadingNode[], baseLevel: number, untitledCounter = { count: 0 }): HTMLElement {
        const list = document.createElement('ul'); list.className = 'toc-list';
        const labels = readingLabels();
        headings.forEach(heading => {
            const item = document.createElement('li'); item.className = 'toc-item';
            const link = document.createElement('a'); link.className = 'toc-link';
            link.dir = 'auto';
            link.href = `#${heading.id}`;
            const trimmed = heading.text.trim();
            if (trimmed) {
                link.textContent = heading.text;
                link.title = heading.text;
            } else {
                // Provide a localized, position-distinguished accessible name for empty headings (W20-17).
                untitledCounter.count += 1;
                const fallbackLabel = `${labels.untitledSection} ${untitledCounter.count}`;
                link.textContent = fallbackLabel;
                link.title = fallbackLabel;
                link.setAttribute('aria-label', fallbackLabel);
                link.dataset.untitledHeading = 'true';
            }
            link.dataset.level = String(heading.level);
            link.dataset.depth = String(Math.min(5, heading.level - baseLevel));
            link.style.setProperty('--toc-indent', `${Math.min(5, heading.level - baseLevel) * 12}px`);
            link.dataset.target = heading.id;
            item.appendChild(link);
            if (heading.children.length) item.appendChild(this.renderList(heading.children, baseLevel, untitledCounter));
            list.appendChild(item);
        });
        return list;
    }

    /** Forces broadcasting the current active heading so ReadingStatus resyncs after reloads (W10-12). */
    public syncActiveHeading(): void {
        this.lastActiveHeadingId = '';
        this.lastVisibleHeadingSignature = '';
        this.updateActiveHeading();
    }

    private updateActiveHeading(): void {
        if (!this.headings.length) return;
        const root = shellElementById('markdown-preview');
        // Hoist root layout check once per frame and share visibleHeadings with ReadingStatus (W5-23).
        const hasLayout = (root?.getBoundingClientRect().height || 0) > 0;
        const visibleHeadings = this.headings.filter(h => isHeadingVisible(h, root, hasLayout));
        const visibleSignature = visibleHeadings.map(h => h.id).join('\0');
        if (!visibleHeadings.length) {
            this.setActiveItem('', visibleHeadings, visibleSignature);
            return;
        }
        const controls = shellElementById('reading-controls');
        const scrollMargin = viewportScrollMarginTop(visibleHeadings[0], root);
        const threshold = (scrollMargin !== undefined ? scrollMargin
            : Math.max(64, (controls && !controls.hidden ? controls.getBoundingClientRect().bottom : 0) + 8) + 16) + 2;
        let active = visibleHeadings[0];
        // When headings have no layout geometry yet (e.g. offscreen/unmocked jsdom where every rect is 0),
        // keep the first visible heading active instead of walking to the last heading (W6-26, W10-12).
        const hasHeadingGeometry = visibleHeadings.some(h => {
            const r = readingRect(h);
            return r.top !== 0 || r.bottom !== 0 || r.height !== 0;
        });
        if (hasHeadingGeometry) {
            for (const heading of visibleHeadings) {
                if (readingRect(heading).top > threshold) break;
                active = heading;
            }
        }
        this.setActiveItem(active.id, visibleHeadings, visibleSignature);
    }

    private setActiveItem(id: string, visibleHeadings?: HTMLElement[], visibleSignature?: string): void {
        const sig = visibleSignature ?? (visibleHeadings ? visibleHeadings.map(h => h.id).join('\0') : '');
        const changed = id !== this.lastActiveHeadingId || (visibleHeadings !== undefined && sig !== this.lastVisibleHeadingSignature);
        if (!changed) return;
        this.lastActiveHeadingId = id;
        if (visibleHeadings !== undefined) this.lastVisibleHeadingSignature = sig;
        document.dispatchEvent(new CustomEvent('reading-heading', {
            detail: visibleHeadings !== undefined ? { id, visibleHeadings } : id,
        }));
        this.container.querySelectorAll<HTMLAnchorElement>('.toc-link').forEach(link => {
            const selected = id !== '' && link.getAttribute('href') === `#${id}`;
            link.classList.toggle('active', selected);
            if (selected) link.setAttribute('aria-current', 'location'); else link.removeAttribute('aria-current');
        });
        const nav = this.container.querySelector<HTMLElement>('.toc-nav');
        const active = this.container.querySelector<HTMLElement>('[aria-current="location"]');
        if (!nav || !active || !this.wide || Date.now() < this.userScrollUntil) return;
        const bounds = nav.getBoundingClientRect(), item = active.getBoundingClientRect();
        const headerHeight = nav.querySelector('.toc-header')?.getBoundingClientRect().height || 44;
        const delta = item.top < bounds.top + headerHeight ? item.top - bounds.top - headerHeight
            : item.bottom > bounds.bottom ? item.bottom - bounds.bottom : 0;
        if (delta && typeof nav.scrollBy === 'function') nav.scrollBy({ top: delta, behavior: 'auto' });
    }

    public updateLayout(resizing = false): void {
        const oldDocked = document.documentElement.dataset.tocDocked === 'true';
        const readingAnchor = resizing ? this.anchor : captureReadingAnchor();
        const compact = document.documentElement.dataset.context === 'finder';
        const wide = window.innerWidth >= 900 && !compact;
        if (wide !== this.wide) this.overlayVisible = false;
        this.wide = wide;
        const visible = this.hasHeadings && !compact && (wide ? (this.dockedPreference ?? true) : this.overlayVisible);
        const docked = wide && visible;
        document.documentElement.dataset.tocDocked = String(docked);
        document.documentElement.dataset.tocAvailable = String(this.hasHeadings && !compact);
        this.container.dataset.layout = wide ? 'sidebar' : 'overlay';
        this.container.style.display = this.hasHeadings && !compact ? 'block' : 'none';
        this.buttonSlot.hidden = !this.hasHeadings || compact;
        const nav = this.container.querySelector<HTMLElement>('.toc-nav');
        nav?.classList.toggle('visible', visible);
        if (nav) nav.hidden = !visible;
        if (wide || !visible) {
            this.container.style.zIndex = '';
            const searchContainer = shellElementById('search-container');
            if (searchContainer) searchContainer.style.zIndex = '';
        }
        this.button.setAttribute('aria-expanded', String(visible));
        updateReadingControlsLayout();
        if (resizing || oldDocked !== docked) restoreReadingAnchor(readingAnchor);
        this.anchor = captureReadingAnchor();
    }
    private closeOverlay(focus: boolean): void { this.overlayVisible = false; this.updateLayout(); if (focus) this.button.focus(); }
    public toggle(): void { this.setVisible(this.button.getAttribute('aria-expanded') !== 'true'); }
    public show(): void { this.setVisible(true); }
    public hide(): void { this.setVisible(false); }
    private setVisible(visible: boolean): void {
        if (this.wide) {
            this.dockedPreference = visible;
        } else {
            if (visible && !this.overlayVisible) {
                const nextOrder = (Number(document.documentElement.dataset.overlayOpenSeq) || 0) + 1;
                document.documentElement.dataset.overlayOpenSeq = String(nextOrder);
                this.overlayOpenOrder = nextOrder;
                // W31-13: Align visual stacking with overlay open/Escape order so Contents opened
                // after Find stacks above Find and keeps its close button clickable.
                this.container.style.zIndex = '1003';
                const searchContainer = shellElementById('search-container');
                if (searchContainer) searchContainer.style.zIndex = '1002';
            }
            this.overlayVisible = visible;
        }
        this.updateLayout();
    }
    public dispose(options?: { removeDOM?: boolean }): void {
        if (this.disposed) return;
        this.disposed = true;
        window.removeEventListener('resize', this.resizeHandler);
        window.removeEventListener('scroll', this.scrollHandler);
        document.removeEventListener('click', this.outsideHandler);
        document.removeEventListener('keydown', this.keyHandler, true);
        document.removeEventListener('reading-visibility-changed', this.visibilityHandler);
        if (this.frame !== null) cancelAnimationFrame(this.frame);
        if (options?.removeDOM) {
            this.navEl?.remove();
            this.navEl = null;
            this.button.remove();
        }
    }
}
