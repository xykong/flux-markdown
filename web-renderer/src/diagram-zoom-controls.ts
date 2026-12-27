import { showZoomFeedback, workflowButton, workflowLabels } from './reading-workflow-ui';
import { markRendererOwned } from './renderer-owned';
import { currentRendererLanguage } from './renderer-strings';

const labels: Record<string, [string, string, string, string, string, string, string]> = {
    en: ['Zoom out diagram', 'Reset diagram zoom', 'Zoom in diagram', 'Export is unavailable for external SVG images', 'Export is unavailable while this diagram contains a formula error', 'Export is unavailable for diagrams with linked images. Use Export HTML or PDF instead.', 'Export is unavailable because this SVG does not declare dimensions'],
    zh: ['缩小图表', '还原图表缩放', '放大图表', '外部 SVG 图片暂不支持直接复制或保存', '图表包含公式错误，暂不支持导出', '包含外部链接图片的图表暂不支持单独导出，请改用导出 HTML 或 PDF', '此 SVG 未声明尺寸，暂不支持直接导出'],
    de: ['Diagramm verkleinern', 'Diagrammzoom zurücksetzen', 'Diagramm vergrößern', 'Export ist für externe SVG-Bilder nicht verfügbar', 'Export ist nicht verfügbar, solange dieses Diagramm einen Formelfehler enthält', 'Export ist für Diagramme mit verknüpften Bildern nicht verfügbar. Verwende stattdessen HTML- oder PDF-Export.', 'Export ist nicht verfügbar, da dieses SVG keine Abmessungen angibt'],
    fr: ['Réduire le diagramme', 'Réinitialiser le zoom du diagramme', 'Agrandir le diagramme', 'L’exportation n’est pas disponible pour les images SVG externes', 'L’exportation n’est pas disponible tant que ce diagramme contient une erreur de formule', 'L’exportation n’est pas disponible pour les diagrammes contenant des images liées. Utilisez plutôt l’exportation HTML ou PDF.', 'L’exportation n’est pas disponible car ce SVG n’indique pas de dimensions'],
    es: ['Alejar diagrama', 'Restablecer zoom del diagrama', 'Acercar diagrama', 'La exportación no está disponible para imágenes SVG externas', 'La exportación no está disponible mientras este diagrama contenga un error de fórmula', 'La exportación no está disponible para diagramas con imágenes enlazadas. Usa Exportar HTML o PDF.', 'La exportación no está disponible porque este SVG no declara dimensiones'],
    ar: ['تصغير المخطط', 'إعادة تعيين تكبير المخطط', 'تكبير المخطط', 'التصدير غير متاح لصور SVG الخارجية', 'التصدير غير متاح ما دام هذا المخطط يحتوي على خطأ في الصيغة', 'التصدير غير متاح للمخططات التي تحتوي على صور مرتبطة. استخدم تصدير HTML أو PDF بدلًا من ذلك.', 'التصدير غير متاح لأن ملف SVG هذا لا يحدد أبعاده'],
};

export type DiagramExportUnavailableReason = 'external-svg' | 'formula-error' | 'linked-image' | 'unknown-dimensions';

let explicitDiagramZoomListener: (() => void) | undefined;
/** Registers a callback invoked before explicit diagram zoom button clicks (cancels queued pinches, W21-16). */
export function setExplicitDiagramZoomListener(listener: (() => void) | undefined): void {
    explicitDiagramZoomListener = listener;
}

