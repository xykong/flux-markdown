import { readingRect } from './reading-geometry';
import { showZoomFeedback } from './reading-workflow-ui';
import { diagramForHost, diagramZoomAt, setExplicitDiagramZoomListener } from './diagram-zoom-controls';
/** Zoom the reading column without scaling application chrome. */
export interface ZoomPoint { x: number; y: number; gesture?: number; finished?: boolean }
interface ReadingAnchor {
    root: HTMLElement;
    target: Range | Element;
    fraction: number;
    viewportY: number;
    gesture?: number;
}
let gestureAnchor: ReadingAnchor | undefined;
let appliedZoomLevel = 1.0;
let readingZoomRevision = 0;

type QueuedZoomAction =
    | { kind: 'document'; level: number; run: () => void }
    | { kind: 'diagram'; run: () => void };

let pending: QueuedZoomAction | undefined;

export function getReadingZoomRevision(): number {
    return readingZoomRevision;
}

export function hasQueuedDocumentZoom(): boolean {
    return pending?.kind === 'document';
}

export function getCurrentReadingZoom(): number {
    return pending?.kind === 'document' ? pending.level : appliedZoomLevel;
}

function captureAnchor(root: HTMLElement, point?: ZoomPoint): ReadingAnchor {
    const bounds = readingRect(root);
    const x = point?.x ?? Math.max(0, bounds.left) + Math.min(bounds.width, innerWidth - Math.max(0, bounds.left)) / 2;
    const y = point?.y ?? innerHeight / 2;
    // Ignore chrome hit targets: fall back to a visible point inside the reading column.
    const hitX = Math.max(bounds.left + 2, Math.min(bounds.right - 2, x));
    const hitY = Math.max(2, Math.min(innerHeight - 2, y));
    const hit = typeof document.elementFromPoint === 'function' ? document.elementFromPoint(hitX, hitY) : null;
    const caret = (document as Document & { caretRangeFromPoint?: (x: number, y: number) => Range | null })
        .caretRangeFromPoint?.(hitX, hitY);
    let anchor: Range | undefined;
    if (caret && root.contains(caret.startContainer) && caret.startContainer.nodeType === Node.TEXT_NODE) {
        anchor = caret.cloneRange();
        const length = caret.startContainer.textContent?.length ?? 0;
        if (length > 0) {
            const offset = Math.min(caret.startOffset, length - 1);
            anchor.setStart(caret.startContainer, offset);
            anchor.setEnd(caret.startContainer, offset + 1);
        }
    }
    const element = hit && root.contains(hit) ? hit : root;
    const before = readingRect(anchor ?? element);
    const fraction = anchor ? 0 : Math.max(0, Math.min(1, (hitY - before.top) / Math.max(1, before.height)));
    return {
        root, target: anchor ?? element, fraction,
        viewportY: before.top + before.height * fraction, gesture: point?.gesture
    };
}

let lastReadingZoomFromRestore = false;

export function isLastReadingZoomFromRestore(): boolean {
    return lastReadingZoomFromRestore;
}

export function setReadingZoom(level: number, point?: ZoomPoint, options?: { silent?: boolean; skipScrollAnchor?: boolean; fromRestore?: boolean }): number {
    if (!Number.isFinite(level)) return getCurrentReadingZoom();
    pending = undefined;
    lastReadingZoomFromRestore = options?.fromRestore === true;
    if (!options?.fromRestore) {
        ++readingZoomRevision;
    }
    const zoom = Math.max(0.5, Math.min(3, level));
    appliedZoomLevel = zoom;
    const root = document.getElementById('markdown-preview');
    if (!root) return zoom;
    const skipAnchor = options?.skipScrollAnchor === true;
    let anchor: ReadingAnchor | undefined;
    if (skipAnchor) {
        gestureAnchor = undefined;
    } else {
        const targetConnected = gestureAnchor?.target instanceof Range
            ? gestureAnchor.target.startContainer.isConnected : gestureAnchor?.target.isConnected;
        anchor = point?.gesture !== undefined && gestureAnchor?.gesture === point.gesture
            && gestureAnchor.root === root && targetConnected ? gestureAnchor : captureAnchor(root, point);
        gestureAnchor = point?.gesture !== undefined && !point.finished ? anchor : undefined;
    }
    root.style.transform = '';
    root.style.transformOrigin = '';
    root.style.setProperty('zoom', String(zoom));
    root.style.setProperty('--diagram-controls-zoom', String(1 / zoom));
    // Grid's automatic inline size is calculated in the zoomed element's own units.
    // Avoid a percentage width (100% would overflow by the zoom factor in WebKit).
    root.style.setProperty('width', 'auto');
    if (zoom === 1) document.documentElement.style.removeProperty('--zoom-scale');
    else document.documentElement.style.setProperty('--zoom-scale', String(zoom));
    if (!options?.silent) showZoomFeedback(zoom, 'document');
    window.dispatchEvent(new CustomEvent('readingZoomChanged', { detail: zoom }));
    lastReadingZoomFromRestore = false;
    if (anchor) {
        const after = readingRect(anchor.target);
        window.scrollBy({ top: after.top + after.height * anchor.fraction - anchor.viewportY, left: 0, behavior: 'instant' as ScrollBehavior });
    }
    return zoom;
}

