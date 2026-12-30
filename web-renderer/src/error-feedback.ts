import './styles/error-feedback.css';
import { shellElementById } from './reading-controls';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { currentRendererLanguage, rendererLabels, rendererLabelsForLanguage } from './renderer-strings';
import { hasVisibilityHiddenAncestor, isAuthorHiddenElement } from './authored-visibility';

export type ErrorKind = 'renderer' | 'source' | 'mermaid' | 'typst' | 'graphviz' | 'vega' | 'math' | 'search' | 'images' | 'copy' | 'link';
export type NativeRecoveryAction = 'retry' | 'chooseImageFolder' | 'openDocument' | 'exportHTML';

const MAX_DISTINCT_INCIDENTS = 90;

let generation = '';
let pendingGeneration: string | null = null;
let pendingGenerationRevision = 0;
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
export function pendingFeedbackGenerationRevision(): number { return pendingGenerationRevision; }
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
    ++pendingGenerationRevision;
}

/**
 * Clears a staged pending generation when a deferred Quick Look refresh is cancelled before
 * committing, without disturbing the active committed generation (W24-01).
 */
export function clearStagedFeedbackGeneration(expected?: string): void {
    if (renderCommitPending) return;
    if (expected === undefined || pendingGeneration === expected) {
        pendingGeneration = null;
        ++pendingGenerationRevision;
    }
}

/**
 * Marks a new document render as pending before its DOM commits so stale controls
 * from the previous document immediately become inert and cannot record under the new generation.
 */
export function beginPendingFeedbackGeneration(value: string): void {
    renderCommitPending = true;
    pendingGeneration = value;
    ++pendingGenerationRevision;
    resetGenerationState('');
    for (const invalidate of activeInvalidators) invalidate();
}

/**
 * Commits the generation once the new document's DOM has been published,
 * allowing error feedback scanning for the newly committed root.
 * When `capturedPendingRevision` is provided, preserves any newer staged pending generation
 * that arrived after this render began (W21-02).
 */
