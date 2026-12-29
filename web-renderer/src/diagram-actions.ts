import { diagramForHost, type DiagramExportUnavailableReason } from './diagram-zoom-controls';
import { createStandaloneIncidentFeedbackControls, feedbackGeneration, quickLookDocumentRecoveryTitle, validateFeedbackSourceRange, type ErrorKind } from './error-feedback';
import { collectStandaloneForeignObjectStylesDetailed, preloadBundledWebFonts } from './html-export';
import { parseSrcset } from './image-source';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { rendererLabels } from './renderer-strings';
import { sanitizeDetachedSVGDocument } from './safe-html';
import { resolveSVGExportDimensions } from './svg-image-layout';
import { workflowLabels, showWorkflowStatus } from './reading-workflow-ui';

function utf8ByteLength(value: string): number {
    if (typeof TextEncoder !== 'undefined') {
        return new TextEncoder().encode(value).length;
    }
    let bytes = 0;
    for (let i = 0; i < value.length; i++) {
        const code = value.charCodeAt(i);
        if (code < 0x80) bytes += 1;
        else if (code < 0x800) bytes += 2;
        else if (code >= 0xD800 && code <= 0xDBFF && i + 1 < value.length) {
            bytes += 4;
            i++;
        } else {
            bytes += 3;
        }
    }
    return bytes;
}

class BundledWebFontUnavailableError extends Error {
    constructor() {
        super('bundled web fonts unavailable for standalone diagram SVG');
        this.name = 'BundledWebFontUnavailableError';
    }
}

class DiagramExportBudgetExceededError extends Error {
    constructor() {
        super('diagram export budget exceeded');
        this.name = 'DiagramExportBudgetExceededError';
    }
}

let nextID = 0;
let nextClickSeq = 0;
let latestClickSeq = 0;
let latestCopyClickSeq = 0;
let latestClickGeneration = '';
const completed = new Map<string, {
    host?: Element;
    action: string;
    generation: string;
    status: string;
    clickSeq: number;
}>();
const expiredRequestIds = new Set<string>();
const pending = new Map<string, {
    host: Element;
    action: string;
    generation: string;
    acknowledged: boolean;
    ackStage?: 'none' | 'preflight' | 'openApp' | 'copy';
    clickSeq: number;
    timer?: ReturnType<typeof setTimeout>;
}>();
const preloadingHosts = new Map<Element, {
    action: string;
    generation: string;
    clickSeq: number;
}>();
const activeFailureNotices = new Map<Element, { element: HTMLElement; generation: string; dispose: () => void }>();
const hostSourceRanges = new WeakMap<Element, { lineStart: number; lineEnd: number }>();
let copyConfirmationTimeoutMs = 5000;
let saveAckTimeoutMs = 5000;
let copyExecutionTimeoutMs = 20000;

export function setDiagramExecutionTimeoutForTesting(ms: number): void {
    copyExecutionTimeoutMs = ms;
}

export function getRetainedDiagramHostCountForTesting(): number {
    const hosts = new Set<Element>();
    for (const entry of pending.values()) hosts.add(entry.host);
    for (const host of preloadingHosts.keys()) hosts.add(host);
    for (const host of activeFailureNotices.keys()) hosts.add(host);
    for (const entry of completed.values()) {
        if (entry.host) hosts.add(entry.host);
    }
    return hosts.size;
}

/**
 * Records a diagram host's originating source line range (e.g. from an SVG image's containing
 * paragraph) without duplicating `[data-source-line]` DOM targets, so the range survives moving
 * the host into `#diagram-focus` (W16-08).
 */
export function recordDiagramHostSourceRange(host: Element, from: Element | null): void {
    if (!from) return;
    const startRaw = from.getAttribute('data-source-line');
    const endRaw = from.getAttribute('data-source-line-end') ?? startRaw;
    const lineStart = startRaw ? Number.parseInt(startRaw, 10) : NaN;
    const lineEnd = endRaw ? Number.parseInt(endRaw, 10) : NaN;
    if (Number.isInteger(lineStart) && lineStart > 0) {
        const safeEnd = Number.isInteger(lineEnd) && lineEnd >= lineStart ? lineEnd : lineStart;
        hostSourceRanges.set(host, { lineStart, lineEnd: safeEnd });
    }
}

function clearHostDiagramActionFailure(host: Element): void {
    const existing = activeFailureNotices.get(host);
    if (existing) {
        existing.dispose();
        existing.element.remove();
        activeFailureNotices.delete(host);
    }
}

function diagramErrorKindForHost(host: Element, action: string): ErrorKind {
    if (action === 'copy') return 'copy';
    if (host.classList.contains('mermaid') || host.closest('.mermaid')) return 'mermaid';
    if (host.classList.contains('vega-diagram') || host.closest('.vega-diagram')) return 'vega';
    if (host.classList.contains('graphviz-diagram') || host.closest('.graphviz-diagram')) return 'graphviz';
    if (host.classList.contains('typst-math-block') || host.closest('.typst-math-block')) return 'typst';
    return 'images';
}

function readBoundedSourceRange(host: Element): { lineStart?: number; lineEnd?: number } {
    const stored = hostSourceRanges.get(host);
    if (stored) {
        return validateFeedbackSourceRange(stored.lineStart, stored.lineEnd);
    }
    const sourceEl = host.hasAttribute('data-source-line') ? host : host.closest('[data-source-line]');
    if (!sourceEl) return {};
    const startRaw = sourceEl.getAttribute('data-source-line');
    const endRaw = sourceEl.getAttribute('data-source-line-end') ?? startRaw;
    const lineStart = startRaw ? Number.parseInt(startRaw, 10) : NaN;
    const lineEnd = endRaw ? Number.parseInt(endRaw, 10) : NaN;
    return validateFeedbackSourceRange(lineStart, lineEnd);
}

