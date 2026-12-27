import { updateReadingControlsLayout, shellElementById, isHeadingVisible } from './reading-controls';
import { isRendererOwned } from './renderer-owned';
import { originalMathSource } from './math-source-store';
import { currentRendererLanguage } from './renderer-strings';

// W33-11: Use tag-based exclusions only for genuinely non-text elements; rely on the renderer's
// WeakSet ownership registry for generated toolbars/controls so author-authored spans sharing
// class names like `.mermaid-tools` stay visible in the reading breadcrumb.
const HEADING_EXCLUDED_SELECTOR = 'mjx-assistive-mml, style, script';

function isNodeHiddenByStyleOrAttr(el: Element, inheritedVisibilityHidden: boolean): { skipSubtree: boolean; visibilityHidden: boolean } {
    if (el.hasAttribute('hidden')) {
        return { skipSubtree: true, visibilityHidden: true };
    }
    if (el.getAttribute('aria-hidden') === 'true' && !el.closest('mjx-container')) {
        return { skipSubtree: true, visibilityHidden: true };
    }
    const inlineStyle = el instanceof HTMLElement ? el.style : null;
    const computed = el.isConnected && typeof getComputedStyle === 'function' ? getComputedStyle(el) : null;
    const display = (inlineStyle?.display || computed?.display || '').trim().toLowerCase();
    if (display === 'none') {
        return { skipSubtree: true, visibilityHidden: true };
    }
    const rawVis = (inlineStyle?.visibility || computed?.visibility || '').trim().toLowerCase();
    if (rawVis === 'hidden' || rawVis === 'collapse') {
        return { skipSubtree: false, visibilityHidden: true };
    }
    if (rawVis === 'visible') {
        return { skipSubtree: false, visibilityHidden: false };
    }
    return { skipSubtree: false, visibilityHidden: inheritedVisibilityHidden };
}

/**
 * Shared visibility-aware heading label extractor for both Table of Contents and ReadingStatus
 * breadcrumbs (W33-11, WR-15): excludes `[hidden]`, `aria-hidden="true"`, `display:none`,
 * `visibility:hidden`, closed `<details>` non-summary children, and renderer-owned chrome while
 * preserving math source, image `alt` text, and authored inline formatting.
 */
export function extractVisibleHeadingText(heading: Element): string {
    const parts: string[] = [];
    const visit = (node: Node, visibilityHidden: boolean): void => {
        if (node.nodeType === Node.TEXT_NODE) {
            if (!visibilityHidden && node.textContent) parts.push(node.textContent);
            return;
        }
        if (!(node instanceof Element)) return;
        if (
            node.matches(HEADING_EXCLUDED_SELECTOR)
            || isRendererOwned(node, 'ui-control')
            || isRendererOwned(node, 'diagnostic-notice')
            || isRendererOwned(node, 'blockquote-placeholder')
        ) {
            return;
        }
        const vis = node === heading
            ? { skipSubtree: false, visibilityHidden: false }
            : isNodeHiddenByStyleOrAttr(node, visibilityHidden);
        if (vis.skipSubtree) return;
        const math = originalMathSource(node);
        if (math !== undefined) {
            if (!vis.visibilityHidden) parts.push(math);
            return;
        }
        if (node.tagName === 'BR') {
            // WR-14: Emit one collapsible space for a visible `<br>` so multi-line headings
            // keep word boundaries in Contents and ReadingStatus without adding extra spaces
            // between adjacent inline formatting spans.
            if (!vis.visibilityHidden) parts.push(' ');
            return;
        }
        if (node.tagName === 'IMG') {
            if (vis.visibilityHidden) return;
            const alt = (node.getAttribute('alt') || '').trim();
            if (alt) {
                if (parts.length > 0 && !/\s$/.test(parts[parts.length - 1])) parts.push(' ');
                parts.push(alt);
            }
            return;
        }
        if (node.tagName === 'DETAILS' && !(node as HTMLDetailsElement).open) {
            const firstSummary = node.querySelector(':scope > summary');
            if (firstSummary) {
                visit(firstSummary, vis.visibilityHidden);
            }
            return;
        }
        for (const child of Array.from(node.childNodes)) {
            visit(child, vis.visibilityHidden);
        }
    };
    visit(heading, false);
    return parts.join('').replace(/\s+/g, ' ').trim();
}