export function commitFeedbackGeneration(value?: string, capturedPendingRevision?: number): void {
    const effective = value ?? pendingGeneration ?? generation;
    const prevGeneration = generation;
    renderCommitPending = false;
    if (capturedPendingRevision === undefined || capturedPendingRevision === pendingGenerationRevision) {
        pendingGeneration = null;
    }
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
        ++pendingGenerationRevision;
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
/** Direct Report opens GitHub Issues with safe technical diagnostics only; the user confirms publication on GitHub (Q16-12). */
const REPORT_DISCLOSURES: Record<string, string> = {
    en: 'Opens GitHub Issues with safe technical diagnostics only (no document content or paths). You confirm publication on GitHub.',
    zh: '直接打开 GitHub Issues 并仅附带安全技术诊断信息（不含文档内容或路径），在 GitHub 上由您确认提交。',
    de: 'Öffnet GitHub Issues direkt mit sicheren technischen Diagnosedaten (ohne Dokumentinhalt oder Pfade). Sie bestätigen die Veröffentlichung auf GitHub.',
    fr: 'Ouvre directement GitHub Issues avec uniquement des diagnostics techniques sûrs (sans contenu ni chemins). Vous confirmez la publication sur GitHub.',
    es: 'Abre GitHub Issues directamente solo con diagnósticos técnicos seguros (sin contenido ni rutas). Usted confirma la publicación en GitHub.',
    ar: 'يفتح GitHub Issues مباشرة ببيانات تشخيصية تقنية آمنة فقط (دون محتوى المستند أو المسارات)، وتؤكد النشر بنفسك على GitHub.',
};
/** Review opens FluxMarkdown locally to inspect diagnostics and optional reproduction materials before GitHub confirmation (Q16-12). */
const APP_REVIEW_DISCLOSURES: Record<string, string> = {
    en: 'Opens FluxMarkdown to review this error, diagnostics, and optional reproduction materials before you confirm on GitHub.',
    zh: '打开 FluxMarkdown 本地检查此错误、诊断信息及可选复现材料，确认后再提交至 GitHub。',
    de: 'Öffnet FluxMarkdown lokal zur Prüfung dieses Fehlers, der Diagnosedaten und optionaler Reproduktionsdateien vor der Bestätigung auf GitHub.',
    fr: 'Ouvre FluxMarkdown localement pour vérifier cette erreur, les diagnostics et les éléments de reproduction facultatifs avant confirmation sur GitHub.',
    es: 'Abre FluxMarkdown localmente para revisar este error, los diagnósticos y materiales opcionales antes de confirmar en GitHub.',
    ar: 'يفتح FluxMarkdown محليًا لمراجعة هذا الخطأ والبيانات التشخيصية ومواد إعادة الإنتاج الاختيارية قبل التأكيد على GitHub.',
};
const QUICKLOOK_REVIEW_DISCLOSURES: Record<string, string> = {
    en: 'Opens FluxMarkdown to review this error, system information, and the captured preview locally before you confirm on GitHub.',
    zh: '将打开 FluxMarkdown 本地检查此错误、系统信息及已捕获的预览内容，随后在 GitHub 上由您确认提交。',
    de: 'Öffnet FluxMarkdown, um diesen Fehler, Systeminformationen und die erfasste Vorschau lokal zu prüfen, bevor Sie auf GitHub bestätigen.',
    fr: 'Ouvre FluxMarkdown pour vérifier localement cette erreur, les informations système et l’aperçu capturé avant confirmation sur GitHub.',
    es: 'Abre FluxMarkdown para revisar localmente este error, la información del sistema y la vista previa capturada antes de confirmar en GitHub.',
    ar: 'يفتح FluxMarkdown لمراجعة هذا الخطأ ومعلومات النظام والمعاينة الملتقطة محليًا قبل التأكيد على GitHub.',
};

function reportDisclosureForCurrentContext(language: string): string {
    return REPORT_DISCLOSURES[language] || REPORT_DISCLOSURES.en;
}

function reviewDisclosureForCurrentContext(language: string): string {
    const ctx = document.documentElement.getAttribute('data-context') || window.__fluxContext || 'app';
    if (ctx === 'quicklook' || ctx === 'finder') {
        return QUICKLOOK_REVIEW_DISCLOSURES[language] || QUICKLOOK_REVIEW_DISCLOSURES.en;
    }
    return APP_REVIEW_DISCLOSURES[language] || APP_REVIEW_DISCLOSURES.en;
}
const REVIEW_LABELS: Record<string, string> = { en: 'Review…', zh: '检查…', de: 'Prüfen…', fr: 'Vérifier…', es: 'Revisar…', ar: 'مراجعة…' };
const RETRY_TITLES: Record<string, string> = {
    en: 'Try Again',
    zh: '重试',
    de: 'Erneut versuchen',
    fr: 'Réessayer',
    es: 'Reintentar',
    ar: 'إعادة المحاولة',
};

interface FallbackStrings {
    unavailable: string;
    recoveryUnavailable: string;
    copy: string;
    copied: string;
    copyFailed: string;
    summaryLabel: string;
}

const FALLBACK_STRINGS: Record<string, FallbackStrings> = {
    en: {
        unavailable: 'Could not reach the feedback dialog. Try again or copy this safe incident summary.',
        recoveryUnavailable: 'Could not run the recovery action right now. Try again or copy this safe incident summary.',
        copy: 'Copy Summary',
        copied: 'Summary copied.',
        copyFailed: 'Copy failed. Select the summary below to copy it manually.',
        summaryLabel: 'Safe incident summary',
    },
    zh: {
        unavailable: '暂时无法打开反馈窗口。请重试，或复制下方安全问题摘要。',
        recoveryUnavailable: '暂时无法执行修复操作。请重试，或复制下方安全问题摘要。',
        copy: '复制摘要',
        copied: '已复制摘要。',
        copyFailed: '复制失败。请在下方选择摘要手动复制。',
        summaryLabel: '安全问题摘要',
    },
    de: {
        unavailable: 'Der Feedback-Dialog konnte nicht erreicht werden. Versuche es erneut oder kopiere diese sichere Zusammenfassung.',
        recoveryUnavailable: 'Die Wiederherstellungsaktion konnte derzeit nicht ausgeführt werden. Versuche es erneut oder kopiere diese sichere Zusammenfassung.',
        copy: 'Zusammenfassung kopieren',
        copied: 'Zusammenfassung kopiert.',
        copyFailed: 'Kopieren fehlgeschlagen. Wähle die Zusammenfassung unten zum manuellen Kopieren aus.',
        summaryLabel: 'Sichere Problemzusammenfassung',
    },
    fr: {
        unavailable: 'Impossible d’ouvrir la fenêtre de signalement. Réessayez ou copiez ce résumé sécurisé.',
        recoveryUnavailable: 'Impossible d’exécuter l’action de récupération pour le moment. Réessayez ou copiez ce résumé sécurisé.',
        copy: 'Copier le résumé',
        copied: 'Résumé copié.',
        copyFailed: 'Échec de la copie. Sélectionnez le résumé ci-dessous pour le copier manuellement.',
        summaryLabel: 'Résumé sécurisé de l’incident',
    },
    es: {
        unavailable: 'No se pudo abrir el diálogo de informes. Vuelve a intentarlo o copia este resumen seguro.',
        recoveryUnavailable: 'No se pudo ejecutar la acción de recuperación en este momento. Vuelve a intentarlo o copia este resumen seguro.',
        copy: 'Copiar resumen',
        copied: 'Resumen copiado.',
        copyFailed: 'No se pudo copiar. Selecciona el resumen abajo para copiarlo manualmente.',
        summaryLabel: 'Resumen seguro del incidente',
    },
    ar: {
        unavailable: 'تعذر الوصول إلى نافذة الإبلاغ. أعد المحاولة أو انسخ هذا الملخص الآمن.',
        recoveryUnavailable: 'تعذر تنفيذ إجراء الاسترداد حاليًا. أعد المحاولة أو انسخ هذا الملخص الآمن.',
        copy: 'نسخ الملخص',
        copied: 'تم نسخ الملخص.',
        copyFailed: 'تعذر النسخ. حدد الملخص أدناه لنسخه يدويًا.',
        summaryLabel: 'ملخص آمن للمشكلة',
    },
};

interface FallbackIncidentSnapshot {
    id: string;
    kind: ErrorKind;
    reason: string;
    lineStart?: number;
    lineEnd?: number;
}

function buildAllowlistedIncidentSummary(snapshot: FallbackIncidentSnapshot): string {
    const context = document.documentElement.getAttribute('data-context') || 'app';
    const lines = [
        'FluxMarkdown Incident Summary',
        `Incident ID: ${snapshot.id || 'unassigned'}`,
        `Component: ${snapshot.kind}`,
        `Reason: ${snapshot.reason}`,
        `Context: ${context}`,
    ];
    if (snapshot.lineStart !== undefined && snapshot.lineEnd !== undefined) {
        lines.push(`Lines: ${snapshot.lineStart}-${snapshot.lineEnd}`);
    }
    return lines.join('\n');
}

type FeedbackInteractiveAction = 'report' | 'inspect' | 'recover';

interface FeedbackBridgeFallback {
    show: (failedAction: FeedbackInteractiveAction) => void;
    clear: () => void;
    syncLanguage: () => void;
    isShown: () => boolean;
}

/**
 * Shared actionable fallback when the native `errorFeedback` bridge is unavailable or throws (W12-08, W13-04).
 * Retains the original incident identity and failed action (report, inspect, or recover), exposes retry
 * against that exact action and incident ID, and provides a selectable, copyable allowlisted summary.
 */
function createFeedbackBridgeFallback(
    controls: HTMLElement,
    primaryButton: HTMLButtonElement,
    getIncident: () => FallbackIncidentSnapshot,
    onRetry: (action: FeedbackInteractiveAction) => void
): FeedbackBridgeFallback {
    let shown = false;
    let lastFailedAction: FeedbackInteractiveAction = 'report';
    let lastCopyState: 'idle' | 'copied' | 'failed' = 'idle';
    let panel: HTMLElement | null = null;
    let statusEl: HTMLElement | null = null;
    let retryBtn: HTMLButtonElement | null = null;
    let copyBtn: HTMLButtonElement | null = null;
    let summaryEl: HTMLTextAreaElement | null = null;

    const getStrings = (lang: string): FallbackStrings => FALLBACK_STRINGS[lang] || FALLBACK_STRINGS.en;

    const updateTexts = (): void => {
        const lang = currentRendererLanguage();
        const strings = getStrings(lang);
        if (!shown) {
            const disclosureText = reportDisclosureForCurrentContext(lang);
            primaryButton.title = disclosureText;
            primaryButton.setAttribute('aria-description', disclosureText);
            return;
        }
        const failureMsg = lastFailedAction === 'recover' ? strings.recoveryUnavailable : strings.unavailable;
        primaryButton.title = failureMsg;
        primaryButton.setAttribute('aria-description', failureMsg);
        if (statusEl) {
            statusEl.textContent = lastCopyState === 'copied'
                ? strings.copied
                : lastCopyState === 'failed'
                    ? strings.copyFailed
                    : failureMsg;
        }
        if (retryBtn) retryBtn.textContent = RETRY_TITLES[lang] || RETRY_TITLES.en;
        if (copyBtn) copyBtn.textContent = strings.copy;
        if (summaryEl) {
            summaryEl.setAttribute('aria-label', strings.summaryLabel);
            summaryEl.value = buildAllowlistedIncidentSummary(getIncident());
        }
    };

    const ensurePanel = (): void => {
        if (panel && panel.isConnected) return;
        panel = document.createElement('div');
        panel.className = 'error-feedback-fallback';
        panel.setAttribute('role', 'region');

        statusEl = document.createElement('span');
        statusEl.className = 'error-feedback-fallback-status';
        statusEl.setAttribute('role', 'status');
        statusEl.setAttribute('aria-live', 'polite');

        const actions = document.createElement('span');
        actions.className = 'error-feedback-fallback-actions';

        retryBtn = document.createElement('button');
        retryBtn.type = 'button';
        retryBtn.className = 'error-feedback-fallback-retry';
        retryBtn.addEventListener('click', event => {
            event.preventDefault();
            event.stopPropagation();
            lastCopyState = 'idle';
            onRetry(lastFailedAction);
        });

        copyBtn = document.createElement('button');
        copyBtn.type = 'button';
        copyBtn.className = 'error-feedback-fallback-copy';
        copyBtn.addEventListener('click', async event => {
            event.preventDefault();
            event.stopPropagation();
            const text = buildAllowlistedIncidentSummary(getIncident());
            if (summaryEl) summaryEl.value = text;
            let copied = false;
            try {
                if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
                    await navigator.clipboard.writeText(text);
                    copied = true;
                }
            } catch {
                copied = false;
            }
            if (!panel?.isConnected) return;
            lastCopyState = copied ? 'copied' : 'failed';
            updateTexts();
            if (!copied && summaryEl) {
                summaryEl.focus();
                summaryEl.select();
            }
        });

        actions.append(retryBtn, copyBtn);

        summaryEl = document.createElement('textarea');
        summaryEl.className = 'error-feedback-fallback-summary';
        summaryEl.readOnly = true;
        summaryEl.rows = 4;

        panel.append(statusEl, actions, summaryEl);
        controls.append(panel);
    };

    return {
        show(failedAction) {
            lastFailedAction = failedAction;
            lastCopyState = 'idle';
            shown = true;
            ensurePanel();
            updateTexts();
        },
        clear() {
            shown = false;
            lastCopyState = 'idle';
            panel?.remove();
            panel = null;
            statusEl = null;
            retryBtn = null;
            copyBtn = null;
            summaryEl = null;
            updateTexts();
        },
        syncLanguage() {
            updateTexts();
        },
        isShown() {
            return shown;
        },
    };
}