/**
 * Mounts a persistent, dismissible, owned failure notice beside the originating diagram (and inside
 * `#diagram-focus` when focused) with explicit Retry + contextual Report/Review controls (W14-10).
 */
function showHostDiagramActionFailure(
    host: Element,
    action: string,
    options?: { message?: string; allowRetry?: boolean; reason?: string; alternativeRecovery?: boolean }
): void {
    if (!host.isConnected) return;
    clearHostDiagramActionFailure(host);
    const lbl = rendererLabels();
    const notice = document.createElement('div');
    notice.className = 'diagram-action-error';
    notice.setAttribute('role', 'alert');
    markRendererOwned(notice, 'ui-control');
    markRendererOwned(notice, 'error-node');

    const msg = document.createElement('span');
    msg.className = 'diagram-action-error-message';
    msg.textContent = options?.message ?? lbl.diagramActionFailed;

    const dismissBtn = document.createElement('button');
    dismissBtn.type = 'button';
    dismissBtn.className = 'diagram-action-error-dismiss';
    dismissBtn.textContent = lbl.dismiss;
    dismissBtn.addEventListener('click', ev => {
        ev.preventDefault();
        ev.stopPropagation();
        clearHostDiagramActionFailure(host);
    });

    const { lineStart, lineEnd } = readBoundedSourceRange(host);
    const feedback = createStandaloneIncidentFeedbackControls({
        kind: diagramErrorKindForHost(host, action),
        reason: options?.reason ?? 'operationFailed',
        lineStart,
        lineEnd,
        extraClassName: 'diagram-action-error-feedback',
    });

    if (options?.allowRetry !== false) {
        const retryBtn = document.createElement('button');
        retryBtn.type = 'button';
        retryBtn.className = 'diagram-action-error-retry';
        retryBtn.textContent = lbl.retry;
        retryBtn.addEventListener('click', ev => {
            ev.preventDefault();
            ev.stopPropagation();
            clearHostDiagramActionFailure(host);
            requestDiagramAction(host, action);
        });
        notice.append(msg, retryBtn, feedback.controls, dismissBtn);
    } else if (options?.alternativeRecovery) {
        // W33-08: Provide a localized, keyboard-accessible executable primary recovery action
        // (Export HTML… in the app, or Open in FluxMarkdown / Reveal in Finder on preview surfaces)
        // when standalone SVG export exceeds the 8 MB limit.
        const recoverBtn = document.createElement('button');
        recoverBtn.type = 'button';
        recoverBtn.className = 'diagram-action-error-recover';
        const ctx = document.documentElement.getAttribute('data-context');
        recoverBtn.textContent = (ctx === 'quicklook' || ctx === 'finder')
            ? quickLookDocumentRecoveryTitle()
            : lbl.exportHtml;
        recoverBtn.addEventListener('click', ev => {
            ev.preventDefault();
            ev.stopPropagation();
            if (!feedback.recover()) {
                showWorkflowStatus(workflowLabels().actionUnavailable);
            }
        });
        notice.append(msg, recoverBtn, feedback.controls, dismissBtn);
    } else {
        notice.append(msg, feedback.controls, dismissBtn);
    }
    host.appendChild(notice);
    activeFailureNotices.set(host, { element: notice, generation: feedbackGeneration(), dispose: feedback.dispose });
}

/**
 * Removes redundant unnamespaced `xmlns` attributes on non-root descendants whose value already
 * matches `el.namespaceURI` so `XMLSerializer` emits strictly well-formed XML without duplicate
 * `xmlns` declarations on Mermaid HTML labels inside `<foreignObject>` (W14-21).
 */
function normalizeDescendantXMLNamespaces(svg: SVGSVGElement): void {
    svg.querySelectorAll('*').forEach(el => {
        const ns = el.namespaceURI;
        if (!ns) return;
        for (const attr of Array.from(el.attributes)) {
            if (attr.namespaceURI === null && attr.name === 'xmlns' && attr.value === ns) {
                el.removeAttributeNode(attr);
            }
        }
    });
}

/** Test seam for deterministic clipboard confirmation expiry without long waits (W13-13). */
export function setDiagramCopyTimeoutForTesting(ms: number): void {
    copyConfirmationTimeoutMs = ms;
}

/** Test seam for deterministic unacknowledged Save request recovery without long waits (W23-16). */
export function setDiagramSaveAckTimeoutForTesting(ms: number): void {
    saveAckTimeoutMs = ms;
}

function splitSVGDataSource(source: string): { base: string; fragment: string } {
    const comma = source.indexOf(',');
    if (comma < 0) return { base: source, fragment: '' };
    const hash = source.indexOf('#', comma + 1);
    if (hash < 0) return { base: source, fragment: '' };
    return { base: source.slice(0, hash), fragment: source.slice(hash + 1) };
}

