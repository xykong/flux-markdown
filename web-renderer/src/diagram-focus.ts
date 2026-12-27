import { diagramForHost } from './diagram-zoom-controls';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { workflowButton, workflowLabels } from './reading-workflow-ui';
import { captureReadingState, getReadingNavigationRevision, restoreReadingState, saveReadingState, type ReadingRestoreOutcome, type ReadingState } from './reading-state';
import { clearPendingDiagramZoom, getCurrentReadingZoom } from './reading-zoom';
import { isPlainTab } from './keyboard-shortcuts';
import { shellElementById } from './reading-controls';
import { isAuthorHiddenElement } from './authored-visibility';
let closeCurrent: ((restoreState?: boolean) => void) | undefined;
let suspendCurrentForPrint: (() => (() => void) | undefined) | undefined;
let activeFocusEntry: { host: HTMLElement; placeholder: Comment; savedState: ReadingState; openedNavRev: number } | undefined;
let focusRevision = 0;
const FOCUS_DIALOG_SELECTOR = 'body > section#diagram-focus[role="dialog"]';

/** Shared single zoom step across bridge, keyboard shortcuts, and diagram toolbar (W23-24). */
export const READING_ZOOM_STEP_DELTA = 0.1;
export const DIAGRAM_ZOOM_STEP_FACTOR = 1.25;

/**
 * Returns the outermost diagram container that must move together with `host` into and out of
 * Diagram Focus: if `error-feedback.ts` wrapped `host` in an owned `.error-feedback-region`
 * (either before opening Focus or during a theme refresh inside Focus), move that region too so
 * closing Focus or suspending for print never leaves `host` orphaned inside the removed dialog (W20-01).
 */
function movableDiagramContainer(host: HTMLElement): HTMLElement {
    const parent = host.parentElement;
    if (parent && parent.classList.contains('error-feedback-region') && isRendererOwned(parent, 'ui-wrapper')) {
        return parent;
    }
    return host;
}

export function stepFocusedDiagram(delta: number | null): boolean {
    const host=document.querySelector(`${FOCUS_DIALOG_SELECTOR} .mermaid, ${FOCUS_DIALOG_SELECTOR} .svg-image-diagram`);
    const entry=diagramForHost(host);
    if(!entry)return false;
    clearPendingDiagramZoom();
    const steps = delta === null ? 0 : delta / READING_ZOOM_STEP_DELTA;
    entry.controls.setFactor(delta===null?1:entry.controls.factor*Math.pow(DIAGRAM_ZOOM_STEP_FACTOR,steps));return true;
}
export function scrollReadingSurface(x:number,y:number): void {
    const help = document.querySelector<HTMLElement>('body > div#help-overlay[role="dialog"].help-overlay-visible');
    if (help) {
        const helpBody = help.querySelector<HTMLElement>('.help-body');
        helpBody?.scrollBy?.(x, y);
        return;
    }
    const stage=document.querySelector<HTMLElement>(`${FOCUS_DIALOG_SELECTOR} .focus-stage`);
    if(stage)stage.scrollBy(x,y);else window.scrollBy(x,y);
}
export function diagramFocusRevision(): number { return focusRevision; }
export function isDiagramFocusOpen(): boolean { return closeCurrent !== undefined; }
/** Returns the pre-Focus reading position so foreground link jumps can record an exact Back anchor (W23-15). */
export function activeDiagramFocusReadingState(): ReadingState | undefined {
    return activeFocusEntry?.savedState;
}
/** Returns the currently focused diagram host when its placeholder lives inside `root` (W19-06). */
export function focusedDiagramHostForRoot(root: HTMLElement): HTMLElement | null {
    if (!activeFocusEntry) return null;
    const { host, placeholder } = activeFocusEntry;
    if (!host.isConnected || !placeholder.isConnected || !root.contains(placeholder)) return null;
    return host;
}
/**
 * Reconciles an open Diagram Focus session's return state with the final reading restoration
 * completed for that same surface so closing Focus normally never reverts restored/initial zoom
 * or overwrites the saved reading state (WR-02). Preserves any subsequent deliberate navigation
 * and keeps diagram-only zoom independent.
 */