function allocateIncidentID(kind: ErrorKind, reason: string, allowDistinct: boolean, recoveryAction?: NativeRecoveryAction): { id: string; isFirstAllocationForID: boolean; shareIncident: boolean } {
    const group = `${kind}:${reason}:${recoveryAction ?? 'none'}`;
    const isOverflow = allocatedIDsInGeneration.size >= MAX_DISTINCT_INCIDENTS;
    const shareIncident = isOverflow || !allowDistinct;
    const groupKey = isOverflow ? `overflow:${group}` : group;
    const id = (shareIncident ? groupIDs.get(groupKey) : undefined) || String(++nextID);
    if (shareIncident) groupIDs.set(groupKey, id);
    const isFirstAllocationForID = !allocatedIDsInGeneration.has(id);
    allocatedIDsInGeneration.add(id);
    return { id, isFirstAllocationForID, shareIncident };
}

export function validateFeedbackSourceRange(lineStart?: number, lineEnd?: number): { lineStart?: number; lineEnd?: number } {
    if (document.documentElement.getAttribute('data-line-numbers-relative') === 'true') {
        return {};
    }
    if (
        typeof lineStart === 'number' &&
        typeof lineEnd === 'number' &&
        Number.isInteger(lineStart) &&
        Number.isInteger(lineEnd) &&
        lineStart > 0 &&
        lineEnd >= lineStart &&
        lineEnd - lineStart < 100 &&
        lineEnd <= 100_000_000
    ) {
        return { lineStart, lineEnd };
    }
    return {};
}