/** Shared interaction, bounds and labels for rendered and referenced diagrams. */
export function createDiagramZoomControls(className: string, changed: () => void) {
    const strings = labels[currentRendererLanguage()] || labels.en;
    const element = document.createElement('span'); element.className = `diagram-tools ${className}`;
    element.setAttribute('data-flux-ui-control', 'true');
    markRendererOwned(element, 'ui-control');
    let factor = 1, ready = true, exportAvailable = true, unavailableReason: DiagramExportUnavailableReason = 'external-svg', disposed = false;
    const minimum = Math.pow(1.25, -8), maximum = Math.pow(1.25, 8);
    const buttons = strings.slice(0, 3).map((label, index) => {
        const button = document.createElement('button'); button.type = 'button';
        button.title = label; button.setAttribute('aria-label', label);
        button.dataset.diagramZoom = ['out', 'reset', 'in'][index];
        button.textContent = ['−', '100%', '+'][index]; element.append(button); return button;
    });
    const exportButtons: HTMLButtonElement[] = [];
    let focusButton: HTMLButtonElement | null = null;
    const currentMinimum = () => element.closest('body > section#diagram-focus[role="dialog"]') ? 0.001 : minimum;
    function updateExportButtons(): void {
        const unavailableHint = unavailableReason === 'formula-error'
            ? strings[4]
            : unavailableReason === 'linked-image'
                ? strings[5]
                : unavailableReason === 'unknown-dimensions'
                    ? strings[6]
                    : strings[3];
        for (const button of exportButtons) {
            button.disabled = !exportAvailable;
            if (!exportAvailable) {
                button.title = unavailableHint;
                button.setAttribute('aria-description', unavailableHint);
            } else {
                button.removeAttribute('title');
                button.removeAttribute('aria-description');
            }
        }
    }
    function update(): void {
        buttons[0].disabled = !ready || factor <= currentMinimum() + 1e-8;
        buttons[1].disabled = !ready;
        buttons[2].disabled = !ready || factor >= maximum - 1e-8;
        buttons[1].textContent = `${Math.round(factor * 100)}%`;
        if (focusButton) focusButton.disabled = !ready;
        updateExportButtons();
    }
    function setFactor(value: number): void {
        if (!Number.isFinite(value) || !ready || disposed) return;
        factor = Math.max(currentMinimum(), Math.min(maximum, value));
        update(); changed(); showZoomFeedback(factor, 'diagram');
    }
    const handlers = buttons.map((_button, index) => (event: MouseEvent) => {
        event.preventDefault(); event.stopPropagation();
        if (disposed || !ready) return;
        explicitDiagramZoomListener?.();
        setFactor(index === 1 ? 1 : factor * (index === 0 ? 1 / 1.25 : 1.25));
    });
    buttons.forEach((button, index) => button.addEventListener('click', handlers[index]));
    return {
        element,
        get factor(): number { return factor; },
        get ready(): boolean { return ready; },
        setFactor,
        setReady(value: boolean): void { ready = value; update(); },
        registerFocusButton(button: HTMLButtonElement): void {
            focusButton = button;
            button.disabled = !ready;
        },
        setExportAvailable(value: boolean, reason: DiagramExportUnavailableReason = 'external-svg'): void {
            exportAvailable = value;
            if (!value) unavailableReason = reason;
            updateExportButtons();
        },
        registerExportButton(button: HTMLButtonElement): void {
            if (!exportButtons.includes(button)) exportButtons.push(button);
            updateExportButtons();
        },
        unregisterExportButton(button: HTMLButtonElement): void {
            const idx = exportButtons.indexOf(button);
            if (idx >= 0) exportButtons.splice(idx, 1);
        },
        dispose(): void {
            disposed = true;
            buttons.forEach((button, index) => button.removeEventListener('click', handlers[index]));
            element.remove();
        },
    };
}

export type DiagramZoomControls = Omit<ReturnType<typeof createDiagramZoomControls>, 'ready' | 'registerFocusButton'> & {
    readonly ready?: boolean;
    registerFocusButton?: (button: HTMLButtonElement) => void;
};
const diagramControls = new WeakMap<Element, DiagramZoomControls>();
export function registerDiagramZoom(host: Element, controls: DiagramZoomControls): void {
    diagramControls.set(host, controls);
    const s = workflowLabels();
    const focus = workflowButton('⛶', () => {
        if (focus.disabled) return;
        window.dispatchEvent(new CustomEvent('focusDiagram', { detail: { host } }));
    });
    focus.title = s.focus; focus.setAttribute('aria-label', s.focus); focus.dataset.diagramAction = 'focus';
    controls.registerFocusButton?.(focus);
    const menu = document.createElement('details'); menu.className = 'diagram-export-menu';
    const summary = document.createElement('summary'); summary.textContent = '⋯'; summary.setAttribute('aria-label', s.copy + ' / ' + s.png + ' / ' + s.svg);
    const options = document.createElement('div'); options.className = 'diagram-export-options'; menu.append(summary, options);
    for (const [action, label] of [['copy', s.copy], ['png', s.png], ['svg', s.svg]]) {
        const button = workflowButton(label, () => {
            if (button.disabled) return;
            menu.open = false;
            window.dispatchEvent(new CustomEvent('diagramAction', { detail: { host, action } }));
        });
        button.dataset.diagramAction = action;
        controls.registerExportButton(button);
        options.append(button);
    }
    controls.element.append(focus, menu);
}
export function diagramForHost(host: Element | null) {
    const controls = host && diagramControls.get(host);
    const drawing = host?.querySelector('svg, img');
    const viewport = host?.closest<HTMLElement>('.focus-stage') || host?.querySelector<HTMLElement>('.mermaid-viewport, .svg-image-viewport');
    return controls && drawing && viewport ? { host, controls, drawing, viewport } : undefined;
}
export function diagramZoomAt(point: { x: number; y: number }) {
    return diagramForHost(document.elementFromPoint(point.x, point.y)?.closest('.mermaid,.svg-image-diagram') || null);
}