export function reconcileDiagramFocusReturnState(root: HTMLElement, outcome: ReadingRestoreOutcome): void {
    if (!activeFocusEntry) return;
    if (focusedDiagramHostForRoot(root) === null) return;
    const navigatedSinceOpen = getReadingNavigationRevision() !== activeFocusEntry.openedNavRev;
    if (outcome.restoredPosition && !navigatedSinceOpen) {
        activeFocusEntry.savedState = captureReadingState();
    } else if (outcome.appliedZoom) {
        activeFocusEntry.savedState = {
            ...activeFocusEntry.savedState,
            zoom: getCurrentReadingZoom(),
        };
    }
}
export function closeDiagramFocus(options?: { restoreState?: boolean }): boolean {
    if (!closeCurrent) return false;
    closeCurrent(options?.restoreState !== false);
    return true;
}
/**
 * Temporarily reinserts a focused diagram host back into the printable preview DOM during
 * `beforeprint` and returns a revision-guarded restore callback for `afterprint` (W15-11).
 */
export function suspendDiagramFocusForPrint(): (() => void) | undefined {
    return suspendCurrentForPrint?.();
}
export function openDiagramFocus(host: HTMLElement): boolean {
    closeCurrent?.();
    // Single modal owner: close Help before Diagram Focus shields document siblings.
    if (typeof window.hideHelp === 'function') window.hideHelp();
    const entry=diagramForHost(host);
    if(!entry || !host.isConnected)return false;
    // R43 F-17: Refuse to open Focus on an author-hidden or failed drawing.
    const previewRoot = shellElementById('markdown-preview');
    if (
        isAuthorHiddenElement(entry.drawing, previewRoot, { includeAriaHidden: false })
        || entry.drawing.classList.contains('image-load-failed')
    ) {
        return false;
    }
    ++focusRevision;
    saveReadingState();
    const state=captureReadingState(), factor=entry.controls.factor;
    const openedNavRev = getReadingNavigationRevision();
    const previousFocus=document.activeElement as HTMLElement | null;
    const initialMovable = movableDiagramContainer(host);
    const placeholder=document.createComment('diagram-focus');initialMovable.before(placeholder);
    activeFocusEntry = { host, placeholder, savedState: state, openedNavRev };
    const dialog=document.createElement('section');dialog.id='diagram-focus';dialog.setAttribute('role','dialog');dialog.setAttribute('aria-modal','true');
    const s=workflowLabels();dialog.setAttribute('aria-label',s.focus);
    const toolbar=document.createElement('div');toolbar.className='focus-toolbar';
    markRendererOwned(toolbar, 'ui-control');
    const stage=document.createElement('div');stage.className='focus-stage';stage.tabIndex=0;stage.setAttribute('aria-label',s.diagram);
    const fit=()=>{
        const current = diagramForHost(host);
        if (!current) return;
        clearPendingDiagramZoom();
        current.controls.setFactor(1);
        const box=current.drawing.getBoundingClientRect();
        current.controls.setFactor(Math.min(1,(stage.clientWidth-32)/Math.max(1,box.width),(stage.clientHeight-44)/Math.max(1,box.height)));
        stage.scrollTo?.(0,0);
    };
    const close=workflowButton(s.close,()=>closeCurrent?.());
    toolbar.append(workflowButton(s.fit,fit),workflowButton(s.actual,()=>{ clearPendingDiagramZoom(); entry.controls.setFactor(1); }));
    const focusExportButtons: HTMLButtonElement[] = [];
    for(const [action,label] of [['copy',s.copy],['png',s.png],['svg',s.svg]]){
        const btn = workflowButton(label,()=>{
            if (btn.disabled) return;
            window.dispatchEvent(new CustomEvent('diagramAction',{detail:{host,action}}));
        });
        btn.dataset.diagramAction = action;
        entry.controls.registerExportButton(btn);
        focusExportButtons.push(btn);
        toolbar.append(btn);
    }
    toolbar.append(close);dialog.append(toolbar,stage);document.body.append(dialog);stage.append(initialMovable);
    const existingLinkNotice = Array.from(document.querySelectorAll<HTMLElement>('#flux-link-open-failure-notice'))
        .find(el => isRendererOwned(el, 'ui-control')) ?? null;
    if (existingLinkNotice && !dialog.contains(existingLinkNotice)) {
        dialog.appendChild(existingLinkNotice);
    }
    const hidden=Array.from(document.body.children).filter(el=>el!==dialog && el.id!=='zoom-feedback').map(el=>({el,value:el.getAttribute('aria-hidden')}));
    hidden.forEach(({el})=>{markRendererOwned(el,'overlay-shield');el.setAttribute('aria-hidden','true');});
    const overflow=document.body.style.overflow;document.body.style.overflow='hidden';
    const isSequentiallyFocusable = (el: HTMLElement): boolean => {
        if (el.hasAttribute('hidden') || el.closest('[hidden], [aria-hidden="true"], [inert]')) return false;
        if (el.hasAttribute('disabled') || (el as HTMLButtonElement).disabled === true) return false;
        const disabledFieldset = el.closest('fieldset[disabled]');
        if (disabledFieldset) {
            const firstLegend = disabledFieldset.querySelector(':scope > legend');
            if (!firstLegend || !firstLegend.contains(el)) return false;
        }
        // Explicitly reject negative tabindex on ALL elements, including `<a href tabindex="-1">` (W12-10).
        if (el.hasAttribute('tabindex')) {
            const rawTabIndex = el.getAttribute('tabindex')?.trim() ?? '';
            if (/^-?\d+$/.test(rawTabIndex) && parseInt(rawTabIndex, 10) < 0) return false;
        }
        if (el.tabIndex < 0) return false;
        if (el.getClientRects().length === 0) return false;
        const style = typeof getComputedStyle === 'function' ? getComputedStyle(el) : null;
        return style?.display !== 'none' && style?.visibility !== 'hidden' && style?.visibility !== 'collapse';
    };
    const key=(event:KeyboardEvent)=>{
        if(event.key==='Escape' && document.documentElement.dataset.context==='app'){event.preventDefault();event.stopImmediatePropagation();closeCurrent?.();}
        if (
            event.key === 'Enter'
            && !event.defaultPrevented
            && !event.isComposing
            && !event.metaKey
            && !event.ctrlKey
            && !event.altKey
            && !event.shiftKey
        ) {
            const targetEl = event.target instanceof Element ? event.target : (document.activeElement instanceof Element ? document.activeElement : null);
            const anchor = targetEl?.closest('a[href], a[xlink\\:href]');
            if (anchor && dialog.contains(anchor)) {
                event.preventDefault();
                anchor.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
                return;
            }
        }
        if(isPlainTab(event)){
            // Include naturally tabbable HTML/SVG links alongside buttons and explicit tabbable elements (W7-16),
            // filtering every candidate for true sequential tabbability (W12-10).
            const focusables = Array.from(dialog.querySelectorAll<HTMLElement>(
                'a[href],area[href],button,input:not([type="hidden"]),select,textarea,summary,[tabindex]'
            )).filter(isSequentiallyFocusable);
            if (focusables.length === 0) {
                event.preventDefault();
                return;
            }
            const first = focusables[0], last = focusables[focusables.length - 1];
            const active = document.activeElement as HTMLElement | null;
            const activeIndex = active ? focusables.indexOf(active) : -1;
            if (event.shiftKey) {
                if (activeIndex <= 0) { event.preventDefault(); last.focus(); }
            } else {
                if (activeIndex < 0 || activeIndex === focusables.length - 1) { event.preventDefault(); first.focus(); }
            }
        }
    };
    document.addEventListener('keydown',key,true);
    const sessionRevision = focusRevision;
    let printSuspended = false;
    suspendCurrentForPrint = () => {
        if (printSuspended || focusRevision !== sessionRevision || !dialog.isConnected || !placeholder.isConnected) {
            return undefined;
        }
        printSuspended = true;
        const focusFactor = entry.controls.factor;
        const stageScrollLeft = stage.scrollLeft;
        const stageScrollTop = stage.scrollTop;
        const activeFocus = document.activeElement as HTMLElement | null;
        const movableForPrint = movableDiagramContainer(host);
        if (stage.contains(movableForPrint)) {
            placeholder.before(movableForPrint);
        }
        entry.controls.setFactor(factor);
        dialog.hidden = true;
        document.body.style.overflow = overflow;
        hidden.forEach(({ el, value }) => {
            unmarkRendererOwned(el, 'overlay-shield');
            if (value === null) el.removeAttribute('aria-hidden');
            else el.setAttribute('aria-hidden', value);
        });
        return () => {
            if (!printSuspended) return;
            printSuspended = false;
            if (focusRevision !== sessionRevision || !dialog.isConnected) return;
            dialog.hidden = false;
            const movableToStage = movableDiagramContainer(host);
            if (movableToStage.isConnected && !stage.contains(movableToStage)) {
                stage.append(movableToStage);
            }
            entry.controls.setFactor(focusFactor);
            stage.scrollLeft = stageScrollLeft;
            stage.scrollTop = stageScrollTop;
            hidden.forEach(({ el }) => { markRendererOwned(el, 'overlay-shield'); el.setAttribute('aria-hidden', 'true'); });
            document.body.style.overflow = 'hidden';
            if (activeFocus && dialog.contains(activeFocus)) {
                activeFocus.focus({ preventScroll: true });
            } else {
                close.focus({ preventScroll: true });
            }
        };
    };
    closeCurrent=(shouldRestoreState = true)=>{
        const returnState = activeFocusEntry?.savedState ?? state;
        closeCurrent=undefined;suspendCurrentForPrint=undefined;activeFocusEntry=undefined;printSuspended=false;
        ++focusRevision;document.removeEventListener('keydown',key,true);
        clearPendingDiagramZoom();
        focusExportButtons.forEach(btn=>entry.controls.unregisterExportButton(btn));
        if(placeholder.isConnected){
            const movable = movableDiagramContainer(host);
            if(stage.contains(host) && stage.contains(movable)) placeholder.replaceWith(movable);
            else placeholder.remove();
        }
        const linkNotice = Array.from(dialog.querySelectorAll<HTMLElement>('#flux-link-open-failure-notice'))
            .find(el => isRendererOwned(el, 'ui-control')) ?? null;
        if (linkNotice) {
            document.body.appendChild(linkNotice);
        }
        entry.controls.setFactor(factor);dialog.remove();document.body.style.overflow=overflow;
        hidden.forEach(({el,value})=>{unmarkRendererOwned(el,'overlay-shield');if(value===null)el.removeAttribute('aria-hidden');else el.setAttribute('aria-hidden',value);});
        if (shouldRestoreState) {
            restoreReadingState(returnState);
            if(previousFocus?.isConnected)previousFocus.focus({preventScroll:true});
            else host.querySelector<HTMLElement>('[data-diagram-action="focus"]')?.focus({preventScroll:true});
        }
        document.dispatchEvent(new CustomEvent('flux-overlay-changed'));
    };
    fit();close.focus({preventScroll:true});
    document.dispatchEvent(new CustomEvent('flux-overlay-changed'));
    return true;
}
const FOCUS_DIAGRAM_LISTENER_KEY = Symbol.for('flux.diagramFocus.disposeListener');
const focusListenerHost = window as Window & { [FOCUS_DIAGRAM_LISTENER_KEY]?: () => void };
focusListenerHost[FOCUS_DIAGRAM_LISTENER_KEY]?.();
const onFocusDiagramEvent = (event: Event) => {
    const host = (event as CustomEvent<{ host: HTMLElement }>).detail?.host;
    if (!host) return;
    const entry = diagramForHost(host);
    if (!entry || entry.controls.ready === false) return;
    openDiagramFocus(host);
};
window.addEventListener('focusDiagram', onFocusDiagramEvent);
focusListenerHost[FOCUS_DIAGRAM_LISTENER_KEY] = () => {
    closeCurrent?.(false);
    window.removeEventListener('focusDiagram', onFocusDiagramEvent);
};
