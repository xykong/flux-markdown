import './styles/error-feedback.css';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';

type ErrorKind = 'renderer' | 'source' | 'mermaid' | 'typst' | 'graphviz' | 'vega' | 'math' | 'search' | 'images' | 'copy' | 'link';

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
const localRecoveryActions = new WeakMap<Element, () => void>();

export function feedbackGeneration(): string { return generation; }
export function pendingFeedbackGeneration(): string | null { return pendingGeneration; }
export function isFeedbackCommitPending(): boolean { return renderCommitPending; }

/** Registers a user-initiated local recovery callback (such as retrying a failed remote image in-place, W11-11). */
export function registerLocalRecoveryAction(element: Element, action: () => void): void {
    localRecoveryActions.set(element, action);
}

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
    const prevGeneration = generation;
    renderCommitPending = false;
    pendingGeneration = null;
    if (effective) {
        resetGenerationState(effective);
        if (effective !== prevGeneration) {
            for (const invalidate of activeInvalidators) invalidate();
        }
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

/**
 * Refreshes localized labels, disclosures, and recovery titles on all currently mounted
 * error-feedback controls in place without changing incident IDs, focus, or record counts (W8-17).
 */
export function refreshErrorFeedbackLanguage(): void {
    for (const scan of activeScanners) scan();
}

const REPORT_LABELS: Record<string, string> = { en: 'Report', zh: '反馈', de: 'Melden', fr: 'Signaler', es: 'Informar', ar: 'ملاحظات' };
const REPORT_DISCLOSURES: Record<string, string> = {
    en: 'Opens GitHub Issues with safe technical diagnostics only (no document content or paths).',
    zh: '打开 GitHub Issues 并仅附带安全技术诊断信息（不含文档内容或路径）。',
    de: 'Öffnet GitHub Issues nur mit sicheren technischen Diagnosedaten (ohne Dokumentinhalt oder Pfade).',
    fr: 'Ouvre GitHub Issues avec uniquement des diagnostics techniques sûrs (sans contenu ni chemins).',
    es: 'Abre GitHub Issues solo con diagnósticos técnicos seguros (sin contenido ni rutas del documento).',
    ar: 'يفتح GitHub Issues ببيانات تشخيصية تقنية آمنة فقط (دون محتوى المستند أو المسارات).',
};
const REVIEW_LABELS: Record<string, string> = { en: 'Review…', zh: '检查…', de: 'Prüfen…', fr: 'Vérifier…', es: 'Revisar…', ar: 'مراجعة…' };
const FALLBACK_GUIDANCE: Record<string, string> = {
    en: 'Open FluxMarkdown → Help → Report an Issue.',
    zh: '请打开 FluxMarkdown → 帮助 → 报告问题。',
    de: 'Öffne FluxMarkdown → Hilfe → Problem melden.',
    fr: 'Ouvrez FluxMarkdown → Aide → Signaler un problème.',
    es: 'Abre FluxMarkdown → Ayuda → Informar de un problema.',
    ar: 'افتح FluxMarkdown ← مساعدة ← الإبلاغ عن مشكلة.',
};
const RETRY_TITLES: Record<string, string> = {
    en: 'Try Again',
    zh: '重试',
    de: 'Erneut versuchen',
    fr: 'Réessayer',
    es: 'Reintentar',
    ar: 'إعادة المحاولة',
};

function allocateIncidentID(kind: ErrorKind, reason: string, allowDistinct: boolean): { id: string; isFirstAllocationForID: boolean; shareIncident: boolean } {
    const group = kind + ':' + reason;
    const isOverflow = allocatedIDsInGeneration.size >= MAX_DISTINCT_INCIDENTS;
    const shareIncident = isOverflow || !allowDistinct;
    const groupKey = isOverflow ? `overflow:${group}` : group;
    const id = (shareIncident ? groupIDs.get(groupKey) : undefined) || String(++nextID);
    if (shareIncident) groupIDs.set(groupKey, id);
    const isFirstAllocationForID = !allocatedIDsInGeneration.has(id);
    allocatedIDsInGeneration.add(id);
    return { id, isFirstAllocationForID, shareIncident };
}

/**
 * Captures a link-open failure incident immediately at failure time through the shared numeric ID
 * allocator and builds disclosure + optional Review… + accessible fallback controls (W11-02).
 */
export function createLinkFailureFeedbackControls(): {
    controls: HTMLElement;
    reportButton: HTMLButtonElement;
    inspectButton: HTMLButtonElement;
    dispose: () => void;
} {
    const eventGeneration = generation;
    const kind: ErrorKind = 'link';
    const reason = 'operationFailed';
    let id = '';
    let isFirstAllocationForID = false;
    if (eventGeneration && !renderCommitPending) {
        const allocated = allocateIncidentID(kind, reason, false);
        id = allocated.id;
        isFirstAllocationForID = allocated.isFirstAllocationForID;
    }

    const controls = document.createElement('span');
    controls.className = 'error-feedback-controls link-open-failure-feedback';
    markRendererOwned(controls, 'ui-control');

    const reportButton = document.createElement('button');
    reportButton.type = 'button';
    reportButton.className = 'error-feedback-trigger link-open-failure-report';
    reportButton.dataset.feedbackAction = 'report';

    const inspectButton = document.createElement('button');
    inspectButton.type = 'button';
    inspectButton.className = 'error-feedback-inspect link-open-failure-inspect';
    inspectButton.dataset.feedbackAction = 'inspect';
    inspectButton.setAttribute('aria-haspopup', 'dialog');

    let fallbackShown = false;
    let disposed = false;

    const showAccessibleFallback = (): void => {
        const lang = currentRendererLanguage();
        const text = FALLBACK_GUIDANCE[lang] || FALLBACK_GUIDANCE.en;
        fallbackShown = true;
        reportButton.title = text;
        reportButton.setAttribute('aria-description', text);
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

    const syncLanguage = (): void => {
        if (disposed) return;
        const lang = currentRendererLanguage();
        reportButton.textContent = rendererLabels().reportProblem;
        inspectButton.textContent = REVIEW_LABELS[lang] || REVIEW_LABELS.en;
        if (fallbackShown) {
            const text = FALLBACK_GUIDANCE[lang] || FALLBACK_GUIDANCE.en;
            reportButton.title = text;
            reportButton.setAttribute('aria-description', text);
            const status = controls.querySelector<HTMLElement>('.error-feedback-fallback');
            if (status) status.textContent = text;
        } else {
            const disclosureText = REPORT_DISCLOSURES[lang] || REPORT_DISCLOSURES.en;
            reportButton.title = disclosureText;
            reportButton.setAttribute('aria-description', disclosureText);
        }
    };

    const post = (action: 'record' | 'report' | 'inspect'): void => {
        if (disposed) return;
        if (!eventGeneration || !id || generation !== eventGeneration || renderCommitPending) {
            if (action !== 'record') showAccessibleFallback();
            return;
        }
        const bridge = window.webkit?.messageHandlers.errorFeedback;
        if (!bridge) {
            if (action !== 'record') showAccessibleFallback();
            return;
        }
        if (action !== 'record' && !deliveredRecordIDsInGeneration.has(id)) {
            try {
                bridge.postMessage({ action: 'record', kind, generation: eventGeneration, id, reason });
                deliveredRecordIDsInGeneration.add(id);
            } catch {
                showAccessibleFallback();
                return;
            }
        }
        try {
            bridge.postMessage({ action, kind, generation: eventGeneration, id, reason });
            if (action === 'record') {
                deliveredRecordIDsInGeneration.add(id);
            }
        } catch {
            if (action !== 'record') showAccessibleFallback();
        }
    };

    reportButton.addEventListener('click', ev => {
        ev.preventDefault();
        ev.stopPropagation();
        post('report');
    });
    inspectButton.addEventListener('click', ev => {
        ev.preventDefault();
        ev.stopPropagation();
        post('inspect');
    });

    controls.append(reportButton, inspectButton);
    syncLanguage();

    if (eventGeneration && id && (isFirstAllocationForID || !deliveredRecordIDsInGeneration.has(id))) {
        post('record');
    }

    const onInvalidate = (): void => {
        if (!generation || generation !== eventGeneration) {
            dispose();
            controls.remove();
        }
    };
    const dispose = (): void => {
        if (disposed) return;
        disposed = true;
        activeScanners.delete(syncLanguage);
        activeInvalidators.delete(onInvalidate);
    };
    activeScanners.add(syncLanguage);
    activeInvalidators.add(onInvalidate);

    return { controls, reportButton, inspectButton, dispose };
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

function isErrorStillActive(element: Element, kind: ErrorKind, requireOwned: boolean): boolean {
    if (!element.isConnected || isElementHidden(element)) return false;
    if (requireOwned && !isRendererOwned(element, 'error-node')) return false;
    for (const [selector, selectorKind] of selectors) {
        if (selectorKind === kind && element.matches(selector)) {
            return true;
        }
    }
    return false;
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
        triggerLabel: HTMLSpanElement;
        inspectBtn: HTMLButtonElement;
        kind: ErrorKind;
        reason: string;
        eventGeneration: string;
        language: string;
        fallbackShown: boolean;
        post: (action: 'record' | 'report' | 'inspect' | 'recover') => void;
    }
    const externalControls = new Map<Element, ControlEntry>();

    function syncRegionLayout(region: HTMLElement): void {
        const groups = Array.from(region.children).filter(
            (child): child is HTMLElement => child instanceof HTMLElement && child.classList.contains('error-feedback-controls')
        );
        const multi = groups.length > 1;
        region.classList.toggle('error-feedback-region-multi', multi);
        groups.forEach((group, idx) => {
            if (multi) {
                let owner: Element | undefined;
                for (const [el, entry] of externalControls.entries()) {
                    if (entry.controls === group) {
                        owner = el;
                        break;
                    }
                }
                const alt = owner?.tagName === 'IMG' ? (owner.getAttribute('alt') || '').trim() : '';
                group.setAttribute('role', 'group');
                group.setAttribute('aria-label', alt || String(idx + 1));
            } else {
                group.removeAttribute('role');
                group.removeAttribute('aria-label');
            }
        });
    }

    function quickLookRecoveryTitle(language: string): string {
        if (document.documentElement.getAttribute('data-can-open-in-host-app') === 'false') {
            const revealTitles: Record<string, string> = {
                en: 'Reveal in Finder',
                zh: '在 Finder 中显示',
                de: 'Im Finder zeigen',
                fr: 'Afficher dans le Finder',
                es: 'Mostrar en el Finder',
                ar: 'إظهار في فايندر',
            };
            return revealTitles[language] || revealTitles.en;
        }
        const openAppTitles: Record<string, string> = {
            en: 'Open in FluxMarkdown',
            zh: '在 FluxMarkdown 中打开',
            de: 'In FluxMarkdown öffnen',
            fr: 'Ouvrir dans FluxMarkdown',
            es: 'Abrir en FluxMarkdown',
            ar: 'فتح في FluxMarkdown',
        };
        return openAppTitles[language] || openAppTitles.en;
    }

    function isRemoteImageLocalRetry(element: Element, kind: ErrorKind): boolean {
        return kind === 'images'
            && element.getAttribute('data-choose-image-folder') !== 'true'
            && element.getAttribute('data-image-provenance') === 'remote'
            && localRecoveryActions.has(element);
    }

    function recoveryTitleFor(element: Element, kind: ErrorKind, reason: string, language: string): string | null {
        if (kind === 'images') {
            if (element.getAttribute('data-choose-image-folder') === 'true') {
                const titles: Record<string, string> = {
                    en: 'Choose Image Folder…',
                    zh: '选择图片文件夹…',
                    de: 'Bildordner auswählen…',
                    fr: 'Choisir le dossier des images…',
                    es: 'Elegir carpeta de imágenes…',
                    ar: 'اختيار مجلد الصور…',
                };
                return titles[language] || titles.en;
            }
            if (element.getAttribute('data-image-provenance') === 'local') {
                const ctx = document.documentElement.getAttribute('data-context');
                if (ctx === 'quicklook' || ctx === 'finder') {
                    return quickLookRecoveryTitle(language);
                }
                const openEditorTitles: Record<string, string> = {
                    en: 'Open in Editor',
                    zh: '在编辑器中打开',
                    de: 'Im Editor öffnen',
                    fr: 'Ouvrir dans l’éditeur',
                    es: 'Abrir en el editor',
                    ar: 'فتح في المحرر',
                };
                return openEditorTitles[language] || openEditorTitles.en;
            }
            if (isRemoteImageLocalRetry(element, kind)) {
                return RETRY_TITLES[language] || RETRY_TITLES.en;
            }
            return null;
        }
        if (reason === 'moduleUnavailable' || kind === 'renderer' || kind === 'source') {
            return RETRY_TITLES[language] || RETRY_TITLES.en;
        }
        if (kind === 'mermaid' || kind === 'typst' || kind === 'graphviz' || kind === 'vega' || kind === 'math') {
            const ctx = document.documentElement.getAttribute('data-context');
            if (ctx === 'quicklook' || ctx === 'finder') {
                return quickLookRecoveryTitle(language);
            }
            const openEditorTitles: Record<string, string> = {
                en: 'Open in Editor',
                zh: '在编辑器中打开',
                de: 'Im Editor öffnen',
                fr: 'Ouvrir dans l’éditeur',
                es: 'Abrir en el editor',
                ar: 'فتح في المحرر',
            };
            return openEditorTitles[language] || openEditorTitles.en;
        }
        return null;
    }

    function syncUnsupportedHint(element: Element, entry: ControlEntry): void {
        const needsHint = entry.kind === 'math' && element.classList.contains('math-resource-unsupported');
        const existingHint = entry.controls.querySelector<HTMLElement>('.error-feedback-hint');
        if (needsHint) {
            const hintText = rendererLabels().mathUnsupportedResource;
            if (existingHint) {
                existingHint.textContent = hintText;
            } else {
                const hintEl = document.createElement('span');
                hintEl.className = 'error-feedback-hint';
                hintEl.setAttribute('role', 'note');
                hintEl.textContent = hintText;
                entry.controls.insertBefore(hintEl, entry.controls.firstChild);
            }
        } else if (existingHint) {
            existingHint.remove();
        }
    }

    function syncRecoverButton(element: Element, entry: ControlEntry): void {
        const title = recoveryTitleFor(element, entry.kind, entry.reason, entry.language);
        const mode = isRemoteImageLocalRetry(element, entry.kind) ? 'retry-remote' : 'native';
        const existingRecover = entry.controls.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        if (title && !existingRecover) {
            const recover = document.createElement('button');
            recover.type = 'button';
            recover.className = 'error-feedback-recover';
            recover.dataset.feedbackAction = 'recover';
            recover.dataset.recoveryMode = mode;
            recover.textContent = title;
            recover.addEventListener('click', event => {
                event.preventDefault();
                event.stopPropagation();
                if (isRemoteImageLocalRetry(element, entry.kind)) {
                    if (generation !== entry.eventGeneration || renderCommitPending || !root.contains(element)) return;
                    localRecoveryActions.get(element)?.();
                    return;
                }
                entry.post('recover');
            });
            entry.controls.insertBefore(recover, entry.trigger);
        } else if (title && existingRecover) {
            existingRecover.textContent = title;
            existingRecover.dataset.recoveryMode = mode;
        } else if (!title && existingRecover) {
            existingRecover.remove();
        }
    }

    function syncControlLanguage(element: Element, entry: ControlEntry): void {
        const language = currentRendererLanguage();
        entry.language = language;
        entry.triggerLabel.textContent = REPORT_LABELS[language] || REPORT_LABELS.en;
        entry.inspectBtn.textContent = REVIEW_LABELS[language] || REVIEW_LABELS.en;
        if (entry.fallbackShown) {
            const text = FALLBACK_GUIDANCE[language] || FALLBACK_GUIDANCE.en;
            entry.trigger.title = text;
            entry.trigger.setAttribute('aria-description', text);
            const status = entry.controls.querySelector<HTMLElement>('.error-feedback-fallback');
            if (status) status.textContent = text;
        } else {
            const disclosureText = REPORT_DISCLOSURES[language] || REPORT_DISCLOSURES.en;
            entry.trigger.title = disclosureText;
            entry.trigger.setAttribute('aria-description', disclosureText);
        }
        syncUnsupportedHint(element, entry);
        syncRecoverButton(element, entry);
    }

    function removeEntry(element: Element): void {
        const entry = externalControls.get(element);
        if (!entry) return;
        const { controls, region } = entry;
        controls.remove();
        externalControls.delete(element);
        attached.delete(element);
        claimedErrorElements.delete(element);
        if (region.isConnected && region.classList.contains('error-feedback-region')) {
            if (!region.querySelector('.error-feedback-controls')) {
                region.replaceWith(...Array.from(region.childNodes));
            } else {
                syncRegionLayout(region);
            }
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
            syncControlLanguage(element, existing);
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

        const relativeLineNumbers = document.documentElement.getAttribute('data-line-numbers-relative') === 'true';
        const sourceBlock = element.closest('[data-source-line]');
        const first = Number(element.getAttribute('data-math-first') ?? sourceBlock?.getAttribute('data-source-line'));
        const last = Number(element.getAttribute('data-math-last') ?? sourceBlock?.getAttribute('data-source-line-end'));
        const sourceRange = !relativeLineNumbers && Number.isInteger(first) && Number.isInteger(last) && first > 0 && last >= first && last - first < 100 && last <= 100000000
            ? { lineStart: first, lineEnd: last }
            : {};

        // Bound distinct incidents within native registry limits using a category overflow bucket
        // so the 101st failure remains actionable instead of silently becoming a dead button.
        // Positioned module failures each get their own ID within the limit so clicking the 2nd
        // failed Vega/Mermaid block opens its own source lines instead of the 1st block's (W5-12).
        const { id, isFirstAllocationForID, shareIncident } = allocateIncidentID(
            kind,
            reason,
            kind === 'math' || sourceRange.lineStart !== undefined
        );

        // Shared incidents never attach a single block's line range so they cannot misattribute source.
        const effectiveRange = shareIncident ? {} : sourceRange;
        const language = currentRendererLanguage();

        const controls = document.createElement('span');
        controls.className = 'error-feedback-controls';
        markRendererOwned(controls, 'ui-control');

        // Direct one-click feedback action enters GitHub Issues with safe diagnostics only without
        // requiring a compulsory local report editor (AGENTS.md / H6-18).
        const trigger = document.createElement('button');
        trigger.type = 'button';
        trigger.className = 'error-feedback-trigger';
        trigger.dataset.feedbackAction = 'report';
        const disclosureText = REPORT_DISCLOSURES[language] || REPORT_DISCLOSURES.en;
        trigger.title = disclosureText;
        trigger.setAttribute('aria-description', disclosureText);
        const icon = document.createElement('span');
        icon.textContent = '!';
        icon.setAttribute('aria-hidden', 'true');
        const label = document.createElement('span');
        label.textContent = REPORT_LABELS[language] || REPORT_LABELS.en;
        trigger.append(icon, document.createTextNode(' '), label);

        // Optional native review dialog lets users inspect/exclude diagnostics or attach reproduction files.
        const inspectBtn = document.createElement('button');
        inspectBtn.type = 'button';
        inspectBtn.className = 'error-feedback-inspect';
        inspectBtn.dataset.feedbackAction = 'inspect';
        inspectBtn.setAttribute('aria-haspopup', 'dialog');
        inspectBtn.textContent = REVIEW_LABELS[language] || REVIEW_LABELS.en;

        let entryRef: ControlEntry | null = null;
        const showAccessibleFallback = (): void => {
            const activeLang = entryRef?.language || currentRendererLanguage();
            const text = FALLBACK_GUIDANCE[activeLang] || FALLBACK_GUIDANCE.en;
            if (entryRef) entryRef.fallbackShown = true;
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

        const post = (action: 'record' | 'report' | 'inspect' | 'recover'): void => {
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
            post('report');
        });
        inspectBtn.addEventListener('click', event => {
            event.preventDefault();
            event.stopPropagation();
            post('inspect');
        });

        controls.append(trigger, inspectBtn);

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

        const entry: ControlEntry = {
            controls,
            region,
            trigger,
            triggerLabel: label,
            inspectBtn,
            kind,
            reason,
            eventGeneration,
            language,
            fallbackShown: false,
            post,
        };
        entryRef = entry;
        syncUnsupportedHint(element, entry);
        syncRecoverButton(element, entry);
        externalControls.set(element, entry);
        syncRegionLayout(region);
        if (isFirstAllocationForID || !deliveredRecordIDsInGeneration.has(id)) {
            post('record');
        }
    }

    function pruneResolved(): void {
        for (const [element, entry] of Array.from(externalControls.entries())) {
            if (!root.contains(element) || !isErrorStillActive(element, entry.kind, requireOwned)) {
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
    observer.observe(root, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'data-choose-image-folder', 'data-image-provenance'] });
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