function cleanHeadingText(heading: HTMLElement): string {
    return extractVisibleHeadingText(heading);
}

export function headingPath(headings: HTMLElement[], active: HTMLElement): string[] {
    const stack: HTMLElement[] = [];
    for (const heading of headings) {
        while (stack.length && stack[stack.length - 1].tagName >= heading.tagName) stack.pop();
        stack.push(heading);
        if (heading === active) break;
    }
    return stack.map(heading => cleanHeadingText(heading));
}
export function scrollProgress(y: number, height: number, viewport: number): number | null {
    return height <= viewport + 1 ? null : Math.round(Math.max(0, Math.min(1, y / (height - viewport))) * 100);
}
const labels = {
    en: ['Position', 'Document updated'], zh: ['位置', '文档已更新'],
    de: ['Position', 'Dokument aktualisiert'], fr: ['Position', 'Document actualisé'],
    es: ['Posición', 'Documento actualizado'], ar: ['الموضع', 'تم تحديث المستند']
};
export class ReadingStatus {
    private lastText: string | undefined;
    private headings: HTMLElement[] = [];
    private currentHeadingId = '';
    private path = document.createElement('span');
    private parent = document.createElement('span');
    private current = document.createElement('span');
    private file = document.createElement('span');
    private progress = document.createElement('span');
    private updated = document.createElement('span');
    private frame: number | null = null;
    private timer: ReturnType<typeof setTimeout> | null = null;
    private observer: ResizeObserver | null = null;
    private clearPath(): void {
        this.parent.textContent = '';
        this.current.textContent = '';
        this.path.title = '';
    }
    private applyHeadingId(id: string, precomputedVisible?: HTMLElement[]): void {
        this.currentHeadingId = id;
        if (!id) {
            this.clearPath();
            this.update();
            return;
        }
        let visibleHeadings = precomputedVisible;
        if (!visibleHeadings) {
            const preview = shellElementById('markdown-preview');
            const hasLayout = (preview?.getBoundingClientRect().height || 0) > 0;
            visibleHeadings = this.headings.filter(h => isHeadingVisible(h, preview, hasLayout));
        }
        const active = visibleHeadings.find(h => h.id === id);
        if (!active) {
            this.clearPath();
            this.update();
            return;
        }
        const path = headingPath(visibleHeadings, active);
        this.path.title = path.join(' › ');
        this.parent.textContent = path.length > 1 ? path[path.length - 2] + ' › ' : '';
        this.current.textContent = path[path.length - 1];
        this.update();
    }
    private readonly heading = (event: Event) => {
        const detail = (event as CustomEvent<string | { id: string; visibleHeadings?: HTMLElement[] }>).detail;
        if (detail && typeof detail === 'object') {
            this.applyHeadingId(detail.id || '', detail.visibleHeadings);
        } else {
            this.applyHeadingId(typeof detail === 'string' ? detail : '');
        }
    };
    private readonly visibilityChanged = () => {
        const preview = shellElementById('markdown-preview');
        const hasLayout = (preview?.getBoundingClientRect().height || 0) > 0;
        const visibleHeadings = this.headings.filter(h => isHeadingVisible(h, preview, hasLayout));
        if (this.currentHeadingId && visibleHeadings.some(h => h.id === this.currentHeadingId)) {
            this.applyHeadingId(this.currentHeadingId, visibleHeadings);
        } else if (visibleHeadings.length > 0) {
            this.applyHeadingId(visibleHeadings[0].id, visibleHeadings);
        } else {
            this.applyHeadingId('', visibleHeadings);
        }
    };
    private readonly schedule = () => {
        if (this.frame !== null) return;
        this.frame = requestAnimationFrame(() => { this.frame = null; this.update(); });
    };
    constructor(private element: HTMLElement) {
        this.file.className = 'reading-filename'; this.path.className = 'reading-path';
        this.parent.className = 'reading-parent'; this.current.className = 'reading-current';
        this.progress.className = 'reading-progress'; this.updated.className = 'reading-updated';
        this.updated.setAttribute('role', 'status'); this.updated.hidden = true;
        this.path.append(this.parent, this.current);
        element.replaceChildren(this.file, this.path, this.progress, this.updated);
        document.addEventListener('reading-heading', this.heading);
        document.addEventListener('reading-visibility-changed', this.visibilityChanged);
        window.addEventListener('scroll', this.schedule, { passive: true });
        window.addEventListener('resize', this.schedule);
        if (typeof ResizeObserver !== 'undefined') {
            this.observer = new ResizeObserver(this.schedule);
            this.observer.observe(element);
            const preview = shellElementById('markdown-preview');
            if (preview) this.observer.observe(preview);
        }
    }
    isMounted(): boolean { return this.element === shellElementById('reading-status'); }
    render(text: string, filename?: string, previous?: string, listedHeadingIds?: ReadonlySet<string>): void {
        if (this.timer) clearTimeout(this.timer);
        this.updated.hidden = true; delete this.updated.dataset.waiting;
        const preview = shellElementById('markdown-preview');
        const isSourceMode = !!preview?.classList.contains('source-mode');
        const domHeadings = (!isSourceMode && preview)
            ? Array.from(preview.querySelectorAll<HTMLElement>('h1[id], h2[id], h3[id], h4[id], h5[id], h6[id]'))
            : [];
        this.headings = listedHeadingIds
            ? domHeadings.filter(h => listedHeadingIds.has(h.id))
            : domHeadings;
        this.currentHeadingId = '';
        this.clearPath();
        this.file.textContent = document.documentElement.dataset.context === 'quicklook' ? filename || '' : '';
        this.file.title = this.file.textContent;
        if (previous !== undefined && previous !== text && this.lastText !== text) {
            this.updated.textContent = this.strings()[1]; this.updated.hidden = false;
            this.timer = setTimeout(() => { this.updated.hidden = true; this.update(); }, 4000);
        }
        const hasLayout = (preview?.getBoundingClientRect().height || 0) > 0;
        const visibleHeadings = this.headings.filter(h => isHeadingVisible(h, preview, hasLayout));
        if (visibleHeadings.length > 0) this.applyHeadingId(visibleHeadings[0].id, visibleHeadings);
        this.lastText = text;
        this.update();
    }
    clear(): void {
        if (this.timer) { clearTimeout(this.timer); this.timer = null; }
        this.headings = [];
        this.currentHeadingId = '';
        this.lastText = undefined;
        this.clearPath();
        this.file.textContent = '';
        this.file.title = '';
        this.progress.textContent = '';
        this.progress.hidden = true;
        this.updated.textContent = '';
        this.updated.hidden = true;
        delete this.updated.dataset.waiting;
        this.element.hidden = true;
    }
    /** A paused Follow shows that the file changed until the view updates again. */
    waiting(on: boolean): void {
        if (this.timer) { clearTimeout(this.timer); this.timer = null; }
        this.updated.textContent = on ? this.strings()[1] : '';
        this.updated.hidden = !on;
        if (on) this.updated.dataset.waiting = ''; else delete this.updated.dataset.waiting;
        this.update();
    }
    private strings(): string[] {
        const lang = currentRendererLanguage();
        return labels[lang as keyof typeof labels] || labels.en;
    }
    private update(): void {
        // While newer lines wait, a position measured in the older text would mislead.
        const value = 'waiting' in this.updated.dataset ? null : scrollProgress(window.scrollY, document.documentElement.scrollHeight, window.innerHeight);
        this.progress.hidden = value === null;
        this.progress.textContent = value === null ? '' : `${this.strings()[0]} ${value}%`;
        this.progress.title = this.progress.textContent;
        const preview = shellElementById('markdown-preview');
        this.element.hidden = document.documentElement.dataset.context === 'finder'
            || !!preview?.classList.contains('source-mode')
            || (!this.current.textContent && !this.file.textContent && value === null && this.updated.hidden);
        const width = this.element.getBoundingClientRect().width;
        this.element.dataset.size = width < 170 ? 'tiny' : width < 300 ? 'small' : width < 480 ? 'medium' : 'large';
        updateReadingControlsLayout();
    }
    dispose(): void {
        if (this.timer) clearTimeout(this.timer);
        if (this.frame !== null) cancelAnimationFrame(this.frame);
        this.observer?.disconnect();
        document.removeEventListener('reading-heading', this.heading);
        document.removeEventListener('reading-visibility-changed', this.visibilityChanged);
        window.removeEventListener('scroll', this.schedule); window.removeEventListener('resize', this.schedule);
        this.file.remove();
        this.path.remove();
        this.progress.remove();
        this.updated.remove();
    }
}
