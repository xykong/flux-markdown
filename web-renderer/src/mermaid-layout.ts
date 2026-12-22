import { createDiagramZoomControls, registerDiagramZoom } from './diagram-zoom-controls';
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

const activeEntriesByHost = new WeakMap<HTMLElement, MermaidEntry>();
const activeControllersByRoot = new WeakMap<HTMLElement, (host: HTMLElement) => void>();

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

/** Rebinds an active Mermaid layout/zoom entry after theme refresh swaps the rendered SVG node. */
export function rebindMermaidSVG(host: HTMLElement, newSvg: SVGSVGElement): void {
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
    entry.relayout();
}

/**
 * Registers a Mermaid diagram host that received its first usable SVG after initial layout
 * (for example after recovering from a transient module-load failure on theme switch, W11-05).
 */
export function ensureMermaidLayoutHost(root: HTMLElement, host: HTMLElement): boolean {
    if (activeEntriesByHost.has(host)) return true;
    const attach = activeControllersByRoot.get(root);
    if (!attach) return false;
    attach(host);
    return activeEntriesByHost.has(host);
}

export function installMermaidLayout(root: HTMLElement): () => void {
    const entries: MermaidEntry[] = [];
    function layout(): void {
        const bodyFont = parseFloat(getComputedStyle(root).fontSize) || 16;
        for (const entry of entries) {
            const inFocusDialog = !!entry.host.closest('body > section#diagram-focus[role="dialog"]');
            const readingZoom = parseFloat(root.style.getPropertyValue('zoom')) || 1;
            // Fit against the column at 100%. When the viewport is hidden/collapsed (`clientWidth <= 0`),
            // pass `available = 0` so diagramScale uses the diagram's intrinsic size instead of clamping to 1px (W17).
            const available = entry.viewport.clientWidth > 0
                ? entry.viewport.clientWidth + root.clientWidth * (readingZoom - 1)
                : 0;
            const base = diagramScale(entry.width, inFocusDialog ? 0 : available, bodyFont, entry.font);
            const factor = entry.controls.factor;
            const width = `${entry.width * base * factor}px`;
            if (entry.svg.style.width !== width) entry.svg.style.width = width;
        }
    }
    const resize = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(layout);
    const attachHost = (host: HTMLElement): void => {
        if (activeEntriesByHost.has(host)) return;
        const svg = host.querySelector('svg');
        if (!svg) return;
        const measured = measureMermaidSVG(svg);
        if (!measured) return;
        const viewport = document.createElement('div'); viewport.className = 'mermaid-viewport';
        svg.before(viewport); viewport.append(svg);
        const controls = createDiagramZoomControls('mermaid-tools', layout);
        host.prepend(controls.element);
        registerDiagramZoom(host, controls);
        const entry: MermaidEntry = { host, svg, viewport, controls, width: measured.width, font: measured.font, relayout: layout };
        entries.push(entry);
        activeEntriesByHost.set(host, entry);
        svg.style.maxWidth = 'none'; svg.style.height = 'auto'; svg.style.display = 'block';
        resize?.observe(viewport);
        layout();
    };
    activeControllersByRoot.set(root, attachHost);
    root.querySelectorAll<HTMLElement>('.mermaid').forEach(attachHost);
    const mutation = new MutationObserver(layout);
    mutation.observe(root, { attributes: true, attributeFilter: ['style', 'class'] });
    window.addEventListener('resize', layout);
    layout();
    return () => {
        if (activeControllersByRoot.get(root) === attachHost) activeControllersByRoot.delete(root);
        resize?.disconnect(); mutation.disconnect(); window.removeEventListener('resize', layout);
        entries.forEach(entry => {
            if (activeEntriesByHost.get(entry.host) === entry) activeEntriesByHost.delete(entry.host);
            entry.controls.dispose();
            entry.viewport.replaceWith(entry.svg);
        });
    };
}
