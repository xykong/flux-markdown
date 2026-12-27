import { readingRect } from './reading-geometry';
import { createDiagramZoomControls, registerDiagramZoom } from './diagram-zoom-controls';
import { diagramExportUnavailableReason, recordDiagramHostSourceRange } from './diagram-actions';
import { closeDiagramFocus } from './diagram-focus';
import { markRendererOwned } from './renderer-owned';
import { isAuthorHiddenElement } from './authored-visibility';

export type SVGZoomHandle = (() => void) & {
    extend: (roots: readonly Element[]) => void;
    prune: () => void;
};

/** Image isolation and the original link remain intact while only its viewport scrolls. */
export function installSVGZoom(root: HTMLElement): SVGZoomHandle {
    type SVGZoomEntry = {
        img: HTMLImageElement;
        content: Element;
        host: HTMLElement;
        viewport: HTMLElement;
        style: string;
        hadExplicitMaxWidth: boolean;
        controls: ReturnType<typeof createDiagramZoomControls>;
        onMediaEvent: () => void;
    };
    const entries: SVGZoomEntry[] = [];
    const entryByViewport = new WeakMap<Element, SVGZoomEntry>();
    const registeredImages = new WeakSet<HTMLImageElement>();
    const onlyChild = (parent: Element, child: Element) => Array.from(parent.childNodes).every(node =>
        node === child || node.nodeType === Node.COMMENT_NODE || (node.nodeType === Node.TEXT_NODE && !node.textContent?.trim()));

    const resize = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(records => {
        if (!records || records.length === 0) {
            layout();
            return;
        }
        let sawUnknownTarget = false;
        for (const rec of records) {
            const matched = entryByViewport.get(rec.target);
            if (matched) layoutEntry(matched);
            else sawUnknownTarget = true;
        }
        if (sawUnknownTarget) layout();
    });

    function attachFromRoots(scopeRoots: readonly Element[]): void {
        const imgs: HTMLImageElement[] = [];
        for (const scope of scopeRoots) {
            if (scope instanceof HTMLImageElement && scope.classList.contains('svg-image')) {
                imgs.push(scope);
            }
            scope.querySelectorAll<HTMLImageElement>('img.svg-image').forEach(img => imgs.push(img));
        }
        const addedEntries: SVGZoomEntry[] = [];
        for (const img of imgs) {
            if (registeredImages.has(img) || img.closest('.svg-image-diagram')) continue;
            // R43 F-17: Skip explicitly author-hidden SVG images/links while preserving revealable
            // renderer-collapsed blockquotes and closed `<details>` containers.
            if (isAuthorHiddenElement(img, root, { includeAriaHidden: false })) continue;
            const parent = img.parentElement;
            const content = parent?.tagName === 'A' && onlyChild(parent, img) ? parent : img;
            const paragraph = content.parentElement;
            if (paragraph?.tagName !== 'P' || !onlyChild(paragraph, content)) continue;
            const host = document.createElement('span'); host.className = 'svg-image-diagram';
            recordDiagramHostSourceRange(host, paragraph);
            const viewport = document.createElement('span'); viewport.className = 'svg-image-viewport';
            viewport.tabIndex = 0; viewport.setAttribute('role', 'region'); viewport.setAttribute('aria-label', img.alt || 'SVG');
            let entryRef: SVGZoomEntry | null = null;
            const onMediaEvent = () => {
                if (entryRef) layoutEntry(entryRef);
            };
            const controls = createDiagramZoomControls('svg-image-tools', () => {
                if (entryRef) layoutEntry(entryRef);
            });
            markRendererOwned(controls.element, 'ui-control');
            registerDiagramZoom(host, controls);
            content.before(host); host.append(controls.element, viewport); viewport.append(content);
            const entry: SVGZoomEntry = {
                img,
                content,
                host,
                viewport,
                controls,
                style: img.style.cssText,
                hadExplicitMaxWidth: !!img.style.maxWidth,
                onMediaEvent,
            };
            entryRef = entry;
            entries.push(entry);
            entryByViewport.set(viewport, entry);
            registeredImages.add(img);
            img.addEventListener('load', onMediaEvent);
            img.addEventListener('error', onMediaEvent);
            resize?.observe(viewport);
            addedEntries.push(entry);
        }
        for (const entry of addedEntries) {
            layoutEntry(entry);
        }
    }

    function applyBaselineStyle(entry: SVGZoomEntry): void {
        entry.img.style.cssText = entry.style;
        // Preserve the standalone SVG's intrinsic width cap across late load, resize, and zoom reset (W9-29).
        if (!entry.hadExplicitMaxWidth && entry.img.naturalWidth > 0 && !entry.img.style.maxWidth) {
            entry.img.style.maxWidth = `min(100%, ${entry.img.naturalWidth}px)`;
        }
    }

    function layoutEntry(entry: SVGZoomEntry): void {
        if (!entry.host.isConnected) return;
        // Measure the same automatic baseline as before controls existed.
        // This also handles explicit icon widths and responsive font limits.
        const prevScrollLeft = entry.viewport.scrollLeft;
        const prevScrollTop = entry.viewport.scrollTop;
        applyBaselineStyle(entry);
        const focused = !!entry.host.closest('#diagram-focus');
        if (focused) { entry.img.style.maxWidth = 'none'; entry.img.style.width = entry.img.naturalWidth + 'px'; }
        const width = readingRect(entry.img).width / (focused ? 1 : (parseFloat(root.style.getPropertyValue('zoom')) || 1));
        const hiddenByAuthor = isAuthorHiddenElement(entry.img, root, { includeAriaHidden: false });
        const ready = !hiddenByAuthor
            && !entry.img.classList.contains('image-load-failed')
            && entry.img.naturalWidth > 0
            && width > 0;
        entry.controls.setReady(ready);
        // Determine SVG export availability independently of zoom readiness via shared check (W24-13).
        const unavailableReason = diagramExportUnavailableReason(entry.host);
        entry.controls.setExportAvailable(ready && unavailableReason === null, unavailableReason ?? 'external-svg');
        if (!ready || entry.controls.factor === 1) return;
        entry.img.style.maxWidth = 'none';
        entry.img.style.width = `${width * entry.controls.factor}px`;
        entry.img.style.height = 'auto';
        entry.viewport.scrollLeft = prevScrollLeft;
        entry.viewport.scrollTop = prevScrollTop;
    }

    function layout(): void {
        for (const entry of entries) {
            layoutEntry(entry);
        }
    }

    /** Prunes detached/replaced SVG hosts during incremental Follow updates while keeping surviving zoom state intact (W20-05). */
    function prune(): void {
        for (let i = entries.length - 1; i >= 0; i--) {
            const entry = entries[i];
            const inFocus = !!entry.host.closest('#diagram-focus');
            const stillMounted = entry.host.isConnected && (root.contains(entry.host) || inFocus);
            if (!stillMounted) {
                entries.splice(i, 1);
                entryByViewport.delete(entry.viewport);
                entry.img.removeEventListener('load', entry.onMediaEvent);
                entry.img.removeEventListener('error', entry.onMediaEvent);
                resize?.unobserve(entry.viewport);
                entry.controls.dispose();
            }
        }
    }

    attachFromRoots([root]);
    const mutation = new MutationObserver(layout);
    mutation.observe(root, { attributes: true, attributeFilter: ['style', 'class'] });
    window.addEventListener('resize', layout);
    document.addEventListener('reading-visibility-changed', layout);
    root.addEventListener('toggle', layout, true);
    layout();

    const dispose = (() => {
        resize?.disconnect(); mutation.disconnect(); window.removeEventListener('resize', layout);
        document.removeEventListener('reading-visibility-changed', layout);
        root.removeEventListener('toggle', layout, true);
        // Restore any SVG host currently moved into Diagram Focus BEFORE unwrapping so closing Focus
        // cannot discard the sole image inside the removed modal dialog (W8-01).
        if (entries.some(entry => !!entry.host.closest('#diagram-focus'))) {
            closeDiagramFocus({ restoreState: false });
        }
        for (const entry of entries) {
            entryByViewport.delete(entry.viewport);
            entry.img.removeEventListener('load', entry.onMediaEvent); entry.img.removeEventListener('error', entry.onMediaEvent);
            applyBaselineStyle(entry);
            entry.controls.dispose(); entry.host.replaceWith(entry.content);
        }
    }) as SVGZoomHandle;
    dispose.extend = attachFromRoots;
    dispose.prune = prune;
    return dispose;
}
