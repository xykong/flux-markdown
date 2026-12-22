import './styles/error-feedback.css';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { currentRendererLanguage } from './renderer-strings';

type ErrorKind = 'renderer' | 'source' | 'mermaid' | 'typst' | 'graphviz' | 'vega' | 'math' | 'search' | 'images' | 'copy';

const MAX_DISTINCT_INCIDENTS = 90;

let generation = '';
let pendingGeneration: string | null = null;
let renderCommitPending = false;
let nextID = 0;
let allocatedIDsInGeneration = new Set<string>();
let deliveredRecordIDsInGeneration = new Set<string>();
const groupIDs = new Map<string, string>();
const activeScanners = new Set<() => void>();
const activeInvalidators = new Set<() => void>();
const claimedErrorElements = new WeakSet<Element>();

export function feedbackGeneration(): string { return generation; }
export function pendingFeedbackGeneration(): string | null { return pendingGeneration; }

function resetGenerationState(value: string): void {
    if (value !== generation) {
        groupIDs.clear();
        allocatedIDsInGeneration.clear();
        deliveredRecordIDsInGeneration.clear();
    }
    generation = value;
}

/**
 * Records the upcoming generation without tearing down currently active controls when a
 * Quick Look same-document reload is waiting for an active text selection or copy (W5-08).
 */
export function stagePendingFeedbackGeneration(value: string): void {
    pendingGeneration = value;
}

/**
 * Marks a new document render as pending before its DOM commits so stale controls
 * from the previous document immediately become inert and cannot record under the new generation.
 */
export function beginPendingFeedbackGeneration(value: string): void {
    renderCommitPending = true;
    pendingGeneration = value;
    resetGenerationState('');
    for (const invalidate of activeInvalidators) invalidate();
}

/**
 * Commits the generation once the new document's DOM has been published,
 * allowing error feedback scanning for the newly committed root.
 */
export function commitFeedbackGeneration(value?: string): void {
    const effective = value ?? pendingGeneration ?? generation;
    renderCommitPending = false;
    pendingGeneration = null;
    if (effective) {
        resetGenerationState(effective);
        for (const scan of activeScanners) scan();
    }
}

export function setFeedbackGeneration(value: string): void {
    if (renderCommitPending) {
        pendingGeneration = value;
        for (const invalidate of activeInvalidators) invalidate();
        return;
    }
    resetGenerationState(value);
    for (const scan of activeScanners) scan();
}

const selectors: Array<[string, ErrorKind]> = [
    ['.block-copy-error', 'copy'],
    ['.mermaid-error', 'mermaid'],
    ['.typst-error', 'typst'],
    ['.graphviz-error', 'graphviz'],
    ['.vega-error', 'vega'],
    ['.math-error', 'math'],
    ['.katex-error', 'math'],
    ['.search-error', 'search'],
    ['.render-error', 'renderer'],
    ['.source-render-error', 'source'],
    ['img.image-load-failed', 'images'],
    ['svg.svg-image-load-failed', 'images'],
];
const combinedSelector = selectors.map(([selector]) => selector).join(',');
const IGNORED_MUTATION_CONTAINERS = '#reading-status, #reading-controls, #toc-container, #zoom-feedback, .error-feedback-controls';

function isElementHidden(element: Element): boolean {
    if (element instanceof HTMLElement) {
        return element.hidden || element.style.display === 'none';
    }
    return element.hasAttribute('hidden') || (element as SVGElement).style?.display === 'none';
}

function isErrorStillActive(element: Element, kind: ErrorKind): boolean {
    if (!element.isConnected || isElementHidden(element)) return false;
    if (kind === 'images') {
        return element.classList.contains('image-load-failed') || element.classList.contains('svg-image-load-failed');
    }
    return true;
}

/**
 * Finds the outermost ancestor that must stay intact around `element`:
 * - Never detach an `<img>` from its `<picture>` parent (avoids WHATWG source-selection reload loop).
 * - Never insert feedback buttons inside an `<a>` link (prevents activating feedback from navigating the link).
 */
