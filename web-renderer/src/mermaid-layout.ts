import { createDiagramZoomControls, registerDiagramZoom } from './diagram-zoom-controls';
import { diagramExportUnavailableReason } from './diagram-actions';
import { originalDiagramSource } from './diagram-source-store';
/** Diagram sizing uses SVG user units, never the engine's width="100%" default. */
export function diagramScale(width: number, available: number, bodyFont: number, labelFont: number): number {
    return Math.min(1, bodyFont / labelFont, available > 0 ? available / width : 1);
}

interface MermaidEntry {
    host: HTMLElement;
    svg: SVGSVGElement;
    viewport: HTMLElement;
    controls: ReturnType<typeof createDiagramZoomControls>;
    width: number;
    font: number;
    relayout: () => void;
}

interface MermaidRootController {
    attach: (host: HTMLElement, options?: { deferLayout?: boolean }) => void;
    layout: () => void;
}

const activeEntriesByHost = new WeakMap<HTMLElement, MermaidEntry>();
const activeControllersByRoot = new WeakMap<HTMLElement, MermaidRootController>();

function measureMermaidSVG(svg: SVGSVGElement): { width: number; font: number } | null {
    const viewBox = (svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(Number);
    if (viewBox.length !== 4 || !viewBox.every(Number.isFinite) || viewBox[2] <= 0 || viewBox[3] <= 0) return null;
    let font = 0;
    svg.querySelectorAll('text, tspan, foreignObject *').forEach(label => {
        if (!Array.from(label.childNodes).some(node => node.nodeType === Node.TEXT_NODE && node.textContent?.trim())) return;
        font = Math.max(font, parseFloat(getComputedStyle(label).fontSize) || 16);
    });
    return { width: viewBox[2], font: font || 16 };
}

/** Re-evaluates export button availability for a registered Mermaid host (W24-13). */
export function syncMermaidExportAvailability(host: HTMLElement): void {
    const entry = activeEntriesByHost.get(host);
    if (!entry) return;
    const unavailableReason = diagramExportUnavailableReason(host);
    entry.controls.setExportAvailable(unavailableReason === null, unavailableReason ?? 'external-svg');
}

/** Rebinds an active Mermaid layout/zoom entry after theme refresh swaps the rendered SVG node. */
export function rebindMermaidSVG(
    host: HTMLElement,
    newSvg: SVGSVGElement,
    options?: { deferLayout?: boolean }
): void {
    const entry = activeEntriesByHost.get(host);
    if (!entry) return;
    entry.svg = newSvg;
    newSvg.style.maxWidth = 'none';
    newSvg.style.height = 'auto';
    newSvg.style.display = 'block';
    const measured = measureMermaidSVG(newSvg);
    if (measured) {
        entry.width = measured.width;
        entry.font = measured.font;
    }
    syncMermaidExportAvailability(host);
    if (!options?.deferLayout) {
        entry.relayout();
    }
}

/**
 * Registers a Mermaid diagram host that received its first usable SVG after initial layout
 * (for example after recovering from a transient module-load failure on theme switch, W11-05).
 */
export function ensureMermaidLayoutHost(
    root: HTMLElement,
    host: HTMLElement,
    options?: { deferLayout?: boolean }
): boolean {
    if (activeEntriesByHost.has(host)) return true;
    const controller = activeControllersByRoot.get(root);
    if (!controller) return false;
    controller.attach(host, options);
    return activeEntriesByHost.has(host);
}

/** Runs one batched Mermaid layout pass for `root` after deferred attaches or theme rebinds (W14-17). */
export function relayoutMermaidRoot(root: HTMLElement): void {
    activeControllersByRoot.get(root)?.layout();
}

export type MermaidLayoutHandle = (() => void) & {
    sync: () => void;
};

export function installMermaidLayout(
    root: HTMLElement,
    options?: { onlyRegisteredHosts?: boolean }
): MermaidLayoutHandle {
    const onlyRegisteredHosts = options?.onlyRegisteredHosts === true;
    const entries: MermaidEntry[] = [];
    // Batch all geometry reads before applying any SVG width writes (W14-17).
    function layout(): void {
        if (entries.length === 0) return;
        const bodyFont = parseFloat(getComputedStyle(root).fontSize) || 16;
        const readingZoom = parseFloat(root.style.getPropertyValue('zoom')) || 1;
        const rootClientWidth = root.clientWidth;
        const plannedWidths: Array<{ svg: SVGSVGElement; width: string }> = [];
        for (const entry of entries) {
            if (!entry.host.isConnected) continue;
            const inFocusDialog = !!entry.host.closest('body > section#diagram-focus[role="dialog"]');
            // Fit against the column at 100%. When the viewport is hidden/collapsed (`clientWidth <= 0`),
            // pass `available = 0` so diagramScale uses the diagram's intrinsic size instead of clamping to 1px (W17).
            const viewportWidth = entry.viewport.clientWidth;
            const available = viewportWidth > 0
                ? viewportWidth + rootClientWidth * (readingZoom - 1)
                : 0;
            const base = diagramScale(entry.width, inFocusDialog ? 0 : available, bodyFont, entry.font);
            const factor = entry.controls.factor;
            plannedWidths.push({ svg: entry.svg, width: `${entry.width * base * factor}px` });
        }
        for (const { svg, width } of plannedWidths) {
            if (svg.style.width !== width) svg.style.width = width;
        }
    }
    const resize = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(layout);
    const attachHost = (host: HTMLElement, options?: { deferLayout?: boolean }): void => {
        if (activeEntriesByHost.has(host)) return;
        // WR-06: When invoked from the Markdown render pipeline (`onlyRegisteredHosts: true`),
        // only attach Mermaid layout/zoom controls to genuine renderer-registered Mermaid fence
        // hosts so authored `<div class="mermaid">` blocks containing MathJax or user SVGs are
        // never wrapped or resized as Mermaid diagrams.
        if (onlyRegisteredHosts && originalDiagramSource(host)?.language !== 'mermaid') return;
        const svg = host.querySelector('svg');
        if (!svg) return;
        const measured = measureMermaidSVG(svg);
        if (!measured) return;
        const viewport = document.createElement('div'); viewport.className = 'mermaid-viewport';
        svg.before(viewport); viewport.append(svg);
        const controls = createDiagramZoomControls('mermaid-tools', layout);
        host.prepend(controls.element);
        registerDiagramZoom(host, controls);
        const unavailableReason = diagramExportUnavailableReason(host);
        controls.setExportAvailable(unavailableReason === null, unavailableReason ?? 'external-svg');
        const entry: MermaidEntry = { host, svg, viewport, controls, width: measured.width, font: measured.font, relayout: layout };
        entries.push(entry);
        activeEntriesByHost.set(host, entry);
        svg.style.maxWidth = 'none'; svg.style.height = 'auto'; svg.style.display = 'block';
        resize?.observe(viewport);
        if (!options?.deferLayout) {
            layout();
        }
    };
    // Incremental Follow sync: prune detached/replaced hosts and attach newly appended Mermaid
    // hosts while preserving zoom factor and viewport scroll on all surviving prefix charts (W20-05).
    const sync = (): void => {
        for (let i = entries.length - 1; i >= 0; i--) {
            const entry = entries[i];
            const inFocus = !!entry.host.closest('body > section#diagram-focus[role="dialog"]');
            const stillMounted = entry.host.isConnected && (root.contains(entry.host) || inFocus);
            if (!stillMounted) {
                entries.splice(i, 1);
                if (activeEntriesByHost.get(entry.host) === entry) activeEntriesByHost.delete(entry.host);
                resize?.unobserve(entry.viewport);
                entry.controls.dispose();
                if (entry.viewport.isConnected && entry.svg.parentNode === entry.viewport) {
                    entry.viewport.replaceWith(entry.svg);
                }
            }
        }
        root.querySelectorAll<HTMLElement>('.mermaid').forEach(host => attachHost(host, { deferLayout: true }));
        layout();
    };
    const controller: MermaidRootController = { attach: attachHost, layout };
    activeControllersByRoot.set(root, controller);
    root.querySelectorAll<HTMLElement>('.mermaid').forEach(host => attachHost(host, { deferLayout: true }));
    const mutation = new MutationObserver(layout);
    mutation.observe(root, { attributes: true, attributeFilter: ['style', 'class'] });
    window.addEventListener('resize', layout);
    layout();
    const dispose = (() => {
        if (activeControllersByRoot.get(root) === controller) activeControllersByRoot.delete(root);
        resize?.disconnect(); mutation.disconnect(); window.removeEventListener('resize', layout);
        entries.forEach(entry => {
            if (activeEntriesByHost.get(entry.host) === entry) activeEntriesByHost.delete(entry.host);
            entry.controls.dispose();
            entry.viewport.replaceWith(entry.svg);
        });
    }) as MermaidLayoutHandle;
    dispose.sync = sync;
    return dispose;
}