function decodeSVGDataURI(base: string): { svg: SVGSVGElement; viewIdMap: Map<string, string> } | null {
    if (!/^data:image\/svg\+xml[;,]/i.test(base)) return null;
    const comma = base.indexOf(',');
    if (comma < 0) return null;
    try {
        const xml = /;base64$/i.test(base.slice(0, comma))
            ? new TextDecoder().decode(Uint8Array.from(atob(base.slice(comma + 1)), c => c.charCodeAt(0)))
            : decodeURIComponent(base.slice(comma + 1));
        // Validate XML well-formedness, protect local IDs against DOMPurify clobbering drops,
        // and refuse export if any `<use>` target was lost or any stylesheet/ID reference could
        // not be rewritten faithfully during sanitization (W18-12, R60 W-F03, R61 W-F09).
        const sanitized = sanitizeDetachedSVGDocument(xml);
        if (!sanitized || sanitized.lostUseTargets || sanitized.unrewritableIdReferences) return null;
        return { svg: sanitized.svg, viewIdMap: sanitized.viewIdMap };
    } catch {
        return null;
    }
}

/**
 * Resolves supported SVG view fragments (`#<viewId>` targeting a `<view>` element, or
 * `#svgView(viewBox(x,y,w,h)[;preserveAspectRatio(...)])`) onto the root `<svg>`.
 * Returns `false` if a fragment is present but unsupported or unresolvable so we never
 * silently export the wrong crop.
 */