function safeAnchorTarget(element: Element, root: HTMLElement): Element {
    let target: Element = element;
    if (element.tagName === 'IMG') {
        const picture = element.closest('picture');
        if (picture && root.contains(picture) && picture !== root) {
            target = picture;
        }
    }
    const anchor = target.closest('a');
    if (anchor && root.contains(anchor) && anchor !== root) {
        target = anchor;
    }
    return target;
}

export function installErrorFeedback(root: HTMLElement, options?: { requireOwned?: boolean }): () => void {
    const requireOwned = options?.requireOwned === true;
    const attached = new WeakMap<Element, string>();
    interface ControlEntry {
        controls: HTMLElement;
        region: HTMLElement;
        trigger: HTMLButtonElement;
        kind: ErrorKind;
        eventGeneration: string;
        language: string;
        post: (action: 'record' | 'inspect' | 'recover') => void;
    }
    const externalControls = new Map<Element, ControlEntry>();

    function syncRecoverButton(element: Element, entry: ControlEntry): void {
        const wantsRecover = entry.kind === 'images' && element.getAttribute('data-choose-image-folder') === 'true';
        const existingRecover = entry.controls.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        if (wantsRecover && !existingRecover) {
            const titles: Record<string, string> = {
                en: 'Choose Image Folder…',
                zh: '选择图片文件夹…',
                de: 'Bildordner auswählen…',
                fr: 'Choisir le dossier des images…',
                es: 'Elegir carpeta de imágenes…',
                ar: 'اختيار مجلد الصور…',
            };
            const choose = document.createElement('button');
            choose.type = 'button';
            choose.dataset.feedbackAction = 'recover';
            choose.textContent = titles[entry.language] || titles.en;
            choose.addEventListener('click', event => {
                event.preventDefault();
                event.stopPropagation();
                entry.post('recover');
            });
            entry.controls.insertBefore(choose, entry.trigger);
        } else if (!wantsRecover && existingRecover) {
            existingRecover.remove();
        }
    }

    function removeEntry(element: Element): void {
        const entry = externalControls.get(element);
        if (!entry) return;
        const { controls, region } = entry;
        controls.remove();
        externalControls.delete(element);
        attached.delete(element);
        claimedErrorElements.delete(element);
        if (region.isConnected && region.classList.contains('error-feedback-region') && !region.querySelector('.error-feedback-controls')) {
            region.replaceWith(...Array.from(region.childNodes));
        }
    }

    function invalidateStaleControls(): void {
        for (const [element, entry] of Array.from(externalControls.entries())) {
            if (!generation || entry.eventGeneration !== generation) {
                removeEntry(element);
            }
        }
    }

    function processElement(element: Element, kind: ErrorKind): void {
        if (!generation || renderCommitPending || isElementHidden(element)) return;
        if (requireOwned && !isRendererOwned(element, 'error-node')) return;
        if (element.parentElement?.closest(combinedSelector)) return;
        const existing = externalControls.get(element);
        if (attached.get(element) === generation && existing && existing.controls.isConnected) {
            syncRecoverButton(element, existing);
            return;
        }
        if (!existing && claimedErrorElements.has(element)) return;
        if (existing) removeEntry(element);

        attached.set(element, generation);
        claimedErrorElements.add(element);
        const eventGeneration = generation;

        const mathReasons: Record<string, string> = {
            syntax: 'mathSyntax',
            output: 'mathOutput',
            'unresolved-reference': 'mathReference',
            'input-limit': 'mathLimit',
        };
        const mathFailureAttr = element.getAttribute('data-math-failure') || '';
        const mathReason = kind === 'math' ? mathReasons[mathFailureAttr] : undefined;
        const reason = element.classList.contains('module-load-error')
            ? 'moduleUnavailable'
            : kind === 'images' || element.classList.contains('math-resource-unsupported')
                ? 'resourceUnavailable'
                : kind === 'search'
                    ? 'invalidInput'
                    : mathReason || 'operationFailed';

        const group = kind + ':' + reason;
        const sourceBlock = element.closest('[data-source-line]');
        const first = Number(element.getAttribute('data-math-first') ?? sourceBlock?.getAttribute('data-source-line'));
        const last = Number(element.getAttribute('data-math-last') ?? sourceBlock?.getAttribute('data-source-line-end'));
        const sourceRange = Number.isInteger(first) && Number.isInteger(last) && first > 0 && last >= first && last - first < 100 && last <= 100000000
            ? { lineStart: first, lineEnd: last }
            : {};

        // Bound distinct incidents within native registry limits using a category overflow bucket
        // so the 101st failure remains actionable instead of silently becoming a dead button.
        // Positioned module failures each get their own ID within the limit so clicking the 2nd
        // failed Vega/Mermaid block opens its own source lines instead of the 1st block's (W5-12).
        const isOverflow = allocatedIDsInGeneration.size >= MAX_DISTINCT_INCIDENTS;
        const shareIncident = isOverflow || (kind !== 'math' && sourceRange.lineStart === undefined);
        const groupKey = isOverflow ? `overflow:${group}` : group;
        const id = (shareIncident ? groupIDs.get(groupKey) : undefined) || String(++nextID);
        if (shareIncident) groupIDs.set(groupKey, id);
        const isFirstAllocationForID = !allocatedIDsInGeneration.has(id);
        allocatedIDsInGeneration.add(id);

        // Shared incidents never attach a single block's line range so they cannot misattribute source.
        const effectiveRange = shareIncident ? {} : sourceRange;
        const language = currentRendererLanguage();
        const labels: Record<string, string> = { en: 'Feedback', zh: '反馈', de: 'Feedback', fr: 'Signaler', es: 'Informar', ar: 'ملاحظات' };
        const fallbackGuidance: Record<string, string> = {
            en: 'Open FluxMarkdown → Help → Report an Issue.',
            zh: '请打开 FluxMarkdown → 帮助 → 报告问题。',
            de: 'Öffne FluxMarkdown → Hilfe → Problem melden.',
            fr: 'Ouvrez FluxMarkdown → Aide → Signaler un problème.',
            es: 'Abre FluxMarkdown → Ayuda → Informar de un problema.',
            ar: 'افتح FluxMarkdown ← مساعدة ← الإبلاغ عن مشكلة.',
        };

        const controls = document.createElement('span');
        controls.className = 'error-feedback-controls';
        markRendererOwned(controls, 'ui-control');

        const trigger = document.createElement('button');
        trigger.type = 'button';
        trigger.className = 'error-feedback-trigger';
        trigger.dataset.feedbackAction = 'inspect';
        trigger.setAttribute('aria-haspopup', 'dialog');
        const icon = document.createElement('span');
        icon.textContent = '!';
        icon.setAttribute('aria-hidden', 'true');
        const label = document.createElement('span');
        label.textContent = labels[language] || labels.en;
        trigger.append(icon, document.createTextNode(' '), label);

        const showAccessibleFallback = (): void => {
            const text = fallbackGuidance[language] || fallbackGuidance.en;
            trigger.title = text;
            trigger.setAttribute('aria-description', text);
            let status = controls.querySelector<HTMLElement>('.error-feedback-fallback');
            if (!status) {
                status = document.createElement('span');
                status.className = 'error-feedback-fallback';
                status.setAttribute('role', 'status');
                status.setAttribute('aria-live', 'polite');
                controls.append(status);
            }
            status.textContent = text;
        };

        const post = (action: 'record' | 'inspect' | 'recover'): void => {
            if (generation !== eventGeneration || renderCommitPending || !root.contains(element)) return;
            const bridge = window.webkit?.messageHandlers.errorFeedback;
            if (!bridge) {
                if (action !== 'record') showAccessibleFallback();
                return;
            }
            // Retry initial 'record' registration on click if the earlier record post failed (W5-14).
            if (action !== 'record' && !deliveredRecordIDsInGeneration.has(id)) {
                try {
                    bridge.postMessage({ action: 'record', kind, generation: eventGeneration, id, reason, ...effectiveRange });
                    deliveredRecordIDsInGeneration.add(id);
                } catch {
                    showAccessibleFallback();
                    return;
                }
            }
            try {
                bridge.postMessage({ action, kind, generation: eventGeneration, id, reason, ...effectiveRange });
                if (action === 'record') {
                    deliveredRecordIDsInGeneration.add(id);
                }
            } catch {
                if (action !== 'record') showAccessibleFallback();
            }
        };

        trigger.addEventListener('click', event => {
            event.preventDefault();
            event.stopPropagation();
            post('inspect');
        });

        controls.append(trigger);

        const anchorTarget = safeAnchorTarget(element, root);
        const tagUpper = anchorTarget.tagName.toUpperCase();
        const inline = tagUpper === 'IMG' || tagUpper === 'SPAN' || tagUpper === 'A' || tagUpper === 'PICTURE' || tagUpper === 'SVG';
        let region: HTMLElement;
        if (anchorTarget.parentElement?.classList.contains('error-feedback-region')) {
            region = anchorTarget.parentElement;
            region.append(controls);
        } else {
            region = document.createElement(inline ? 'span' : 'div');
            region.className = 'error-feedback-region' + (inline ? ' error-feedback-region-inline' : '');
            markRendererOwned(region, 'ui-wrapper');
            anchorTarget.before(region);
            region.append(anchorTarget, controls);
        }

        const entry: ControlEntry = { controls, region, trigger, kind, eventGeneration, language, post };
        syncRecoverButton(element, entry);
        externalControls.set(element, entry);
        if (isFirstAllocationForID || !deliveredRecordIDsInGeneration.has(id)) {
            post('record');
        }
    }

    function pruneResolved(): void {
        for (const [element, entry] of Array.from(externalControls.entries())) {
            if (!root.contains(element) || !isErrorStillActive(element, entry.kind)) {
                removeEntry(element);
            }
        }
    }

    function scanSubtree(scope: Element): void {
        if (!generation || renderCommitPending) return;
        for (const [selector, kind] of selectors) {
            if (scope.matches(selector)) {
                processElement(scope, kind);
            }
            scope.querySelectorAll(selector).forEach(el => processElement(el, kind));
        }
    }

    function fullScan(): void {
        pruneResolved();
        scanSubtree(root);
    }

    function handleMutations(records: MutationRecord[]): void {
        const dirtyScopes = new Set<Element>();
        let needsPrune = false;

        for (const record of records) {
            const targetEl = record.target instanceof Element ? record.target : record.target.parentElement;
            if (!targetEl) continue;
            // Ignore scroll-driven chrome mutations (reading status, TOC, zoom toast) to avoid full-document scans.
            if (targetEl.closest(IGNORED_MUTATION_CONTAINERS)) continue;

            if (record.type === 'attributes') {
                needsPrune = true;
                dirtyScopes.add(targetEl);
            } else if (record.type === 'childList') {
                if (record.removedNodes.length > 0) needsPrune = true;
                for (const node of Array.from(record.addedNodes)) {
                    if (node instanceof Element && !node.closest(IGNORED_MUTATION_CONTAINERS)) {
                        dirtyScopes.add(node);
                    }
                }
            }
        }

        if (needsPrune) pruneResolved();
        if (!dirtyScopes.size || !generation || renderCommitPending) return;

        for (const scope of dirtyScopes) {
            if (scope.isConnected && root.contains(scope)) {
                scanSubtree(scope);
            }
        }
    }

    const observer = new MutationObserver(handleMutations);
    observer.observe(root, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'data-choose-image-folder'] });
    activeScanners.add(fullScan);
    activeInvalidators.add(invalidateStaleControls);
    fullScan();

    return () => {
        observer.disconnect();
        activeScanners.delete(fullScan);
        activeInvalidators.delete(invalidateStaleControls);
        for (const el of externalControls.keys()) {
            claimedErrorElements.delete(el);
        }
        externalControls.clear();
    };
}