let scheduled = false;
let zoomFrameId: number | null = null;
let zoomEpoch = 0;

/** Cancels any queued zoom frame and gesture state when switching or resetting documents (W6-14). */
export function cancelPendingReadingZoom(): void {
    ++zoomEpoch;
    if (zoomFrameId !== null) {
        cancelAnimationFrame(zoomFrameId);
        zoomFrameId = null;
    }
    scheduled = false;
    pending = undefined;
    pinch = undefined;
    gestureAnchor = undefined;
}

function queueZoom(action: QueuedZoomAction): void {
    pending = action;
    if (scheduled) return;
    scheduled = true;
    const expectedEpoch = zoomEpoch;
    zoomFrameId = requestAnimationFrame(() => {
        zoomFrameId = null;
        scheduled = false;
        const next = pending;
        pending = undefined;
        if (zoomEpoch !== expectedEpoch) return;
        next?.run();
    });
}
/** Coalesce native gesture samples to one layout/anchor correction per frame. */
export function requestReadingZoom(level: number, point?: ZoomPoint): void {
    if (!Number.isFinite(level)) return;
    ++readingZoomRevision;
    const clamped = Math.max(0.5, Math.min(3, level));
    queueZoom({ kind: 'document', level: clamped, run: () => setReadingZoom(clamped, point) });
}

type DiagramTarget = NonNullable<ReturnType<typeof diagramZoomAt>>;
interface PinchSession {
    id: number;
    diagram?: DiagramTarget;
    blocked?: boolean;
    factor: number;
    base: number;
    x: number;
    y: number;
    fractionX: number;
    fractionY: number;
}
let pinch: PinchSession | undefined;

export interface GestureZoomOptions {
    /** Restrict gestures to an active Diagram Focus drawing only (block document zoom — W19-05). */
    diagramOnly?: boolean;
}

export function clearPinchSession(): void {
    pinch = undefined;
}

/** Clears any queued diagram-only pinch frame without touching document zoom state (W20-12). */
export function clearPendingDiagramZoom(): void {
    pinch = undefined;
    if (pending?.kind === 'diagram') {
        pending = undefined;
    }
}
setExplicitDiagramZoomListener(clearPendingDiagramZoom);

function focusedDiagramZoomAt(point: { x: number; y: number }): DiagramTarget | undefined {
    const diagram = diagramZoomAt(point);
    if (!diagram) return undefined;
    return diagram.host.closest('body > section#diagram-focus[role="dialog"]') ? diagram : undefined;
}