function applySVGViewFragment(
    svg: SVGSVGElement,
    rawFragment: string,
    viewIdMap?: ReadonlyMap<string, string>
): boolean {
    if (!rawFragment) return true;
    let fragment = rawFragment;
    try { fragment = decodeURIComponent(rawFragment); } catch { /* keep literal */ }
    if (!fragment || /^gh-(?:dark|light)-mode-only$/i.test(fragment)) return true;

    const svgViewMatch = /^svgView\((.*)\)$/i.exec(fragment);
    if (svgViewMatch) {
        const params = svgViewMatch[1].split(';').map(s => s.trim()).filter(Boolean);
        if (!params.length) return false;
        let applied = false;
        for (const param of params) {
            const vb = /^viewBox\(\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?(?:\s*,\s*|\s+)[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?(?:\s*,\s*|\s+)[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?(?:\s*,\s*|\s+)[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)\s*\)$/i.exec(param);
            if (vb) {
                const nums = vb[1].split(/[\s,]+/).map(Number);
                if (nums.length !== 4 || !nums.every(Number.isFinite) || nums[2] <= 0 || nums[3] <= 0) return false;
                svg.setAttribute('viewBox', nums.join(' '));
                svg.setAttribute('width', String(nums[2]));
                svg.setAttribute('height', String(nums[3]));
                svg.style.removeProperty('width');
                svg.style.removeProperty('height');
                svg.style.setProperty('width', `${nums[2]}px`);
                svg.style.setProperty('height', `${nums[3]}px`);
                applied = true;
                continue;
            }
            const par = /^preserveAspectRatio\(\s*([a-zA-Z0-9\s]+)\s*\)$/i.exec(param);
            if (par) {
                svg.setAttribute('preserveAspectRatio', par[1].trim());
                applied = true;
                continue;
            }
            // Any unsupported svgView parameter (e.g., transform/zoomAndPan/viewTarget) cannot be faithfully cropped.
            return false;
        }
        return applied;
    }

    // Named `<view id="...">` fragment (resolving any clobbering view ID remapped during sanitization).
    const resolvedViewId = viewIdMap?.get(fragment) ?? fragment;
    const views = Array.from(svg.querySelectorAll('view'));
    const matchingView = views.find(v => v.getAttribute('id') === resolvedViewId);
    if (!matchingView) return false;
    const vbAttr = (matchingView.getAttribute('viewBox') || '').trim();
    const nums = vbAttr.split(/[\s,]+/).map(Number);
    if (nums.length !== 4 || !nums.every(Number.isFinite) || nums[2] <= 0 || nums[3] <= 0) return false;
    svg.setAttribute('viewBox', nums.join(' '));
    svg.setAttribute('width', String(nums[2]));
    svg.setAttribute('height', String(nums[3]));
    svg.style.removeProperty('width');
    svg.style.removeProperty('height');
    svg.style.setProperty('width', `${nums[2]}px`);
    svg.style.setProperty('height', `${nums[3]}px`);
    const par = matchingView.getAttribute('preserveAspectRatio');
    if (par) svg.setAttribute('preserveAspectRatio', par);
    return true;
}

/** Returns true when `host` contains a renderer-owned formula failure (e.g. Mermaid KaTeX error — W19-07). */
export function hostHasOwnedFormulaFailure(host: Element): boolean {
    for (const node of Array.from(host.querySelectorAll('.katex-error, .math-error, .flux-math-error'))) {
        if (isRendererOwned(node, 'error-node')) return true;
    }
    return false;
}

/** Returns true when an SVG contains any SVG `<image>` or HTML `<img>` inside `<foreignObject>` referencing an unembedded external/linked resource (W24-13, W29-12). */
export function svgHasUnembeddedLinkedImages(svg: SVGSVGElement): boolean {
    const images = Array.from(svg.querySelectorAll('image'));
    for (const imgEl of images) {
        const href = imgEl.hasAttribute('href')
            ? (imgEl.getAttribute('href') ?? '').trim()
            : (imgEl.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? imgEl.getAttribute('xlink:href') ?? '').trim();
        if (!href) continue;
        if (href.startsWith('#')) continue;
        if (/^data:image\//i.test(href)) continue;
        return true;
    }
    const htmlImages = Array.from(svg.querySelectorAll('img'));
    for (const imgEl of htmlImages) {
        const src = (imgEl.getAttribute('src') ?? '').trim();
        if (src && !/^data:image\//i.test(src)) return true;
        const srcset = (imgEl.getAttribute('srcset') ?? '').trim();
        if (srcset) {
            // W30-08: Use shared `parseSrcset` so embedded `data:image/...;base64,...` candidates
            // are never split on the comma inside the data URI header.
            const candidates = parseSrcset(srcset);
            if (candidates.length === 0 || candidates.some(candidate => !/^data:image\//i.test(candidate.url.trim()))) {
                return true;
            }
        }
    }
    const pictureSources = Array.from(svg.querySelectorAll('picture > source[srcset]'));
    for (const sourceEl of pictureSources) {
        const srcset = (sourceEl.getAttribute('srcset') ?? '').trim();
        if (!srcset) continue;
        const candidates = parseSrcset(srcset);
        if (candidates.length === 0 || candidates.some(candidate => !/^data:image\//i.test(candidate.url.trim()))) {
            return true;
        }
    }
    return false;
}

const cachedImageExportUnavailability = new WeakMap<
    HTMLImageElement,
    { rawSource: string; reason: DiagramExportUnavailableReason | null }
>();

/**
 * Shared exportability check used by toolbar controls, Diagram Focus, and `requestDiagramAction` (W24-13).
 * Returns `null` when standalone SVG/PNG export is supported, or a localized unavailability reason.
 */
export function diagramExportUnavailableReason(host: Element): DiagramExportUnavailableReason | null {
    const entry = diagramForHost(host);
    if (!entry) return 'external-svg';
    if (hostHasOwnedFormulaFailure(host)) return 'formula-error';
    if (entry.drawing instanceof SVGSVGElement) {
        if (svgHasUnembeddedLinkedImages(entry.drawing)) return 'linked-image';
        return resolveSVGExportDimensions(entry.drawing) !== null ? null : 'unknown-dimensions';
    }
    const img = entry.drawing as HTMLImageElement;
    const rawSource = img.currentSrc || img.src || img.getAttribute('src') || '';
    const cached = cachedImageExportUnavailability.get(img);
    if (cached && cached.rawSource === rawSource) {
        return cached.reason;
    }
    const computeReason = (): DiagramExportUnavailableReason | null => {
        const { base, fragment } = splitSVGDataSource(rawSource);
        if (!/^data:image\/svg\+xml[;,]/i.test(base)) return 'external-svg';
        const decoded = decodeSVGDataURI(base);
        if (!decoded) return 'external-svg';
        const { svg: parsed, viewIdMap } = decoded;
        if (svgHasUnembeddedLinkedImages(parsed)) return 'linked-image';
        if (fragment && !/^gh-(?:dark|light)-mode-only$/i.test(fragment)) {
            if (!applySVGViewFragment(parsed, fragment, viewIdMap)) return 'external-svg';
        }
        return resolveSVGExportDimensions(parsed) !== null ? null : 'unknown-dimensions';
    };
    const reason = computeReason();
    cachedImageExportUnavailability.set(img, { rawSource, reason });
    return reason;
}

export function canExportDiagramHost(host: Element): boolean {
    return diagramExportUnavailableReason(host) === null;
}

export function diagramSVG(host: Element): string {
    const entry = diagramForHost(host);
    if (!entry) throw new Error('diagram unavailable');
    if (hostHasOwnedFormulaFailure(host)) throw new Error('diagram contains formula error');
    let svg: SVGSVGElement;
    if (entry.drawing instanceof SVGSVGElement) {
        // Temporarily remove ONLY renderer-owned search highlight classes from the live SVG while
        // sampling computed styles so Find highlights never leak into exported PNG/SVG while authored
        // Mermaid classes (e.g. `classDef search-highlight`) stay intact (W5-06, W30-15, WR-08).
        const temporarilyCleared: Array<{ el: Element; removed: string[] }> = [];
        const ownedHighlightWrapperIndices: number[] = [];
        const ownedFeedbackControlIndices: number[] = [];
        const ownedFeedbackRegionIndices: number[] = [];
        const allOriginals = [entry.drawing, ...Array.from(entry.drawing.querySelectorAll('*'))];
        for (let idx = 0; idx < allOriginals.length; idx++) {
            const node = allOriginals[idx];
            if (node !== entry.drawing) {
                if (isRendererOwned(node, 'search-highlight')) {
                    ownedHighlightWrapperIndices.push(idx);
                }
                if (isRendererOwned(node, 'ui-control') && node.classList.contains('error-feedback-controls')) {
                    ownedFeedbackControlIndices.push(idx);
                }
                if (isRendererOwned(node, 'ui-wrapper') && node.classList.contains('error-feedback-region')) {
                    ownedFeedbackRegionIndices.push(idx);
                }
            }
            const removed: string[] = [];
            if (isRendererOwned(node, 'svg-search-highlight') && node.classList.contains('svg-search-highlight')) {
                removed.push('svg-search-highlight');
            }
            if (isRendererOwned(node, 'math-search-highlight') && node.classList.contains('math-search-highlight')) {
                removed.push('math-search-highlight');
            }
            if (isRendererOwned(node, 'search-highlight') && node.classList.contains('search-highlight')) {
                removed.push('search-highlight');
            }
            if (isRendererOwned(node, 'search-active') && node.classList.contains('search-highlight-active')) {
                removed.push('search-highlight-active');
            }
            if (removed.length > 0) {
                node.classList.remove(...removed);
                temporarilyCleared.push({ el: node, removed });
            }
        }
        try {
            svg = entry.drawing.cloneNode(true) as SVGSVGElement;
            const clones = [svg, ...Array.from(svg.querySelectorAll('*'))];
            const properties = ['font-family', 'font-size', 'font-weight', 'font-style', 'color', 'fill', 'stroke', 'stroke-width', 'stroke-dasharray', 'opacity', 'text-anchor', 'dominant-baseline', 'display', 'white-space', 'line-height', 'padding', 'margin', 'background-color', 'border-radius', 'box-sizing', 'filter', 'marker-start', 'marker-mid', 'marker-end', 'stop-color', 'stop-opacity', 'stroke-linecap', 'stroke-linejoin'];
            const foreignObjectLayoutProperties = [
                'position', 'top', 'right', 'bottom', 'left', 'vertical-align',
                'text-align', 'border-top-width', 'border-top-style', 'border-top-color',
                'border-bottom-width', 'border-bottom-style', 'border-bottom-color',
                'transform', 'transform-origin', 'width', 'height', 'min-width', 'min-height',
            ];
            allOriginals.forEach((node, index) => {
                const style = getComputedStyle(node), clone = clones[index] as SVGElement;
                for (const property of properties) { const value = style.getPropertyValue(property); if (value) clone.style.setProperty(property, value.replace(/url\(["']?[^)"']*#([^)"']+)["']?\)/g, 'url(#$1)')); }
                if (node !== entry.drawing && node.closest('foreignObject')) {
                    for (const property of foreignObjectLayoutProperties) {
                        const value = style.getPropertyValue(property);
                        if (value) clone.style.setProperty(property, value);
                    }
                }
            });
            // Unwrap owned Find highlight wrappers (spans/marks) in reverse document order AFTER
            // style sampling so live DOM stays untouched and genuine label spans survive (W30-15).
            for (let k = ownedHighlightWrapperIndices.length - 1; k >= 0; k--) {
                const cloneNode = clones[ownedHighlightWrapperIndices[k]];
                if (cloneNode?.parentNode) {
                    cloneNode.replaceWith(...Array.from(cloneNode.childNodes));
                }
            }
            // Strip ONLY renderer-owned feedback chrome (never authored Mermaid nodes using
            // `classDef error-feedback-controls` / `.error-feedback-region` — WR-03).
            const ownedControlClones = ownedFeedbackControlIndices.map(idx => clones[idx]);
            const ownedRegionClones = ownedFeedbackRegionIndices.map(idx => clones[idx]);
            for (let k = ownedControlClones.length - 1; k >= 0; k--) {
                ownedControlClones[k]?.remove();
            }
            for (let k = ownedRegionClones.length - 1; k >= 0; k--) {
                const region = ownedRegionClones[k];
                if (region?.parentNode) {
                    region.replaceWith(...Array.from(region.childNodes));
                }
            }
            // Embed scoped KaTeX / foreignObject stylesheet layout rules and cached @font-face
            // resources so standalone Mermaid exports preserve stacked math labels (W22-19),
            // failing explicitly when any bundled font required by this SVG is not embedded (W23-03).
            if (svg.querySelector('foreignObject')) {
                const { css: embeddedCss, unresolvedBundledFonts } = collectStandaloneForeignObjectStylesDetailed(svg);
                if (unresolvedBundledFonts.length > 0) {
                    throw new BundledWebFontUnavailableError();
                }
                if (embeddedCss) {
                    const styleEl = document.createElementNS('http://www.w3.org/2000/svg', 'style');
                    styleEl.setAttribute('type', 'text/css');
                    styleEl.textContent = embeddedCss;
                    svg.insertBefore(styleEl, svg.firstChild);
                }
            }
        } finally {
            for (const { el, removed } of temporarilyCleared) {
                el.classList.add(...removed);
            }
        }
    } else {
        const rawSource = (entry.drawing as HTMLImageElement).currentSrc || (entry.drawing as HTMLImageElement).src || (entry.drawing as HTMLImageElement).getAttribute('src') || '';
        const { base, fragment } = splitSVGDataSource(rawSource);
        const decoded = decodeSVGDataURI(base);
        if (!decoded) throw new Error('SVG source unavailable');
        if (!applySVGViewFragment(decoded.svg, fragment, decoded.viewIdMap)) throw new Error('SVG view fragment unsupported');
        svg = decoded.svg;
    }
    const dims = resolveSVGExportDimensions(svg);
    if (!dims) throw new Error('diagram dimensions unavailable');
    if (svgHasUnembeddedLinkedImages(svg)) throw new Error('diagram contains linked images');
    const { width, height } = dims;
    if (!svg.getAttribute('viewBox')?.trim()) {
        // Synthesize explicit root viewBox for SVGs lacking one so scaled PNG rasterization never clips (S5-23).
        svg.setAttribute('viewBox', `0 0 ${width} ${height}`);
    }
    // Remove any null-namespace `xmlns` attribute on the root `<svg>` and set it in the XMLNS
    // namespace so `XMLSerializer` never emits duplicate `xmlns` declarations on HTML-parsed SVGs (W29-13).
    for (const attr of Array.from(svg.attributes)) {
        if (attr.namespaceURI === null && attr.name === 'xmlns') {
            svg.removeAttributeNode(attr);
        }
    }
    svg.setAttributeNS('http://www.w3.org/2000/xmlns/', 'xmlns', 'http://www.w3.org/2000/svg');
    svg.setAttribute('width', String(width)); svg.setAttribute('height', String(height));
    svg.style.width = width + 'px'; svg.style.height = height + 'px'; svg.style.maxWidth = 'none'; svg.style.margin = '0'; svg.style.display = 'block';
    // Preserve authored backgrounds on referenced SVG images (and any inline SVG carrying an explicit
    // non-transparent background) so light-text-on-dark drawings never vanish against a light page (W17-02).
    if (entry.drawing instanceof SVGSVGElement) {
        const existingBg = (svg.style.backgroundColor || '').trim().toLowerCase();
        const hasExplicitBg = existingBg !== '' && existingBg !== 'transparent' && existingBg !== 'rgba(0, 0, 0, 0)';
        if (!hasExplicitBg) {
            svg.style.backgroundColor = getComputedStyle(document.body).backgroundColor;
        }
    }
    normalizeDescendantXMLNamespaces(svg);
    const result = new XMLSerializer().serializeToString(svg);
    if (utf8ByteLength(result) > 8 * 1024 * 1024) throw new DiagramExportBudgetExceededError();
    return result;
}
export function pruneDiagramActions(activeGeneration?: string): void {
    for (const [id, entry] of pending) {
        if (!entry.host.isConnected || (activeGeneration !== undefined && entry.generation !== activeGeneration)) {
            if (entry.timer !== undefined) clearTimeout(entry.timer);
            pending.delete(id);
            clearHostDiagramActionFailure(entry.host);
        }
    }
    for (const [host, entry] of Array.from(preloadingHosts.entries())) {
        if (!host.isConnected || (activeGeneration !== undefined && entry.generation !== activeGeneration)) {
            preloadingHosts.delete(host);
        }
    }
    // Dispose standalone failure notices whose host or notice is no longer connected or belongs
    // to a superseded generation so module-level language scanners never retain detached trees (W15-15).
    for (const [host, noticeEntry] of Array.from(activeFailureNotices.entries())) {
        if (!host.isConnected || !noticeEntry.element.isConnected || (activeGeneration !== undefined && noticeEntry.generation !== activeGeneration)) {
            noticeEntry.dispose();
            noticeEntry.element.remove();
            activeFailureNotices.delete(host);
        }
    }
    // Release detached or superseded completed host references so replaced DOM subtrees are never
    // retained by completed receipt records (W25-17).
    for (const [id, entry] of Array.from(completed.entries())) {
        if (activeGeneration !== undefined && entry.generation !== activeGeneration) {
            completed.delete(id);
            continue;
        }
        if (entry.host && !entry.host.isConnected) {
            completed.delete(id);
        }
    }
    if (activeGeneration !== undefined && activeGeneration !== latestClickGeneration) {
        latestClickSeq = 0;
        latestCopyClickSeq = 0;
        latestClickGeneration = activeGeneration;
    }
}

/** Disposes all pending diagram actions and standalone failure notices on surface reset (W16-15). */
export function disposeAllDiagramActions(): void {
    for (const [, entry] of pending) {
        if (entry.timer !== undefined) clearTimeout(entry.timer);
    }
    pending.clear();
    preloadingHosts.clear();
    for (const [, noticeEntry] of activeFailureNotices) {
        noticeEntry.dispose();
        noticeEntry.element.remove();
    }
    activeFailureNotices.clear();
    completed.clear();
    expiredRequestIds.clear();
    latestClickSeq = 0;
    latestCopyClickSeq = 0;
    latestClickGeneration = '';
}

function recordExpiredRequestId(id: string): void {
    expiredRequestIds.add(id);
    while (expiredRequestIds.size > 100) {
        const oldest = expiredRequestIds.values().next().value;
        if (oldest === undefined) break;
        expiredRequestIds.delete(oldest);
    }
}

export function requestDiagramAction(host: Element, action: string): void {
    if (!['copy', 'png', 'svg'].includes(action)) return;
    if (!canExportDiagramHost(host)) return;
    const generation = feedbackGeneration();
    pruneDiagramActions(generation);
    if (preloadingHosts.has(host) || Array.from(pending.values()).some(value => value.host === host)) return;
    clearHostDiagramActionFailure(host);
    // Separate UI click order (`clickSeq`, governing HUD ownership and clipboard supersession)
    // from native transport IDs (`nextID`, allocated only when actually posting to Swift so a
    // delayed font preload never posts a lower transport ID after a newer action — W24-11).
    const clickSeq = ++nextClickSeq;
    latestClickSeq = clickSeq;
    latestClickGeneration = generation;
    if (action === 'copy') {
        latestCopyClickSeq = clickSeq;
    }
    const bridge = window.webkit?.messageHandlers?.diagramAction;
    if (!bridge) {
        showWorkflowStatus(workflowLabels().actionUnavailable);
        showHostDiagramActionFailure(host, action);
        return;
    }
    const isLatestHudOwner = (): boolean =>
        generation === feedbackGeneration() && generation === latestClickGeneration && clickSeq >= latestClickSeq;

    const postPreparedSVG = (svg: string): void => {
        // Supersede outdated clipboard writes if a newer Copy PNG started while fonts were loading,
        // while keeping independent Save SVG/PNG actions valid (W24-11).
        if (action === 'copy' && generation === latestClickGeneration && clickSeq < latestCopyClickSeq) {
            return;
        }
        const transportId = String(++nextID);
        // Bound unacknowledged requests (both clipboard copies AND save handoffs) so a lost
        // native reply never permanently locks the diagram host, while clearing the timer as soon
        // as an interactive save panel is acknowledged so open panels never expire (W13-13, W23-16, W24-02).
        const timeoutMs = action === 'copy' ? copyConfirmationTimeoutMs : saveAckTimeoutMs;
        const timer = setTimeout(() => {
            const active = pending.get(transportId);
            if (!active || active.generation !== generation || active.acknowledged) return;
            pending.delete(transportId);
            recordExpiredRequestId(transportId);
            if (generation === feedbackGeneration()) {
                // Keep failure actionable beside originating host A without overwriting newer HUD status on B (W14-10, W14-18).
                showHostDiagramActionFailure(active.host, active.action);
                if (isLatestHudOwner()) {
                    showWorkflowStatus(workflowLabels().actionUnavailable);
                }
            }
        }, timeoutMs);
        pending.set(transportId, { host, action, generation, acknowledged: false, clickSeq, timer });
        if (isLatestHudOwner()) {
            showWorkflowStatus(workflowLabels().preparing);
        }
        try {
            bridge.postMessage({ id: transportId, generation, action, svg });
        } catch {
            // Transport failure: clean up pending state and mount persistent contextual failure controls
            // without re-posting to the same failing bridge (W10-22, W14-10).
            clearTimeout(timer);
            pending.delete(transportId);
            if (isLatestHudOwner()) {
                showWorkflowStatus(workflowLabels().actionUnavailable);
            }
            showHostDiagramActionFailure(host, action);
        }
    };

    const handleDeterministicSerializationError = (err: unknown): void => {
        // Never send an empty `svg: ''` payload to native destination selection (W24-12);
        // surface an accessible local explanation, executable primary recovery, and contextual
        // feedback controls instead (W33-08).
        const overBudget = err instanceof DiagramExportBudgetExceededError;
        showHostDiagramActionFailure(host, action, {
            message: overBudget ? rendererLabels().diagramExportTooLarge : rendererLabels().diagramActionFailed,
            allowRetry: !overBudget,
            alternativeRecovery: overBudget,
            reason: overBudget ? 'exportLimit' : 'operationFailed',
        });
        if (isLatestHudOwner()) {
            showWorkflowStatus(overBudget ? rendererLabels().diagramExportTooLarge : workflowLabels().actionUnavailable);
        }
    };

    let svg: string;
    try {
        svg = diagramSVG(host);
    } catch (err) {
        if (err instanceof BundledWebFontUnavailableError) {
            // Attempt one on-demand bundled font preload without reserving a transport ID yet so
            // any concurrent diagram action posts cleanly with a monotonic native ID (W23-03, W24-11).
            const preloadEntry = { action, generation, clickSeq };
            preloadingHosts.set(host, preloadEntry);
            if (isLatestHudOwner()) {
                showWorkflowStatus(workflowLabels().preparing);
            }
            void preloadBundledWebFonts().catch(() => false).then(loaded => {
                if (preloadingHosts.get(host) !== preloadEntry) return;
                preloadingHosts.delete(host);
                if (generation !== feedbackGeneration() || !host.isConnected) return;
                if (loaded) {
                    try {
                        const readySvg = diagramSVG(host);
                        postPreparedSVG(readySvg);
                        return;
                    } catch (retryErr) {
                        handleDeterministicSerializationError(retryErr);
                        return;
                    }
                }
                showHostDiagramActionFailure(host, action);
                if (isLatestHudOwner()) {
                    showWorkflowStatus(workflowLabels().actionUnavailable);
                }
            });
            return;
        }
        handleDeterministicSerializationError(err);
        return;
    }
    postPreparedSVG(svg);
}
export function diagramActionResult(id: string, generation: string, status: string, effectiveAction?: string): void {
    if (expiredRequestIds.has(id)) return;
    const armBoundedExecutionTimeout = (
        requestId: string,
        entry: { host: Element; action: string; generation: string; acknowledged: boolean; clickSeq: number; timer?: ReturnType<typeof setTimeout> }
    ): void => {
        if (entry.timer !== undefined) {
            clearTimeout(entry.timer);
            entry.timer = undefined;
        }
        entry.timer = setTimeout(() => {
            const active = pending.get(requestId);
            if (!active || active !== entry || active.generation !== generation) return;
            pending.delete(requestId);
            recordExpiredRequestId(requestId);
            if (generation === feedbackGeneration()) {
                showHostDiagramActionFailure(active.host, active.action);
                if (generation === latestClickGeneration && active.clickSeq >= latestClickSeq) {
                    showWorkflowStatus(workflowLabels().actionUnavailable);
                }
            }
        }, copyExecutionTimeoutMs);
    };
    // Interactive save panel acknowledgement (`panelOpen` or save `acknowledged`) clears the
    // unacknowledged timeout while keeping duplicate-submission protection; non-interactive async
    // copy/preflight/handoff acknowledgements arm bounded per-stage execution caps so distinct
    // native preflight (<=15s) and broker launch (<=8s) stages never falsely trip a single 20s
    // watchdog, while duplicate acknowledgements of an already-started stage cannot extend it (W23-16, W24-02, W25-06, Q25-05, Q34-03).
    if (status === 'acknowledged' || status === 'panelOpen') {
        const request = pending.get(id);
        if (!request || request.generation !== generation) return;
        const currentStage = request.ackStage ?? 'none';
        if (status === 'panelOpen') {
            if (request.timer !== undefined) {
                clearTimeout(request.timer);
                request.timer = undefined;
            }
            request.acknowledged = true;
            return;
        }
        if (effectiveAction === 'preflight') {
            // Only enter preflight stage once from initial unacknowledged state.
            if (currentStage !== 'none') return;
            request.acknowledged = true;
            request.ackStage = 'preflight';
            armBoundedExecutionTimeout(id, request);
            return;
        }
        if (effectiveAction === 'openApp') {
            // Allow transitioning from initial or preflight into the bounded host-launch stage once.
            if (currentStage !== 'none' && currentStage !== 'preflight') return;
            request.acknowledged = true;
            request.ackStage = 'openApp';
            armBoundedExecutionTimeout(id, request);
            return;
        }
        if (request.action === 'copy' || effectiveAction === 'copy') {
            if (currentStage === 'copy') return;
            request.acknowledged = true;
            request.ackStage = 'copy';
            armBoundedExecutionTimeout(id, request);
            return;
        }
        if (request.timer !== undefined) {
            clearTimeout(request.timer);
            request.timer = undefined;
        }
        request.acknowledged = true;
        return;
    }
    // Explicit native retry reactivation (e.g. native Try Again alert or Quick Look Copy PNG
    // fallback after a prior `failed` outcome) reactivates this ID without loosening rejection
    // of unsolicited duplicate or contradictory terminal replies (W24-10, W25-06, W25-07).
    if (status === 'retrying' || status === 'retryingCopy') {
        const prev = completed.get(id);
        if (!prev || prev.generation !== generation || prev.status !== 'failed' || !prev.host) return;
        if (generation !== feedbackGeneration() || !prev.host.isConnected) return;
        completed.delete(id);
        clearHostDiagramActionFailure(prev.host);
        const retryAction = (status === 'retryingCopy' || effectiveAction === 'copy') ? 'copy' : prev.action;
        const retryClickSeq = ++nextClickSeq;
        latestClickSeq = retryClickSeq;
        latestClickGeneration = generation;
        if (retryAction === 'copy') {
            latestCopyClickSeq = retryClickSeq;
        }
        const reactivated: {
            host: Element;
            action: string;
            generation: string;
            acknowledged: boolean;
            clickSeq: number;
            timer?: ReturnType<typeof setTimeout>;
        } = {
            host: prev.host,
            action: retryAction,
            generation,
            acknowledged: true,
            clickSeq: retryClickSeq,
        };
        pending.set(id, reactivated);
        if (retryAction === 'copy') {
            armBoundedExecutionTimeout(id, reactivated);
        }
        showWorkflowStatus(workflowLabels().preparing);
        return;
    }
    if (status !== 'copied' && status !== 'saved' && status !== 'cancelled' && status !== 'openApp' && status !== 'failed') return;
    const request = pending.get(id);
    const prevCompleted = completed.get(id);
    let resultClickSeq = 0;
    if (request) {
        if (request.generation !== generation) return;
        if (request.timer !== undefined) clearTimeout(request.timer);
        if (status === 'copied' || status === 'saved' || status === 'cancelled' || status === 'openApp') {
            clearHostDiagramActionFailure(request.host);
        }
        resultClickSeq = request.clickSeq;
        pending.delete(id);
        // Retain a live DOM host reference ONLY for retryable `failed` receipts; terminal
        // successes, cancellations, and openApp handoffs retain scalar metadata only (W25-17).
        completed.set(id, {
            host: status === 'failed' ? request.host : undefined,
            action: request.action,
            generation,
            status,
            clickSeq: request.clickSeq,
        });
    } else {
        // Once a terminal receipt (`copied`, `saved`, `cancelled`, `failed`) is confirmed, reject any
        // duplicate or contradictory follow-up receipt for the same ID; only `openApp` handoffs
        // may transition to a terminal outcome (W22-31).
        if (!prevCompleted || prevCompleted.generation !== generation) return;
        if (prevCompleted.status !== 'openApp' || status === 'openApp') return;
        resultClickSeq = prevCompleted.clickSeq;
        completed.set(id, { ...prevCompleted, host: undefined, status });
    }
    while (completed.size > 100) { const oldest = completed.keys().next().value; if (oldest === undefined) break; completed.delete(oldest); }
    if (generation !== feedbackGeneration()) return;
    // Single ownership guard: ignore obsolete HUD updates once a newer user click owns the shared status (W27, W14-18, W24-11).
    if (generation === latestClickGeneration && resultClickSeq < latestClickSeq) {
        return;
    }
    const s = workflowLabels();
    if (status === 'copied') showWorkflowStatus(s.copied);
    else if (status === 'saved') showWorkflowStatus(s.saved);
    else if (status === 'cancelled') showWorkflowStatus(s.cancelled);
    else if (status === 'openApp') showWorkflowStatus(s.openApp);
    else if (status === 'failed') showWorkflowStatus(s.actionUnavailable);
}
const DIAGRAM_ACTION_LISTENER_KEY = Symbol.for('flux.diagramActions.disposeListener');
const actionListenerHost = window as Window & { [DIAGRAM_ACTION_LISTENER_KEY]?: () => void };
actionListenerHost[DIAGRAM_ACTION_LISTENER_KEY]?.();
const onDiagramActionEvent = (event: Event) => {
    const detail = (event as CustomEvent<{ host: Element; action: string }>).detail;
    if (!detail) return;
    requestDiagramAction(detail.host, detail.action);
};
window.addEventListener('diagramAction', onDiagramActionEvent);
actionListenerHost[DIAGRAM_ACTION_LISTENER_KEY] = () => {
    window.removeEventListener('diagramAction', onDiagramActionEvent);
};
