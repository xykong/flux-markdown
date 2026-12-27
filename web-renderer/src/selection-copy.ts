import { clampRangeToRoot, selectedContent, CopyFormat } from './selection-content';
import { cancelNativeCopy, nativeCopy, nextCopyID } from './block-copy';
import { isAltOnly } from './keyboard-shortcuts';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';

const labels: Record<string, string[]> = {
    en: ['Copy as Plain Text', 'Copy as Markdown', 'Copied', 'Copy was not confirmed. Press Command-C to copy the selected text.', 'Retry', 'No plain text in selection', 'No Markdown in selection'],
    zh: ['复制为纯文本', '复制为 Markdown', '已复制', '复制未确认。按 Command-C 复制选中的文本。', '重试', '所选内容不含纯文本', '所选内容不含 Markdown'],
    de: ['Als Klartext kopieren', 'Als Markdown kopieren', 'Kopiert', 'Kopieren nicht bestätigt. Drücke Befehlstaste-C, um den ausgewählten Text zu kopieren.', 'Erneut versuchen', 'Kein Klartext in der Auswahl', 'Kein Markdown in der Auswahl'],
    fr: ['Copier en texte brut', 'Copier en Markdown', 'Copié', 'Copie non confirmée. Appuyez sur Commande-C pour copier le texte sélectionné.', 'Réessayer', 'Aucun texte brut dans la sélection', 'Aucun Markdown dans la sélection'],
    es: ['Copiar como texto sin formato', 'Copiar como Markdown', 'Copiado', 'Copia no confirmada. Pulsa Comando-C para copiar el texto seleccionado.', 'Reintentar', 'No hay texto sin formato en la selección', 'No hay Markdown en la selección'],
    ar: ['نسخ كنص عادي', 'نسخ بصيغة Markdown', 'تم النسخ', 'لم يتم تأكيد النسخ. اضغط على Command-C لنسخ النص المحدد.', 'إعادة المحاولة', 'لا يوجد نص عادي في التحديد', 'لا يوجد Markdown في التحديد'],
};
/** What a successful copy reports: line count and format, e.g. "Copied 3 lines as plain text". */
const copiedLabels: Record<string, (lines: number, markdown: boolean) => string> = {
    en: (n, md) => `Copied ${n} ${n === 1 ? 'line' : 'lines'} as ${md ? 'Markdown' : 'plain text'}`,
    zh: (n, md) => `已复制 ${n} 行${md ? ' Markdown' : '纯文本'}`,
    de: (n, md) => `${n} ${n === 1 ? 'Zeile' : 'Zeilen'} als ${md ? 'Markdown' : 'Klartext'} kopiert`,
    fr: (n, md) => `${n} ${n === 1 ? 'ligne copiée' : 'lignes copiées'} en ${md ? 'Markdown' : 'texte brut'}`,
    es: (n, md) => `${n} ${n === 1 ? 'línea copiada' : 'líneas copiadas'} como ${md ? 'Markdown' : 'texto sin formato'}`,
    ar: (n, md) => `تم نسخ ${n} ${n === 1 ? 'سطر' : 'أسطر'} ${md ? 'بصيغة Markdown' : 'كنص عادي'}`,
};
export function copiedMessage(language: string, text: string, format: CopyFormat): string {
    const lines = text.replace(/\n$/, '').split('\n').length;
    return (copiedLabels[language] || copiedLabels.en)(lines, format === 'markdown');
}
export interface SelectionCopyOptions { context?: string; selectionCopy?: boolean; format?: string; showCopyButtons?: boolean }
export function selectionCopyEnabled(options: SelectionCopyOptions): boolean {
    return options.context === 'quicklook' && options.selectionCopy === true && (!options.format || options.format === 'markdown');
}
export function installSelectionCopy(root: HTMLElement, generation: string, options: SelectionCopyOptions): () => void {
    if (!selectionCopyEnabled(options)) return () => {};
    const language = currentRendererLanguage();
    const strings = labels[language] || labels.en;
    let feedbackTimer: ReturnType<typeof setTimeout> | undefined;
    const tools = document.createElement('div'); tools.className = 'selection-copy-tools'; tools.hidden = true;
    markRendererOwned(tools, 'ui-control');
    tools.setAttribute('role', 'group'); tools.setAttribute('aria-label', strings[0]);
    const status = document.createElement('span'); status.setAttribute('role', 'status');
    let snapshot: Range | null = null, busy = false, disposed = false, dragging = false, revision = 0;
    let activePointerId: number | null = null;
    let activeFeedback: { kind: 'success' | 'error'; revision: number; range: Range } | null = null;
    let pendingID: string | undefined;
    let suppressPopup = false;
    let suppressedSelection: Range | null = null;
    let frame = 0;
    /** Where the pointer let go of the current selection, in document coordinates. */
    let pointerEnd: { pageX: number; pageY: number } | null = null;
    const listeners: Array<() => void> = [];
    function listen(target: EventTarget, type: string, handler: EventListener): void {
        target.addEventListener(type, handler); listeners.push(() => target.removeEventListener(type, handler));
    }
    function isModalOverlayOpen(): boolean {
        if (typeof window.isSearchBlockedByOverlay === 'function' && window.isSearchBlockedByOverlay()) {
            return true;
        }
        return !!document.querySelector('body > div#help-overlay[role="dialog"].help-overlay-visible, body > section#diagram-focus[role="dialog"]');
    }
    function editable(node: Node | null): boolean {
        let cur: Element | null = node instanceof Element ? node : node?.parentElement ?? null;
        while (cur) {
            if (cur.matches('button,input,textarea,select,[contenteditable="true"]')) return true;
            if (isRendererOwned(cur, 'ui-control') || isRendererOwned(cur, 'blockquote-placeholder')) return true;
            cur = cur.parentElement;
        }
        return false;
    }
    function capture(): Range | null {
        const selection = window.getSelection();
        if (!selection?.rangeCount || selection.isCollapsed || (editable(document.activeElement) && !tools.contains(document.activeElement)) || editable(selection.anchorNode) || editable(selection.focusNode)) return null;
        const clamped = clampRangeToRoot(root, selection.getRangeAt(0));
        if (!clamped) return null;
        if (!clamped.toString().length && !clamped.cloneContents().querySelector('img, svg, hr')) return null;
        return clamped;
    }
    function position(): void {
        if (!snapshot || tools.hidden) return;
        const width = tools.offsetWidth, height = tools.offsetHeight;
        // A selection made with the pointer gets its toolbar next to where the pointer
        // let go; it keeps that place in the document while scrolling.
        if (pointerEnd) {
            const x = pointerEnd.pageX - scrollX, y = pointerEnd.pageY - scrollY;
            tools.toggleAttribute('data-offscreen', y < 0 || y > innerHeight);
            if (tools.hasAttribute('data-offscreen')) return;
            tools.style.left = `${Math.max(8, Math.min(x + 8, innerWidth - width - 8))}px`;
            tools.style.top = `${Math.max(8, y + 14 + height + 8 < innerHeight ? y + 14 : y - height - 10)}px`;
            return;
        }
        const rects = Array.from(snapshot.getClientRects());
        const rect = rects.reverse().find(r => r.bottom > 0 && r.top < innerHeight && r.right > 0 && r.left < innerWidth);
        tools.toggleAttribute('data-offscreen', !rect);
        if (!rect) return;
        tools.style.left = `${Math.max(8, Math.min(rect.left, innerWidth - width - 8))}px`;
        tools.style.top = `${Math.max(8, rect.bottom + height + 8 < innerHeight ? rect.bottom + 6 : rect.top - height - 6)}px`;
    }
    function syncFormatAvailability(): void {
        if (busy) {
            plainButton.disabled = true;
            markdownButton.disabled = true;
            return;
        }
        if (!snapshot) {
            plainButton.disabled = false;
            markdownButton.disabled = false;
            plainButton.title = strings[0];
            plainButton.setAttribute('aria-label', strings[0]);
            markdownButton.title = strings[1];
            markdownButton.setAttribute('aria-label', strings[1]);
            return;
        }
        const hasPlain = Boolean(selectedContent(root, snapshot, 'plain'));
        const hasMarkdown = Boolean(selectedContent(root, snapshot, 'markdown'));
        plainButton.disabled = !hasPlain;
        plainButton.title = hasPlain ? strings[0] : strings[5];
        plainButton.setAttribute('aria-label', hasPlain ? strings[0] : `${strings[0]} — ${strings[5]}`);
        markdownButton.disabled = !hasMarkdown;
        markdownButton.title = hasMarkdown ? strings[1] : strings[6];
        markdownButton.setAttribute('aria-label', hasMarkdown ? strings[1] : `${strings[1]} — ${strings[6]}`);
    }
    function update(): void {
        frame = 0;
        if (disposed || dragging || tools.contains(document.activeElement)) return;
        if (isModalOverlayOpen()) { tools.hidden = true; return; }
        if (suppressPopup) { tools.hidden = true; return; }
        const previous = snapshot;
        snapshot = capture();
        if (previous && (!snapshot || !sameRange(snapshot, previous))) ++revision;
        // Keep active success OR failure feedback controls visible through same-range updates
        // until retry, dismissal, or an actual selection change (W14-09).
        const keepingFeedback = Boolean(
            activeFeedback && snapshot && activeFeedback.revision === revision && sameRange(snapshot, activeFeedback.range)
        );
        const shouldShowToolbar = Boolean(snapshot && (keepingFeedback || options.showCopyButtons === true));
        // WR-09: Only compute plain/markdown availability eagerly when the floating copy toolbar
        // is actually shown (or retaining active feedback), avoiding quadratic selection work when hidden.
        if (shouldShowToolbar) {
            syncFormatAvailability();
        }
        if (keepingFeedback) {
            tools.hidden = false;
            position();
            return;
        }
        clearFeedback();
        tools.hidden = !shouldShowToolbar;
        position();
    }
    function sameRange(a: Range, b: Range): boolean {
        return a.startContainer === b.startContainer && a.startOffset === b.startOffset && a.endContainer === b.endContainer && a.endOffset === b.endOffset;
    }
    function clearFeedback(): void {
        if (feedbackTimer) { clearTimeout(feedbackTimer); feedbackTimer = undefined; }
        activeFeedback = null;
        status.replaceChildren();
        if (!busy) delete tools.dataset.copyState;
        plainButton.textContent = '⧉'; markdownButton.textContent = 'MD';
    }
    function schedule(): void { if (!frame) frame = requestAnimationFrame(update); }
    async function copy(format: CopyFormat): Promise<void> {
        if (disposed || busy || !snapshot) return;
        const text = selectedContent(root, snapshot, format);
        if (!text) {
            // Announce empty format explicitly (e.g. empty-alt image or `<hr>` copied as plain text)
            // without sending a native clipboard write that could mislead the user (W24-19).
            clearFeedback();
            syncFormatAvailability();
            tools.hidden = false;
            status.textContent = format === 'plain' ? strings[5] : strings[6];
            activeFeedback = { kind: 'error', revision, range: snapshot };
            feedbackTimer = setTimeout(() => {
                clearFeedback();
                if (options.showCopyButtons !== true) tools.hidden = true;
                position();
            }, 2000);
            position();
            return;
        }
        const copied = snapshot;
        const startedAt = revision;
        clearFeedback();
        const button = format === 'markdown' ? markdownButton : plainButton;
        const oversized = new TextEncoder().encode(text).length > 4 * 1024 * 1024;
        busy = true; tools.dataset.copyState = 'pending'; plainButton.disabled = markdownButton.disabled = true;
        pendingID = oversized ? undefined : nextCopyID();
        const success = pendingID !== undefined && await nativeCopy({ id: pendingID, generation, text }, 'selectionCopy');
        pendingID = undefined;
        busy = false; syncFormatAvailability();
        if (disposed) return;
        delete tools.dataset.copyState;
        const current = capture();
        if (revision !== startedAt || !current || !sameRange(copied, current)) return;
        tools.hidden = false;
        tools.dataset.copyState = success ? 'success' : 'error';
        activeFeedback = { kind: success ? 'success' : 'error', revision: startedAt, range: copied };
        if (success) {
            button.textContent = '✓';
            status.textContent = copiedMessage(language, text, format);
            feedbackTimer = setTimeout(() => {
                clearFeedback();
                if (options.showCopyButtons !== true) tools.hidden = true;
                position();
            }, 2000);
        } else {
            const failure = document.createElement('span');
            failure.className = 'block-copy-error';
            markRendererOwned(failure, 'error-node');
            if (oversized) {
                failure.setAttribute('data-copy-oversized', 'true');
                failure.textContent = rendererLabels().selectionCopyExceedsLimit;
            } else {
                failure.textContent = strings[3];
                const retry = document.createElement('button');
                retry.type = 'button'; retry.textContent = strings[4];
                retry.addEventListener('click', event => { if (event.isTrusted) void copy(format); });
                failure.append(retry);
            }
            status.append(failure);
        }
        position();
    }
    // Clicks only: some Quick Look hosts never pass a right-click to the preview.
    function copyButton(text: string, label: string, format: CopyFormat): HTMLButtonElement {
        const button = document.createElement('button'); button.type = 'button'; button.textContent = text;
        button.setAttribute('aria-label', label); button.title = label;
        button.addEventListener('pointerdown', event => event.preventDefault());
        button.addEventListener('click', event => { if (event.isTrusted) void copy(format); });
        return button;
    }
    const plainButton = copyButton('⧉', strings[0], 'plain');
    const markdownButton = copyButton('MD', strings[1], 'markdown');
    tools.append(plainButton, markdownButton, status); root.append(tools);
    // The native "Copy as Markdown" menu item copies through here, with the same report.
    const nativeAction = (format: CopyFormat = 'markdown'): void => {
        if (format !== 'plain' && format !== 'markdown') return;
        snapshot = capture();
        if (snapshot) void copy(format);
    };
    window.copyQuickLookSelection = nativeAction;
    function selectionChanged(event: Event): void {
        if (isModalOverlayOpen()) {
            tools.hidden = true;
            return;
        }
        if (event.type === 'focusin' && editable(document.activeElement) && !tools.contains(document.activeElement)) {
            dismissPopup();
        }
        if (event.type === 'selectionchange' && !editable(document.activeElement)) {
            const current = capture();
            const same = current && suppressedSelection && sameRange(current, suppressedSelection);
            if (!same) suppressPopup = false;
        }
        schedule();
    }
    listen(document, 'selectionchange', selectionChanged);
    listen(document, 'focusin', selectionChanged);
    listen(document, 'pointerdown', event => {
        if (tools.contains(event.target as Node)) return;
        if (editable(event.target as Node)) {
            // A block copy button copies its block, not the selection; drop the
            // selection so its highlight does not suggest it was copied too.
            if ((event.target as Element | null)?.closest?.('.block-copy-tools')) window.getSelection()?.removeAllRanges();
            // Existing block buttons own this gesture. Do not revive a popup
            // from an earlier selection while focus/disabled state changes.
            suppressedSelection = capture(); suppressPopup = true; snapshot = null;
            ++revision; dragging = false; activePointerId = null; tools.hidden = true;
            return;
        }
        suppressPopup = false;
        // A right-click opens the context menu on the current selection; it starts no new one.
        if ((event as PointerEvent).button !== 0) return;
        const downPointer = event as PointerEvent;
        ++revision; dragging = true; activePointerId = typeof downPointer.pointerId === 'number' ? downPointer.pointerId : null; tools.hidden = true; clearFeedback();
    });
    listen(window, 'pointerup', event => {
        const pointer = event as PointerEvent;
        // Ignore secondary-button releases or pointerup events outside an active primary drag so
        // right-clicking never relocates the selection toolbar (W21-17).
        if (!dragging) {
            return;
        }
        if (typeof pointer.button === 'number' && pointer.button !== 0) {
            return;
        }
        if (activePointerId !== null && typeof pointer.pointerId === 'number' && pointer.pointerId !== activePointerId) {
            return;
        }
        const insideTools = pointer.target instanceof Node && tools.contains(pointer.target);
        if (!insideTools) {
            const { clientX, clientY } = pointer;
            const inside = clientX >= 0 && clientX < innerWidth && clientY >= 0 && clientY < innerHeight;
            pointerEnd = inside ? { pageX: clientX + scrollX, pageY: clientY + scrollY } : null;
        }
        dragging = false; activePointerId = null; schedule();
    });
    function cancelDrag(): void {
        if (!dragging) return;
        pointerEnd = null;
        dragging = false; activePointerId = null; schedule();
    }
    listen(window, 'pointercancel', cancelDrag);
    listen(window, 'blur', cancelDrag);
    // A selection changed from the keyboard is placed by its text again.
    listen(document, 'keyup', event => { if ((event as KeyboardEvent).shiftKey) { pointerEnd = null; schedule(); } });
    function dismissPopup(): void {
        ++revision;
        suppressedSelection = snapshot;
        suppressPopup = true;
        clearFeedback();
        tools.hidden = true;
    }
    listen(document, 'flux-overlay-changed', () => {
        if (isModalOverlayOpen()) {
            tools.hidden = true;
            return;
        }
        snapshot = capture();
        schedule();
    });
    listen(document, 'keydown', event => {
        const key = event as KeyboardEvent;
        // Ignore IME composition keys and already-handled shortcuts so Quick Look Find never loses focus (W8-13).
        if (key.defaultPrevented || key.isComposing || key.keyCode === 229) return;
        if (key.key === 'Escape') {
            const active = document.activeElement as HTMLElement | null;
            if (!tools.contains(active) && (editable(active) || editable(key.target as Node | null))) return;
            if (tools.hidden && pendingID === undefined) return;
            const focusedInsideTools = !!active && tools.contains(active);
            dismissPopup();
            if (focusedInsideTools) active?.blur();
            return;
        }
        if (
            tools.contains(key.target as Node)
            && !key.shiftKey && !key.ctrlKey && !key.metaKey && !key.altKey
            && ['ArrowLeft','ArrowRight','Home','End'].includes(key.key)
        ) {
            // W31-12: Apply roving-focus shortcuts strictly when focus is already on an actual
            // toolbar button (never intercept inputs/textareas such as manual report fallback fields).
            const active = document.activeElement;
            const buttons = Array.from(tools.querySelectorAll<HTMLButtonElement>('button:not([disabled])'));
            const current = active instanceof HTMLButtonElement ? buttons.indexOf(active) : -1;
            if (current >= 0 && buttons.length > 0) {
                const next = key.key === 'Home' ? 0 : key.key === 'End' ? buttons.length - 1 : (current + (key.key === 'ArrowLeft' ? buttons.length - 1 : 1)) % buttons.length;
                buttons[next]?.focus();
                key.preventDefault();
            }
        }
        // Match Option+C by physical `code` when present so macOS Option-modified characters
        // (e.g. `key: 'ç', code: 'KeyC'`) still focus the copy toolbar (W26-12), while refusing
        // to steal keyboard focus behind an open modal dialog such as Help or Diagram Focus (W33-09).
        const isOptionC = key.code ? key.code === 'KeyC' : key.key.toLowerCase() === 'c';
        if (isAltOnly(key) && isOptionC && !isModalOverlayOpen() && !editable(document.activeElement)) {
            const target = snapshot ?? capture();
            if (target) {
                snapshot = target;
                syncFormatAvailability();
                tools.hidden = false; position();
                (tools.querySelector<HTMLButtonElement>('button:not([disabled])') ?? tools.querySelector('button'))?.focus();
                key.preventDefault();
            }
        }
    });
    const resizeObserver = typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(position);
    resizeObserver?.observe(tools);
    listen(window, 'resize', () => position()); listen(document, 'scroll', () => position());
    return () => {
        disposed = true;
        if (pendingID !== undefined) cancelNativeCopy(pendingID);
        clearFeedback();
        cancelAnimationFrame(frame);
        resizeObserver?.disconnect();
        for (const remove of listeners) remove();
        tools.remove(); snapshot = null;
        if (window.copyQuickLookSelection === nativeAction) delete window.copyQuickLookSelection;
    };
}