function preparePinch(
    base: number,
    delta: number,
    point: ZoomPoint,
    options?: GestureZoomOptions
): { level: number | null; blocked?: boolean; apply: () => void } {
    const gestureId = point.gesture ?? -1;
    const effectiveBase = Number.isFinite(base) && base > 0 ? base : appliedZoomLevel;
    const diagramOnly = options?.diagramOnly === true;
    const staleDocumentPinch = diagramOnly && pinch && !pinch.blocked && !pinch.diagram;
    if (!pinch || pinch.id !== gestureId || staleDocumentPinch) {
        const diagram = diagramOnly ? focusedDiagramZoomAt(point) : diagramZoomAt(point);
        if (diagramOnly && !diagram) {
            pinch = {
                id: gestureId, blocked: true, base: effectiveBase, factor: 1,
                x: point.x, y: point.y, fractionX: 0, fractionY: 0,
            };
        } else {
            const rect = diagram && readingRect(diagram.drawing);
            pinch = {
                id: gestureId, diagram, base: effectiveBase, factor: diagram?.controls.factor ?? 1,
                x: point.x, y: point.y,
                fractionX: rect && rect.width > 0 ? (point.x - rect.left) / rect.width : 0,
                fractionY: rect && rect.height > 0 ? (point.y - rect.top) / rect.height : 0
            };
        }
    } else if (pinch.diagram) {
        // W28-05: Preserve the active gesture's original base factor and diagram ownership across
        // in-place SVG replacements (e.g. Mermaid theme refreshes). Never re-hit-test mid-gesture,
        // which would compound the already-scaled factor or transfer the pinch onto page prose.
        const outsideFocusDialog = diagramOnly && !pinch.diagram.host.closest('body > section#diagram-focus[role="dialog"]');
        if (!pinch.diagram.host.isConnected || outsideFocusDialog) {
            pinch.blocked = true;
            pinch.diagram = undefined;
        } else if (!pinch.diagram.drawing.isConnected || !pinch.diagram.viewport.isConnected) {
            const live = diagramForHost(pinch.diagram.host);
            if (live && live.drawing.isConnected && live.viewport.isConnected) {
                pinch.diagram = live;
                const liveRect = readingRect(live.drawing);
                if (liveRect.width > 0 && liveRect.height > 0) {
                    pinch.fractionX = (pinch.x - liveRect.left) / liveRect.width;
                    pinch.fractionY = (pinch.y - liveRect.top) / liveRect.height;
                }
            } else {
                if (point.finished) pinch = undefined;
                return { level: null, blocked: true, apply: () => {} };
            }
        }
    }
    const session: PinchSession = pinch;
    if (point.finished) pinch = undefined;
    if (session.blocked) {
        return { level: null, blocked: true, apply: () => {} };
    }
    const ratio = Math.max(0.01, 1 + delta);
    const level = session.diagram ? null : Math.max(0.5, Math.min(3, session.base * ratio));
    return {
        level, apply: () => {
            if (level !== null) { setReadingZoom(level, point); return; }
            const { diagram } = session;
            if (!diagram?.host.isConnected) return;
            // Re-resolve the live drawing and viewport by host at frame execution so a theme
            // refresh replacing the Mermaid SVG never pans against a detached zero rectangle (W22-13).
            const live = diagramForHost(diagram.host);
            if (!live || !live.drawing.isConnected || !live.viewport.isConnected) return;
            live.controls.setFactor(session.factor * ratio);
            if (live.drawing !== diagram.drawing || live.viewport !== diagram.viewport) {
                // Rebase session cleanly to the newly mounted SVG/viewport without applying stale pan deltas.
                session.diagram = live;
                const liveRect = readingRect(live.drawing);
                if (liveRect.width > 0 && liveRect.height > 0) {
                    session.fractionX = (session.x - liveRect.left) / liveRect.width;
                    session.fractionY = (session.y - liveRect.top) / liveRect.height;
                }
                return;
            }
            const rect = readingRect(live.drawing);
            if (rect.width <= 0 || rect.height <= 0) return;
            const viewport = live.viewport;
            const scale = readingRect(viewport).width / Math.max(1, viewport.offsetWidth);
            viewport.scrollLeft += (rect.left + rect.width * session.fractionX - session.x) / scale;
            const deltaY = rect.top + rect.height * session.fractionY - session.y;
            if (viewport.classList.contains('focus-stage')) viewport.scrollTop += deltaY / scale;
            else window.scrollBy({ top: deltaY, left: 0, behavior: 'instant' as ScrollBehavior });
        }
    };
}

export function applyPinchZoom(base: number, delta: number, point: ZoomPoint, options?: GestureZoomOptions): number | null {
    const next = preparePinch(base, delta, point, options);
    if (next.blocked) return null;
    pending = undefined;
    next.apply();
    return next.level;
}

export function requestPinchZoom(base: number, delta: number, point: ZoomPoint, options?: GestureZoomOptions): number | null {
    const next = preparePinch(base, delta, point, options);
    if (next.blocked) return null;
    // Advance manual zoom revision at enqueue time for document-targeting pinches so a completing
    // same-document render preserves the pending pinch frame instead of snapping back (W17-09).
    if (next.level !== null) {
        ++readingZoomRevision;
    }
    queueZoom(next.level !== null
        ? { kind: 'document', level: next.level, run: next.apply }
        : { kind: 'diagram', run: next.apply });
    return next.level;
}

/** Smart magnify uses the same default as the diagram's percentage button. */
export function resetZoomAt(point: ZoomPoint, options?: GestureZoomOptions): number | null {
    if (options?.diagramOnly) {
        // Invalidate any queued focused-diagram pinch frame before resetting to 100% while
        // preserving unrelated document zoom state (W20-12).
        clearPendingDiagramZoom();
        const diagram = focusedDiagramZoomAt(point);
        if (!diagram) return null;
        preparePinch(1, 1 / diagram.controls.factor - 1,
            { ...point, gesture: -1, finished: true }, options).apply();
        return null;
    }
    // Cancelling a queued body zoom also reverts pendingZoomLevel back to committed appliedZoomLevel (W5-18).
    pending = undefined;
    pinch = undefined;
    gestureAnchor = undefined;
    const diagram = diagramZoomAt(point);
    if (diagram) {
        preparePinch(1, 1 / diagram.controls.factor - 1,
            { ...point, gesture: -1, finished: true }).apply();
        return null;
    }
    setReadingZoom(1, point);
    return 1;
}