export function quickLookDocumentRecoveryTitle(language: string = currentRendererLanguage()): string {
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

export function quickLookRecoveryTitle(language: string = currentRendererLanguage()): string {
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

/**
 * Captures a standalone renderer incident immediately at failure time through the shared numeric ID
 * allocator and builds disclosure + optional Review… + accessible fallback controls (W11-02, W14-10, W15-14).
 */
export function createStandaloneIncidentFeedbackControls(options: {
    kind: ErrorKind;
    reason?: string;
    recoveryAction?: NativeRecoveryAction;
    lineStart?: number;
    lineEnd?: number;
    extraClassName?: string;
}): {
    controls: HTMLElement;
    reportButton: HTMLButtonElement;
    inspectButton: HTMLButtonElement;
    recover: () => boolean;
    dispose: () => void;
} {
    const eventGeneration = generation;
    const kind = options.kind;
    const reason = options.reason ?? 'operationFailed';
    const recoveryAction = options.recoveryAction;
    const sourceRange = validateFeedbackSourceRange(options.lineStart, options.lineEnd);
    let id = '';
    let isFirstAllocationForID = false;
    let effectiveRange: { lineStart?: number; lineEnd?: number } = {};
    if (eventGeneration && !renderCommitPending) {
        const allocated = allocateIncidentID(kind, reason, sourceRange.lineStart !== undefined);
        id = allocated.id;
        isFirstAllocationForID = allocated.isFirstAllocationForID;
        // Shared or overflow incidents never attach a single block's line range (W15-14).
        effectiveRange = allocated.shareIncident ? {} : sourceRange;
    }

    const controls = document.createElement('span');
    controls.className = `error-feedback-controls ${options.extraClassName ?? 'link-open-failure-feedback'}`;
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

    let disposed = false;

    const buildPayload = (action: 'record' | 'report' | 'inspect' | 'recover') => ({
        action,
        kind,
        generation: eventGeneration,
        id,
        reason,
        ...(recoveryAction ? { recoveryAction } : {}),
        ...effectiveRange,
    });

    const getErrorFeedbackBridge = () => window.webkit?.messageHandlers?.errorFeedback;

    const post = (action: 'record' | 'report' | 'inspect' | 'recover'): boolean => {
        if (disposed) return false;
        if (!eventGeneration || !id || generation !== eventGeneration || renderCommitPending) {
            if (action !== 'record') fallback.show(action);
            return false;
        }
        const bridge = getErrorFeedbackBridge();
        if (!bridge) {
            if (action !== 'record') fallback.show(action);
            return false;
        }
        if (action !== 'record' && !deliveredRecordIDsInGeneration.has(id)) {
            try {
                bridge.postMessage(buildPayload('record'));
                deliveredRecordIDsInGeneration.add(id);
            } catch {
                fallback.show(action);
                return false;
            }
        }
        try {
            bridge.postMessage(buildPayload(action));
            if (action === 'record') {
                deliveredRecordIDsInGeneration.add(id);
            } else if (fallback.isShown()) {
                fallback.clear();
            }
            return true;
        } catch {
            if (action !== 'record') fallback.show(action);
            return false;
        }
    };

    const fallback = createFeedbackBridgeFallback(
        controls,
        reportButton,
        () => ({ id, kind, reason, ...effectiveRange }),
        action => post(action)
    );

    const syncLanguage = (): void => {
        if (disposed) return;
        const lang = currentRendererLanguage();
        reportButton.textContent = rendererLabels().reportProblem;
        inspectButton.textContent = REVIEW_LABELS[lang] || REVIEW_LABELS.en;
        const reviewDisclosure = reviewDisclosureForCurrentContext(lang);
        inspectButton.title = reviewDisclosure;
        inspectButton.setAttribute('aria-description', reviewDisclosure);
        fallback.syncLanguage();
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

    return { controls, reportButton, inspectButton, recover: () => post('recover'), dispose };
}

export function createLinkFailureFeedbackControls(options?: {
    recoveryAction?: NativeRecoveryAction;
}): {
    controls: HTMLElement;
    reportButton: HTMLButtonElement;
    inspectButton: HTMLButtonElement;
    recover: () => boolean;
    dispose: () => void;
} {
    return createStandaloneIncidentFeedbackControls({
        kind: 'link',
        reason: 'operationFailed',
        recoveryAction: options?.recoveryAction,
        extraClassName: 'link-open-failure-feedback',
    });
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
const IGNORED_SHELL_IDS = ['reading-status', 'reading-controls', 'toc-container', 'zoom-feedback'] as const;

function resolveIgnoredShellNodes(): HTMLElement[] {
    const nodes: HTMLElement[] = [];
    for (const id of IGNORED_SHELL_IDS) {
        const shellEl = shellElementById(id);
        if (shellEl) nodes.push(shellEl);
    }
    return nodes;
}

/**
 * Ignores mutations inside the REAL shell chrome nodes (resolved once per batch outside
 * `#markdown-preview` via `shellElementById`) and renderer-owned `.error-feedback-controls`,
 * so document-authored elements colliding with shell IDs like `#toc-container` still receive
 * error feedback without O(N^2) DOM queries on large progressive renders (W23-23).
 */
function isIgnoredMutationTarget(
    el: Element,
    boundary: Element,
    ignoredShellNodes: readonly HTMLElement[]
): boolean {
    for (let i = 0; i < ignoredShellNodes.length; i++) {
        if (ignoredShellNodes[i].contains(el)) return true;
    }
    let cur: Element | null = el;
    while (cur && cur !== boundary) {
        // Ignore only owned `.error-feedback-controls` (NOT `.block-copy-tools` / `.selection-copy-tools`,
        // which intentionally mount `.block-copy-error` inside themselves for error-feedback pickup).
        if (cur.classList.contains('error-feedback-controls') && isRendererOwned(cur, 'ui-control')) return true;
        cur = cur.parentElement;
    }
    return false;
}

function isElementHidden(element: Element, root?: Element | null): boolean {
    return isAuthorHiddenElement(element, root, { includeAriaHidden: false });
}

function isErrorStillActive(element: Element, kind: ErrorKind, requireOwned: boolean, root?: Element | null): boolean {
    if (!element.isConnected || isElementHidden(element, root)) return false;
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
 * - Never mount feedback controls inside an `<svg>` (e.g. Mermaid `<foreignObject>` formula errors),
 *   so live recovery buttons stay outside the drawing and never contaminate exported SVGs (W19-07).
 * - Never detach an `<img>` from its `<picture>` parent (avoids WHATWG source-selection reload loop).
 * - Never insert feedback buttons inside an `<a>` link (prevents activating feedback from navigating the link).
 * - Never trap controls inside an `aria-hidden="true"` wrapper when mounting on a visible sibling (R43 F-03).
 */
function safeAnchorTarget(element: Element, root: HTMLElement): Element {
    let target: Element = element;
    const enclosingSvg = element.closest('svg');
    if (enclosingSvg && root.contains(enclosingSvg)) {
        const diagramHost = enclosingSvg.closest('.mermaid, .svg-image-diagram');
        if (diagramHost && root.contains(diagramHost) && diagramHost !== root) {
            target = diagramHost;
        } else {
            target = enclosingSvg;
        }
    }
    if (target.tagName === 'IMG') {
        const picture = target.closest('picture');
        if (picture && root.contains(picture) && picture !== root) {
            target = picture;
        }
    }
    const anchor = target.closest('a');
    if (anchor && root.contains(anchor) && anchor !== root) {
        target = anchor;
    }
    // R44 F-07: Bound authored `aria-hidden="true"` climbing to the enclosing document or diagram
    // focus surface and ignore temporary modal overlay shields (`HelpOverlay` / `DiagramFocus`)
    // so an image error while Help is open never wraps `#reading-layout` outside `#markdown-preview`.
    const surfaceBoundary = element.closest('#markdown-preview, #diagram-focus-body');
    const ariaBoundary = (surfaceBoundary && root.contains(surfaceBoundary)) ? surfaceBoundary : root;
    let cur: Element | null = target;
    let outermostAriaHidden: Element | null = null;
    while (cur && cur !== ariaBoundary && cur !== root) {
        if (
            cur.getAttribute('aria-hidden') === 'true'
            && !isRendererOwned(cur, 'overlay-shield')
            && !cur.closest('mjx-container')
        ) {
            outermostAriaHidden = cur;
        }
        cur = cur.parentElement;
    }
    if (outermostAriaHidden && root.contains(outermostAriaHidden)) {
        target = outermostAriaHidden;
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
        recoveryAction?: NativeRecoveryAction;
        eventGeneration: string;
        language: string;
        fallback: FeedbackBridgeFallback;
        post: (action: 'record' | 'report' | 'inspect' | 'recover') => void;
    }
    const externalControls = new Map<Element, ControlEntry>();
    const ownerByControls = new Map<HTMLElement, Element>();
    let dirtyRegionsBatch: Set<HTMLElement> | null = null;

    function syncRegionLayout(region: HTMLElement): void {
        const groups = Array.from(region.children).filter(
            (child): child is HTMLElement => child instanceof HTMLElement && child.classList.contains('error-feedback-controls')
        );
        const multi = groups.length > 1;
        region.classList.toggle('error-feedback-region-multi', multi);
        groups.forEach((group, idx) => {
            if (multi) {
                const owner = ownerByControls.get(group);
                const alt = owner?.tagName === 'IMG' ? (owner.getAttribute('alt') || '').trim() : '';
                group.setAttribute('role', 'group');
                group.setAttribute('aria-label', alt || String(idx + 1));
            } else {
                group.removeAttribute('role');
                group.removeAttribute('aria-label');
            }
        });
    }

    function scheduleRegionLayout(region: HTMLElement): void {
        if (dirtyRegionsBatch) {
            dirtyRegionsBatch.add(region);
        } else if (region.isConnected) {
            syncRegionLayout(region);
        }
    }

    function withRegionBatch(fn: () => void): void {
        if (dirtyRegionsBatch) {
            fn();
            return;
        }
        const batch = new Set<HTMLElement>();
        dirtyRegionsBatch = batch;
        try {
            fn();
        } finally {
            dirtyRegionsBatch = null;
            for (const region of batch) {
                if (region.isConnected) {
                    syncRegionLayout(region);
                }
            }
        }
    }

    function isRemoteImageLocalRetry(element: Element, kind: ErrorKind): boolean {
        return kind === 'images'
            && element.getAttribute('data-choose-image-folder') !== 'true'
            && element.getAttribute('data-image-provenance') === 'remote'
            && localRecoveryActions.has(element);
    }

    function isSearchLiteralRecovery(element: Element, kind: ErrorKind, reason: string): boolean {
        return kind === 'search'
            && reason === 'invalidInput'
            && localRecoveryActions.has(element);
    }

    function appDocumentRecoveryTitle(language: string): string {
        if (document.documentElement.getAttribute('data-file-backed') === 'false') {
            const saveAsTitles: Record<string, string> = {
                en: 'Save As…',
                zh: '存储为…',
                de: 'Sichern unter…',
                fr: 'Enregistrer sous…',
                es: 'Guardar como…',
                ar: 'حفظ باسم…',
            };
            return saveAsTitles[language] || saveAsTitles.en;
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

    interface RecoveryDecision {
        title: string | null;
        mode: 'retry-remote' | 'search-literal' | 'native';
        recoveryAction?: NativeRecoveryAction;
    }

    /**
     * WR-02: Derive the user-visible button label AND the validated native recovery action from
     * one single decision so document actions ("Open in Editor" / "Save As…") never route to
     * `chooseImageFolder` on ambiguous responsive candidates or untitled documents.
     */
    function resolveRecoveryDecision(element: Element, kind: ErrorKind, reason: string, language: string): RecoveryDecision {
        if (kind === 'images') {
            const isFileBacked = document.documentElement.getAttribute('data-file-backed') !== 'false';
            const ctx = document.documentElement.getAttribute('data-context');
            if (
                element.getAttribute('data-choose-image-folder') === 'true'
                && isFileBacked
                && ctx !== 'quicklook'
                && ctx !== 'finder'
            ) {
                const titles: Record<string, string> = {
                    en: 'Choose Image Folder…',
                    zh: '选择图片文件夹…',
                    de: 'Bildordner auswählen…',
                    fr: 'Choisir le dossier des images…',
                    es: 'Elegir carpeta de imágenes…',
                    ar: 'اختيار مجلد الصور…',
                };
                return { title: titles[language] || titles.en, mode: 'native', recoveryAction: 'chooseImageFolder' };
            }
            const provenance = element.getAttribute('data-image-provenance');
            if (provenance === 'local' || provenance === 'embedded' || provenance === 'unknown' || element.getAttribute('data-invalid-image-source') === 'true') {
                const title = (ctx === 'quicklook' || ctx === 'finder')
                    ? quickLookRecoveryTitle(language)
                    : appDocumentRecoveryTitle(language);
                return { title, mode: 'native', recoveryAction: 'openDocument' };
            }
            if (isRemoteImageLocalRetry(element, kind)) {
                return { title: RETRY_TITLES[language] || RETRY_TITLES.en, mode: 'retry-remote' };
            }
            return { title: null, mode: 'native' };
        }
        if (reason === 'moduleUnavailable' || kind === 'renderer' || kind === 'source') {
            return { title: RETRY_TITLES[language] || RETRY_TITLES.en, mode: 'native', recoveryAction: 'retry' };
        }
        // R59 W-F06 & W-F07, R61 W-F12, R62 W-F07: Timeout failures during diagram, Typst, or math
        // rendering offer Retry rather than sending the reader to edit valid source syntax.
        if (
            (kind === 'mermaid' && (element.classList.contains('mermaid-timeout-error') || element.getAttribute('data-mermaid-failure') === 'timeout'))
            || (kind === 'graphviz' && (element.classList.contains('graphviz-timeout-error') || element.getAttribute('data-graphviz-failure') === 'timeout'))
            || (kind === 'vega' && (element.classList.contains('vega-timeout-error') || element.getAttribute('data-vega-failure') === 'timeout'))
            || (kind === 'typst' && (element.classList.contains('typst-timeout-error') || element.getAttribute('data-typst-failure') === 'timeout'))
            || (kind === 'math' && element.getAttribute('data-math-failure') === 'timeout')
        ) {
            return { title: RETRY_TITLES[language] || RETRY_TITLES.en, mode: 'native', recoveryAction: 'retry' };
        }
        if (kind === 'copy' && element.getAttribute('data-copy-oversized') === 'true') {
            const ctx = document.documentElement.getAttribute('data-context');
            const title = (ctx === 'quicklook' || ctx === 'finder')
                ? quickLookRecoveryTitle(language)
                : appDocumentRecoveryTitle(language);
            return { title, mode: 'native', recoveryAction: 'openDocument' };
        }
        if (kind === 'mermaid' || kind === 'typst' || kind === 'graphviz' || kind === 'vega' || kind === 'math') {
            const ctx = document.documentElement.getAttribute('data-context');
            const title = (ctx === 'quicklook' || ctx === 'finder')
                ? quickLookRecoveryTitle(language)
                : appDocumentRecoveryTitle(language);
            return { title, mode: 'native', recoveryAction: 'openDocument' };
        }
        if (isSearchLiteralRecovery(element, kind, reason)) {
            return { title: rendererLabelsForLanguage(language).searchFindAsLiteral, mode: 'search-literal' };
        }
        return { title: null, mode: 'native' };
    }

    function syncMathHint(element: Element, entry: ControlEntry): void {
        let hintText: string | null = null;
        let moduleNoticeTitle: string | null = null;
        let diagnosticDetails: string | null = null;
        const lbl = rendererLabels();
        if (entry.kind === 'math') {
            if (element.classList.contains('math-resource-unsupported')) {
                hintText = lbl.mathUnsupportedResource;
            } else if (element.classList.contains('math-input-limit')) {
                hintText = element.getAttribute('data-math-limit-kind') === 'document'
                    ? lbl.mathDocumentLimit
                    : lbl.mathExpressionLimit;
            } else if (element.getAttribute('data-math-failure') === 'timeout' && !element.classList.contains('module-load-error')) {
                // R59 W-F07: Distinguish a running MathJax typesetting timeout from module-load failure.
                moduleNoticeTitle = lbl.mathTimeoutError;
                hintText = lbl.mathTimeoutGuidance;
            } else if (entry.reason === 'moduleUnavailable' || element.classList.contains('module-load-error')) {
                // W31-09: Explain math module-load failures with a localized title + retry guidance.
                moduleNoticeTitle = lbl.mathModuleUnavailable;
                hintText = lbl.mathModuleUnavailableGuidance;
            } else if (entry.reason === 'mathReference' || element.getAttribute('data-math-failure') === 'unresolved-reference') {
                // W31-09: Explain unresolved equation/label references alongside the preserved TeX source.
                hintText = lbl.mathUnresolvedReference;
            } else if (entry.reason === 'mathSyntax' || element.getAttribute('data-math-failure') === 'syntax') {
                // WR-03: Provide localized syntax guidance and keep any raw MathJax diagnostic under disclosure.
                moduleNoticeTitle = lbl.mathSyntaxError;
                hintText = lbl.mathSyntaxGuidance;
                const rawDiag = element.getAttribute('data-math-diagnostic')
                    || element.querySelector('merror[data-mjx-error]')?.getAttribute('data-mjx-error')
                    || element.querySelector('[data-mml-node="merror"]')?.getAttribute('title')
                    || '';
                if (rawDiag.trim()) {
                    diagnosticDetails = rawDiag.trim();
                }
            } else if (entry.reason === 'mathOutput' || element.getAttribute('data-math-failure') === 'output') {
                // WR-03: Provide localized output-failure guidance explaining how to unblock export.
                moduleNoticeTitle = lbl.mathOutputError;
                hintText = lbl.mathOutputGuidance;
                const rawDiag = element.getAttribute('data-math-diagnostic') || '';
                if (rawDiag.trim()) {
                    diagnosticDetails = rawDiag.trim();
                }
            }
        } else if (entry.reason === 'moduleUnavailable') {
            // W30-14: Explain module-load failures (Mermaid init, Vega/Vega-Lite, GraphViz) with a
            // localized title and actionable next step alongside the Retry/Report controls while
            // leaving the raw source element intact for inspection and clean retry removal.
            if (entry.kind === 'mermaid') {
                moduleNoticeTitle = lbl.mermaidModuleUnavailable;
                hintText = lbl.diagramModuleUnavailableGuidance;
            } else if (entry.kind === 'vega') {
                moduleNoticeTitle = lbl.vegaModuleUnavailable;
                hintText = lbl.diagramModuleUnavailableGuidance;
            } else if (entry.kind === 'graphviz') {
                moduleNoticeTitle = lbl.graphvizModuleUnavailable;
                hintText = lbl.diagramModuleUnavailableGuidance;
            }
        }
        const existingHint = entry.controls.querySelector<HTMLElement>('.error-feedback-hint');
        if (hintText) {
            const hintEl = existingHint ?? document.createElement('span');
            if (!existingHint) {
                hintEl.className = 'error-feedback-hint';
                hintEl.setAttribute('role', 'note');
                entry.controls.insertBefore(hintEl, entry.controls.firstChild);
            }
            if (moduleNoticeTitle) {
                // R45 F-10: Update existing title, guidance, and technical-details nodes in place
                // so overlay rescans (e.g. opening/closing Help) never collapse an open `<details>`
                // disclosure or detach keyboard focus from its `<summary>`.
                let titleEl = hintEl.querySelector<HTMLElement>(':scope > .error-feedback-module-title');
                let guidanceEl = hintEl.querySelector<HTMLElement>(':scope > .error-feedback-module-guidance');
                let detailsEl = hintEl.querySelector<HTMLDetailsElement>(':scope > details.error-feedback-details');
                if (!hintEl.classList.contains('error-feedback-module-notice') || !titleEl || !guidanceEl) {
                    hintEl.classList.add('error-feedback-module-notice');
                    hintEl.textContent = '';
                    titleEl = document.createElement('strong');
                    titleEl.className = 'error-feedback-module-title';
                    guidanceEl = document.createElement('span');
                    guidanceEl.className = 'error-feedback-module-guidance';
                    hintEl.append(titleEl, ' ', guidanceEl);
                    detailsEl = null;
                }
                if (titleEl.textContent !== moduleNoticeTitle) {
                    titleEl.textContent = moduleNoticeTitle;
                }
                if (guidanceEl.textContent !== hintText) {
                    guidanceEl.textContent = hintText;
                }
                if (diagnosticDetails) {
                    if (!detailsEl) {
                        detailsEl = document.createElement('details');
                        detailsEl.className = 'error-feedback-details';
                        const summaryEl = document.createElement('summary');
                        summaryEl.textContent = lbl.technicalDetails;
                        const preEl = document.createElement('pre');
                        preEl.className = 'error-feedback-diagnostic';
                        preEl.textContent = diagnosticDetails;
                        detailsEl.append(summaryEl, preEl);
                        hintEl.append(' ', detailsEl);
                    } else {
                        let summaryEl = detailsEl.querySelector<HTMLElement>(':scope > summary');
                        if (!summaryEl) {
                            summaryEl = document.createElement('summary');
                            detailsEl.insertBefore(summaryEl, detailsEl.firstChild);
                        }
                        if (summaryEl.textContent !== lbl.technicalDetails) {
                            summaryEl.textContent = lbl.technicalDetails;
                        }
                        let preEl = detailsEl.querySelector<HTMLElement>(':scope > pre.error-feedback-diagnostic');
                        if (!preEl) {
                            preEl = document.createElement('pre');
                            preEl.className = 'error-feedback-diagnostic';
                            detailsEl.appendChild(preEl);
                        }
                        if (preEl.textContent !== diagnosticDetails) {
                            preEl.textContent = diagnosticDetails;
                        }
                    }
                } else if (detailsEl) {
                    detailsEl.remove();
                }
            } else {
                const wasModuleNotice = hintEl.classList.contains('error-feedback-module-notice');
                hintEl.classList.remove('error-feedback-module-notice');
                if (wasModuleNotice || hintEl.textContent !== hintText) {
                    hintEl.textContent = hintText;
                }
            }
        } else if (existingHint) {
            existingHint.remove();
        }
    }

    function syncRecoverButton(element: Element, entry: ControlEntry): void {
        const { title, mode } = resolveRecoveryDecision(element, entry.kind, entry.reason, entry.language);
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
                if (isRemoteImageLocalRetry(element, entry.kind) || isSearchLiteralRecovery(element, entry.kind, entry.reason)) {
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
        const reviewDisclosure = reviewDisclosureForCurrentContext(language);
        entry.inspectBtn.title = reviewDisclosure;
        entry.inspectBtn.setAttribute('aria-description', reviewDisclosure);
        entry.fallback.syncLanguage();
        syncMathHint(element, entry);
        syncRecoverButton(element, entry);
    }

    function removeEntry(element: Element): void {
        const entry = externalControls.get(element);
        if (!entry) return;
        const { controls, region } = entry;
        controls.remove();
        externalControls.delete(element);
        ownerByControls.delete(controls);
        attached.delete(element);
        claimedErrorElements.delete(element);
        if (region.isConnected && region.classList.contains('error-feedback-region') && isRendererOwned(region, 'ui-wrapper')) {
            if (!region.querySelector('.error-feedback-controls')) {
                dirtyRegionsBatch?.delete(region);
                region.replaceWith(...Array.from(region.childNodes));
            } else {
                scheduleRegionLayout(region);
            }
        }
    }

    function invalidateStaleControls(): void {
        withRegionBatch(() => {
            for (const [element, entry] of Array.from(externalControls.entries())) {
                if (!generation || entry.eventGeneration !== generation) {
                    removeEntry(element);
                }
            }
        });
    }

    function classifyElementReason(element: Element, kind: ErrorKind): string {
        const mathReasons: Record<string, string> = {
            syntax: 'mathSyntax',
            output: 'mathOutput',
            'unresolved-reference': 'mathReference',
            'input-limit': 'mathLimit',
            timeout: 'operationFailed',
        };
        const mathFailureAttr = element.getAttribute('data-math-failure') || '';
        const mathReason = kind === 'math' ? mathReasons[mathFailureAttr] : undefined;
        const isInvalidImageInput = kind === 'images' && (
            element.getAttribute('data-image-provenance') === 'embedded'
            || element.getAttribute('data-invalid-image-source') === 'true'
        );
        if (kind === 'math' && mathFailureAttr === 'timeout' && !element.classList.contains('module-load-error')) {
            return 'operationFailed';
        }
        return element.classList.contains('module-load-error')
            ? 'moduleUnavailable'
            : isInvalidImageInput
                ? 'invalidInput'
                : kind === 'images' || element.classList.contains('math-resource-unsupported')
                    ? 'resourceUnavailable'
                    : kind === 'search'
                        ? 'invalidInput'
                        : mathReason || 'operationFailed';
    }

    function hasActiveErrorAncestor(element: Element): boolean {
        let cur: Element | null = element.parentElement;
        while (cur && cur !== root) {
            if (cur.matches(combinedSelector) && !isElementHidden(cur, root) && (!requireOwned || isRendererOwned(cur, 'error-node'))) {
                return true;
            }
            cur = cur.parentElement;
        }
        return false;
    }

    const elementDecisionIDs = new WeakMap<Element, Map<string, { generation: string; id: string; shareIncident: boolean }>>();

    function processElement(element: Element, kind: ErrorKind): void {
        if (!generation || renderCommitPending || isElementHidden(element, root)) return;
        if (requireOwned && !isRendererOwned(element, 'error-node')) return;
        if (hasActiveErrorAncestor(element)) return;
        const reason = classifyElementReason(element, kind);
        const language = currentRendererLanguage();
        const { recoveryAction } = resolveRecoveryDecision(element, kind, reason, language);
        const existing = externalControls.get(element);
        // Re-evaluate failure classification AND exact native recovery action before reusing
        // controls so a <picture> candidate switch or multi-image <svg> promotion between remote
        // retry (`undefined`) and `chooseImageFolder` always keeps recorded and posted actions
        // identical while deduplicating equal decisions and prior decisions on revert (W13-05, WR-02, WR-05).
        const expectedAnchor = safeAnchorTarget(element, root);
        if (
            attached.get(element) === generation
            && existing
            && existing.controls.isConnected
            && existing.kind === kind
            && existing.reason === reason
            && existing.recoveryAction === recoveryAction
            && expectedAnchor.parentElement === existing.region
        ) {
            syncControlLanguage(element, existing);
            return;
        }
        if (!existing && claimedErrorElements.has(element)) return;
        if (existing) removeEntry(element);

        attached.set(element, generation);
        claimedErrorElements.add(element);
        const eventGeneration = generation;

        const explicitStart = element.getAttribute('data-feedback-line-start');
        const explicitEnd = element.getAttribute('data-feedback-line-end');
        const explicitAbsent = element.getAttribute('data-feedback-line-absent') === 'true';
        const sourceBlock = explicitAbsent ? null : element.closest('[data-source-line]');
        const first = Number(
            explicitStart
                ?? element.getAttribute('data-math-first')
                ?? sourceBlock?.getAttribute('data-source-line')
        );
        const last = Number(
            explicitEnd
                ?? element.getAttribute('data-math-last')
                ?? sourceBlock?.getAttribute('data-source-line-end')
                ?? (explicitStart ?? sourceBlock?.getAttribute('data-source-line'))
        );
        const sourceRange = explicitAbsent ? {} : validateFeedbackSourceRange(first, last);

        // Bound distinct incidents within native registry limits using a category overflow bucket
        // so the 101st failure remains actionable instead of silently becoming a dead button.
        // Positioned module failures each get their own ID within the limit so clicking the 2nd
        // failed Vega/Mermaid block opens its own source lines instead of the 1st block's (W5-12).
        const decisionKey = `${kind}:${reason}:${recoveryAction ?? ''}`;
        let perElementDecisions = elementDecisionIDs.get(element);
        if (!perElementDecisions) {
            perElementDecisions = new Map();
            elementDecisionIDs.set(element, perElementDecisions);
        }
        const rememberedDecision = perElementDecisions.get(decisionKey);
        let id: string;
        let isFirstAllocationForID: boolean;
        let shareIncident: boolean;
        if (rememberedDecision && rememberedDecision.generation === eventGeneration) {
            id = rememberedDecision.id;
            isFirstAllocationForID = false;
            shareIncident = rememberedDecision.shareIncident;
        } else {
            const allocated = allocateIncidentID(
                kind,
                reason,
                kind === 'math' || sourceRange.lineStart !== undefined,
                recoveryAction
            );
            id = allocated.id;
            isFirstAllocationForID = allocated.isFirstAllocationForID;
            shareIncident = allocated.shareIncident;
            perElementDecisions.set(decisionKey, { generation: eventGeneration, id, shareIncident });
        }

        // Shared incidents never attach a single block's line range so they cannot misattribute source.
        const effectiveRange = shareIncident ? {} : sourceRange;
        const recoveryPayload = recoveryAction ? { recoveryAction } : {};

        const controls = document.createElement('span');
        controls.className = 'error-feedback-controls';
        markRendererOwned(controls, 'ui-control');

        // Direct one-click feedback action enters GitHub Issues with safe diagnostics only without
        // requiring a compulsory local report editor (AGENTS.md / H6-18).
        const trigger = document.createElement('button');
        trigger.type = 'button';
        trigger.className = 'error-feedback-trigger';
        trigger.dataset.feedbackAction = 'report';
        const disclosureText = reportDisclosureForCurrentContext(language);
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
        const reviewDisclosure = reviewDisclosureForCurrentContext(language);
        inspectBtn.title = reviewDisclosure;
        inspectBtn.setAttribute('aria-description', reviewDisclosure);
        inspectBtn.textContent = REVIEW_LABELS[language] || REVIEW_LABELS.en;

        const post = (action: 'record' | 'report' | 'inspect' | 'recover'): void => {
            if (generation !== eventGeneration || renderCommitPending || !root.contains(element)) return;
            const bridge = window.webkit?.messageHandlers?.errorFeedback;
            if (!bridge) {
                if (action !== 'record') fallback.show(action);
                return;
            }
            // Retry initial 'record' registration on click if the earlier record post failed (W5-14).
            if (action !== 'record' && !deliveredRecordIDsInGeneration.has(id)) {
                try {
                    bridge.postMessage({ action: 'record', kind, generation: eventGeneration, id, reason, ...recoveryPayload, ...effectiveRange });
                    deliveredRecordIDsInGeneration.add(id);
                } catch {
                    fallback.show(action);
                    return;
                }
            }
            try {
                bridge.postMessage({ action, kind, generation: eventGeneration, id, reason, ...recoveryPayload, ...effectiveRange });
                if (action === 'record') {
                    deliveredRecordIDsInGeneration.add(id);
                } else if (fallback.isShown()) {
                    fallback.clear();
                }
            } catch {
                if (action !== 'record') fallback.show(action);
            }
        };

        const fallback = createFeedbackBridgeFallback(
            controls,
            trigger,
            () => ({ id, kind, reason, ...effectiveRange }),
            action => post(action)
        );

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
        // When a visible failure overrides a `visibility:hidden` ancestor via `visibility:visible`,
        // ensure its mounted recovery controls stay visibly reachable too (R43 F-03).
        if (hasVisibilityHiddenAncestor(anchorTarget, root)) {
            controls.style.visibility = 'visible';
        }
        const tagUpper = anchorTarget.tagName.toUpperCase();
        const inline = tagUpper === 'IMG' || tagUpper === 'SPAN' || tagUpper === 'A' || tagUpper === 'PICTURE' || tagUpper === 'SVG';
        let region: HTMLElement;
        if (anchorTarget.parentElement?.classList.contains('error-feedback-region') && isRendererOwned(anchorTarget.parentElement, 'ui-wrapper')) {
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
            recoveryAction,
            eventGeneration,
            language,
            fallback,
            post,
        };
        syncMathHint(element, entry);
        syncRecoverButton(element, entry);
        externalControls.set(element, entry);
        ownerByControls.set(controls, element);
        scheduleRegionLayout(region);
        if (isFirstAllocationForID || !deliveredRecordIDsInGeneration.has(id)) {
            post('record');
        }
    }

    function pruneResolved(): void {
        for (const [element, entry] of Array.from(externalControls.entries())) {
            if (!root.contains(element) || !isErrorStillActive(element, entry.kind, requireOwned, root)) {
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
        withRegionBatch(() => {
            pruneResolved();
            scanSubtree(root);
        });
    }

    function isOwnedSearchHighlightLeaf(node: Node): boolean {
        return node instanceof HTMLElement
            && node.classList.contains('search-highlight')
            && isRendererOwned(node, 'search-highlight')
            && node.childElementCount === 0;
    }

    function handleMutations(records: MutationRecord[]): void {
        const dirtyScopes = new Set<Element>();
        const ignoredShellNodes = resolveIgnoredShellNodes();
        let needsPrune = false;

        for (const record of records) {
            const targetEl = record.target instanceof Element ? record.target : record.target.parentElement;
            if (!targetEl) continue;
            // Ignore scroll-driven real shell chrome and renderer-owned control mutations without skipping authored ID lookalikes (W23-23).
            if (isIgnoredMutationTarget(targetEl, root, ignoredShellNodes)) continue;

            if (record.type === 'attributes') {
                // Skip class toggles on renderer-owned text-only search highlight leaves (W14-14).
                if (isOwnedSearchHighlightLeaf(targetEl)) continue;
                needsPrune = true;
                dirtyScopes.add(targetEl);
            } else if (record.type === 'childList') {
                if (record.removedNodes.length > 0) {
                    for (const rem of Array.from(record.removedNodes)) {
                        if (!isOwnedSearchHighlightLeaf(rem)) {
                            needsPrune = true;
                            break;
                        }
                    }
                }
                for (const node of Array.from(record.addedNodes)) {
                    if (!(node instanceof Element)) continue;
                    // Skip renderer-owned text-only search highlight leaves so dense Find results
                    // never trigger O(matches * selectors) DOM rescans (W14-14).
                    if (isOwnedSearchHighlightLeaf(node)) continue;
                    if (!isIgnoredMutationTarget(node, root, ignoredShellNodes)) {
                        dirtyScopes.add(node);
                    }
                }
            }
        }

        withRegionBatch(() => {
            if (needsPrune) pruneResolved();
            if (!dirtyScopes.size || !generation || renderCommitPending) return;

            // Coalesce overlapping dirty scopes: skip any scope whose ancestor is already queued (W14-14).
            for (const scope of dirtyScopes) {
                if (!scope.isConnected || !root.contains(scope)) continue;
                let coveredByAncestor = false;
                let parent = scope.parentElement;
                while (parent && parent !== root.parentElement) {
                    if (dirtyScopes.has(parent)) {
                        coveredByAncestor = true;
                        break;
                    }
                    parent = parent.parentElement;
                }
                if (!coveredByAncestor) {
                    scanSubtree(scope);
                }
            }
        });
    }

    const observer = new MutationObserver(handleMutations);
    observer.observe(root, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'data-choose-image-folder', 'data-image-provenance', 'data-math-limit-kind'] });
    const onOverlayChanged = () => fullScan();
    document.addEventListener('flux-overlay-changed', onOverlayChanged);
    activeScanners.add(fullScan);
    activeInvalidators.add(invalidateStaleControls);
    fullScan();

    return () => {
        observer.disconnect();
        document.removeEventListener('flux-overlay-changed', onOverlayChanged);
        activeScanners.delete(fullScan);
        activeInvalidators.delete(invalidateStaleControls);
        for (const el of externalControls.keys()) {
            claimedErrorElements.delete(el);
        }
        externalControls.clear();
        ownerByControls.clear();
    };
}
