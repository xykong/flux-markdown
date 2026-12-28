import { workflowLabels } from './reading-workflow-ui';
import { currentRendererLanguage, type SupportedLanguage } from './renderer-strings';
import { isPlainTab } from './keyboard-shortcuts';
import { closeDiagramFocus, isDiagramFocusOpen } from './diagram-focus';
import { subscribePassiveWheel } from './follow-file';
import { escapeHtml } from './frontmatter';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
const FIRST_RUN_KEY = 'fluxmd-help-shown-v1';
const CMD_HOLD_DELAY_MS = 2000;
const CMD_HOLD_ENABLED_KEY = 'fluxmd-cmd-hold-enabled';

type Lang = SupportedLanguage;

interface I18n {
    title: string;
    contextBadgeQL: string;
    contextBadgeApp: string;
    badgeApp: string;
    qlBannerText: string;
    footerQL: string;
    footerApp: string;
    toastText: string;
    closeLabel: string;
    cmdHoldCheckboxLabel: string;
    starLabel: string;
    starHint: string;
    groups: {
        searchNav: { title: string; items: string[] };
        zoom: { title: string; items: string[] };
        view: { title: string; items: string[] };
        export: { title: string; items: string[] };
        settings: { title: string; items: string[] };
    };
}

const STRINGS: Record<Lang, I18n> = {
    zh: {
        starLabel: "在 GitHub 点个 Star",
        starHint: "打开 GitHub，点击 Star 支持 FluxMarkdown。",
        title: '⌨️ FluxMarkdown 功能指南',
        contextBadgeQL: 'QuickLook 预览',
        contextBadgeApp: 'FluxMarkdown App',
        badgeApp: 'App',
        qlBannerText: 'QuickLook 宿主可能会拦截部分键盘事件。当预览收到快捷键时，缩放、视图切换和查找均可直接使用；<strong>Cmd+滚轮</strong>、<strong>捏合手势</strong>及右上角工具栏按钮始终可用，也可双击文件用 App 打开完整功能。',
        footerQL: '点击遮罩或右上角 <kbd>✕</kbd> 关闭',
        footerApp: '按 <kbd>?</kbd> 或 <kbd>Esc</kbd> 关闭 · 按住 <kbd>⌘</kbd> 2秒再次打开',
        toastText: '💡 按 <kbd>?</kbd> 或点击右上角 <strong>?</strong> 查看所有功能快捷键',
        closeLabel: '关闭',
        cmdHoldCheckboxLabel: '按住 ⌘ 2 秒自动打开此面板',
        groups: {
            searchNav: {
                title: '搜索与导航',
                items: ['打开搜索', '下一个匹配', '上一个匹配', '关闭搜索', '目录按钮（顶部工具栏）'],
            },
            zoom: {
                title: '缩放',
                items: ['放大', '缩小', '重置缩放', '滚动缩放', '触控板缩放'],
            },
            view: {
                title: '视图',
                items: ['切换渲染 / 源码视图', '右上角 </> 按钮切换源码视图', '右上角 ☀/🌙 切换主题'],
            },
            export: {
                title: '导出',
                items: ['导出为 HTML', '导出为 PDF'],
            },
            settings: {
                title: '设置',
                items: ['打开偏好设置', '检查更新', '右上角 ? 按钮显示此帮助', '显示此帮助面板'],
            },
        },
    },
    en: {
        starLabel: "Star on GitHub",
        starHint: "Open GitHub and click Star to support FluxMarkdown.",
        title: '⌨️ FluxMarkdown Feature Guide',
        contextBadgeQL: 'QuickLook Preview',
        contextBadgeApp: 'FluxMarkdown App',
        badgeApp: 'App',
        qlBannerText: 'QuickLook hosts may intercept some keyboard events. Supported zoom, view-toggle, and Find shortcuts work when delivered; <strong>Cmd+scroll</strong>, <strong>pinch gesture</strong>, and toolbar buttons remain available, or double-click to open in App for full features.',
        footerQL: 'Click backdrop or <kbd>✕</kbd> to close',
        footerApp: 'Press <kbd>?</kbd> or <kbd>Esc</kbd> to close · Hold <kbd>⌘</kbd> 2s to reopen',
        toastText: '💡 Press <kbd>?</kbd> or click <strong>?</strong> in the toolbar to view all shortcuts',
        closeLabel: 'Close',
        cmdHoldCheckboxLabel: 'Auto-open this panel by holding ⌘ for 2s',
        groups: {
            searchNav: {
                title: 'Search & Navigation',
                items: ['Open search', 'Next match', 'Previous match', 'Close search', 'Contents button (top toolbar)'],
            },
            zoom: {
                title: 'Zoom',
                items: ['Zoom in', 'Zoom out', 'Reset zoom', 'Scroll zoom', 'Pinch to zoom'],
            },
            view: {
                title: 'View',
                items: ['Toggle preview / source', 'Source button (top-right </>)', 'Theme toggle (☀/🌙 top-right)'],
            },
            export: {
                title: 'Export',
                items: ['Export as HTML', 'Export as PDF'],
            },
            settings: {
                title: 'Settings',
                items: ['Open preferences', 'Check for updates', 'Help button (? top-right)', 'Show this help panel'],
            },
        },
    },
    de: {
        starLabel: "Stern auf GitHub geben",
        starHint: "GitHub öffnen und FluxMarkdown mit einem Stern unterstützen.",
        title: '⌨️ FluxMarkdown Funktionsübersicht',
        contextBadgeQL: 'QuickLook-Vorschau',
        contextBadgeApp: 'FluxMarkdown-App',
        badgeApp: 'App',
        qlBannerText: 'QuickLook-Hosts können einige Tastaturkürzel abfangen. Unterstützte Zoom-, Ansichts- und Suchkürzel funktionieren, sobald sie ankommen; <strong>Cmd+Scrollen</strong>, <strong>Pinch-Geste</strong> und die Symbolleisten-Buttons bleiben verfügbar, oder öffne die Datei per Doppelklick in der App.',
        footerQL: 'Klick auf den Hintergrund oder <kbd>✕</kbd>, um zu schließen',
        footerApp: '<kbd>?</kbd> oder <kbd>Esc</kbd> zum Schließen · <kbd>⌘</kbd> 2 Sek. halten zum erneuten Öffnen',
        toastText: '💡 Drücke <kbd>?</kbd> oder klicke auf <strong>?</strong> in der Symbolleiste, um alle Shortcuts zu sehen',
        closeLabel: 'Schließen',
        cmdHoldCheckboxLabel: 'Dieses Panel automatisch öffnen, wenn ⌘ 2 Sek. gehalten wird',
        groups: {
            searchNav: {
                title: 'Suche & Navigation',
                items: ['Suche öffnen', 'Nächster Treffer', 'Vorheriger Treffer', 'Suche schließen', 'Inhaltsverzeichnis-Button (obere Symbolleiste)'],
            },
            zoom: {
                title: 'Zoom',
                items: ['Vergrößern', 'Verkleinern', 'Zoom zurücksetzen', 'Scroll-Zoom', 'Pinch-to-Zoom'],
            },
            view: {
                title: 'Ansicht',
                items: ['Vorschau / Quelltext umschalten', 'Quelltext-Button (oben rechts </>)', 'Theme umschalten (☀/🌙 oben rechts)'],
            },
            export: {
                title: 'Exportieren',
                items: ['Als HTML exportieren', 'Als PDF exportieren'],
            },
            settings: {
                title: 'Einstellungen',
                items: ['Einstellungen öffnen', 'Nach Updates suchen', 'Hilfe-Button (? oben rechts)', 'Dieses Hilfe-Panel anzeigen'],
            },
        },
    },
    fr: {
        starLabel: "Soutenir sur GitHub",
        starHint: "Ouvrez GitHub et cliquez sur Star pour soutenir FluxMarkdown.",
        title: '⌨️ Guide des fonctionnalités de FluxMarkdown',
        contextBadgeQL: 'Aperçu Coup d’œil',
        contextBadgeApp: 'FluxMarkdown App',
        badgeApp: 'App',
        qlBannerText: 'L’hôte Coup d’œil peut intercepter certains raccourcis clavier. Les raccourcis pris en charge de zoom, de vue et de recherche fonctionnent lorsqu’ils sont transmis ; <strong>Cmd+défilement</strong>, le <strong>pincement</strong> et la barre d’outils restent disponibles, ou double-cliquez pour ouvrir dans l’app.',
        footerQL: 'Cliquer sur le fond ou <kbd>✕</kbd> pour fermer',
        footerApp: '<kbd>?</kbd> ou <kbd>Esc</kbd> pour fermer · Maintenir <kbd>⌘</kbd> 2 s pour rouvrir',
        toastText: '💡 Appuyez sur <kbd>?</kbd> ou cliquez sur <strong>?</strong> dans la barre d’outils pour voir tous les raccourcis',
        closeLabel: 'Fermer',
        cmdHoldCheckboxLabel: 'Ouvrir automatiquement ce panneau en maintenant ⌘ pendant 2 s',
        groups: {
            searchNav: {
                title: 'Recherche & Navigation',
                items: ['Ouvrir la recherche', 'Résultat suivant', 'Résultat précédent', 'Fermer la recherche', 'Bouton Sommaire (barre supérieure)'],
            },
            zoom: {
                title: 'Zoom',
                items: ['Zoom avant', 'Zoom arrière', 'Réinitialiser le zoom', 'Zoom par défilement', 'Zoom par pincement'],
            },
            view: {
                title: 'Affichage',
                items: ['Basculer aperçu / source', 'Bouton source (en haut à droite </>)', 'Basculer le thème (☀/🌙 en haut à droite)'],
            },
            export: {
                title: 'Exporter',
                items: ['Exporter en HTML', 'Exporter en PDF'],
            },
            settings: {
                title: 'Réglages',
                items: ['Ouvrir les réglages', 'Rechercher les mises à jour', 'Bouton aide (? en haut à droite)', 'Afficher ce panneau d’aide'],
            },
        },
    },
    es: {
        starLabel: 'Dar estrella en GitHub',
        starHint: 'Abre GitHub y haz clic en Star para apoyar a FluxMarkdown.',
        title: '⌨️ Guía de funciones de FluxMarkdown',
        contextBadgeQL: 'Vista rápida',
        contextBadgeApp: 'App FluxMarkdown',
        badgeApp: 'App',
        qlBannerText: 'El anfitrión de Vista rápida puede interceptar algunos atajos de teclado. Los atajos compatibles de zoom, vista y búsqueda funcionan cuando llegan; <strong>Cmd+rueda</strong>, el <strong>pellizco</strong> y los botones de la barra siguen disponibles, o haz doble clic para abrir en la app.',
        footerQL: 'Haz clic en el fondo o en <kbd>✕</kbd> para cerrar',
        footerApp: 'Pulsa <kbd>?</kbd> o <kbd>Esc</kbd> para cerrar · Mantén <kbd>⌘</kbd> 2 s para reabrir',
        toastText: '💡 Pulsa <kbd>?</kbd> o haz clic en <strong>?</strong> en la barra para ver todos los atajos',
        closeLabel: 'Cerrar',
        cmdHoldCheckboxLabel: 'Abrir automáticamente este panel al mantener ⌘ durante 2 s',
        groups: {
            searchNav: {
                title: 'Búsqueda y navegación',
                items: ['Abrir búsqueda', 'Siguiente coincidencia', 'Coincidencia anterior', 'Cerrar búsqueda', 'Botón de índice (barra superior)'],
            },
            zoom: {
                title: 'Zoom',
                items: ['Acercar', 'Alejar', 'Restablecer zoom', 'Zoom con rueda', 'Zoom con pellizco'],
            },
            view: {
                title: 'Vista',
                items: ['Alternar vista previa / código fuente', 'Botón de código fuente (</>)', 'Cambiar tema (☀/🌙)'],
            },
            export: {
                title: 'Exportar',
                items: ['Exportar como HTML', 'Exportar como PDF'],
            },
            settings: {
                title: 'Ajustes',
                items: ['Abrir preferencias', 'Buscar actualizaciones', 'Botón de ayuda (?)', 'Mostrar este panel de ayuda'],
            },
        },
    },
    ar: {
        starLabel: "أضف نجمة على GitHub",
        starHint: "افتح GitHub وانقر Star لدعم FluxMarkdown.",
        title: '⌨️ دليل ميزات FluxMarkdown',
        contextBadgeQL: 'معاينة نظرة سريعة',
        contextBadgeApp: 'تطبيق FluxMarkdown',
        badgeApp: 'تطبيق',
        qlBannerText: 'قد يعترض مضيف «نظرة سريعة» بعض اختصارات لوحة المفاتيح. تعمل اختصارات التكبير وتبديل العرض والبحث المدعومة عند وصولها؛ وتبقى <strong>Cmd+التمرير</strong> و<strong>إيماءة الضغط</strong> وأزرار شريط الأدوات متاحة دائمًا، أو انقر نقرًا مزدوجًا لفتح الملف في التطبيق.',
        footerQL: 'انقر على الخلفية أو <kbd>✕</kbd> للإغلاق',
        footerApp: 'اضغط <kbd>?</kbd> أو <kbd>Esc</kbd> للإغلاق · استمر بالضغط على <kbd>⌘</kbd> لثانيتين لإعادة الفتح',
        toastText: '💡 اضغط <kbd>?</kbd> أو انقر على <strong>?</strong> في شريط الأدوات لعرض كل الاختصارات',
        closeLabel: 'إغلاق',
        cmdHoldCheckboxLabel: 'فتح هذه اللوحة تلقائيًا بالضغط على ⌘ لثانيتين',
        groups: {
            searchNav: {
                title: 'البحث والتنقل',
                items: ['فتح البحث', 'المطابقة التالية', 'المطابقة السابقة', 'إغلاق البحث', 'زر المحتويات (الشريط العلوي)'],
            },
            zoom: {
                title: 'التكبير',
                items: ['تكبير', 'تصغير', 'إعادة ضبط التكبير', 'التكبير بالتمرير', 'التكبير بالضغط'],
            },
            view: {
                title: 'العرض',
                items: ['تبديل المعاينة / المصدر', 'زر المصدر (أعلى اليمين </>)', 'تبديل المظهر (☀/🌙 أعلى اليمين)'],
            },
            export: {
                title: 'التصدير',
                items: ['تصدير بصيغة HTML', 'تصدير بصيغة PDF'],
            },
            settings: {
                title: 'الإعدادات',
                items: ['فتح التفضيلات', 'التحقق من التحديثات', 'زر المساعدة (? أعلى اليمين)', 'عرض لوحة المساعدة هذه'],
            },
        },
    },
};

const GESTURE_KEY_LABELS: Record<Lang, Record<string, string>> = {
    en: { Click: 'Click', '⬆scroll': '⬆scroll', Pinch: 'Pinch', Hold: 'Hold' },
    zh: { Click: '点击', '⬆scroll': '⬆滚轮', Pinch: '双指缩放', Hold: '长按' },
    de: { Click: 'Klick', '⬆scroll': '⬆Scrollen', Pinch: 'Aufziehen', Hold: 'Halten' },
    fr: { Click: 'Clic', '⬆scroll': '⬆Défiler', Pinch: 'Pincer', Hold: 'Maintenir' },
    es: { Click: 'Clic', '⬆scroll': '⬆Desplazar', Pinch: 'Pellizcar', Hold: 'Mantener' },
    ar: { Click: 'نقر', '⬆scroll': '⬆تمرير', Pinch: 'تقريب', Hold: 'اضغط مطولاً' },
};

interface ShortcutGroup {
    icon: string;
    groupKey: keyof I18n['groups'];
    items: Array<{ keys: string[]; labelIdx: number; appOnly?: true; qlDisabled?: true }>;
}

const SHORTCUT_GROUPS: ShortcutGroup[] = [
    {
        icon: '🔍',
        groupKey: 'searchNav',
        items: [
            { keys: ['⌘', 'F'], labelIdx: 0 },
            { keys: ['Enter'], labelIdx: 1, qlDisabled: true },
            { keys: ['⇧', 'Enter'], labelIdx: 2, qlDisabled: true },
            { keys: ['Esc'], labelIdx: 3, qlDisabled: true },
            { keys: ['Click'], labelIdx: 4 },
        ],
    },
    {
        icon: '🔎',
        groupKey: 'zoom',
        items: [
            { keys: ['⌘', '+'], labelIdx: 0 },
            { keys: ['⌘', '-'], labelIdx: 1 },
            { keys: ['⌘', '0'], labelIdx: 2 },
            { keys: ['⌘', '⬆scroll'], labelIdx: 3 },
            { keys: ['Pinch'], labelIdx: 4 },
        ],
    },
    {
        icon: '📄',
        groupKey: 'view',
        items: [
            { keys: ['⌘', '⇧', 'M'], labelIdx: 0 },
            { keys: ['Click'], labelIdx: 1 },
            { keys: ['Click'], labelIdx: 2 },
        ],
    },
    {
        icon: '📤',
        groupKey: 'export',
        items: [
            { keys: ['⌘', '⇧', 'E'], labelIdx: 0, appOnly: true },
            { keys: ['⌘', '⇧', 'P'], labelIdx: 1, appOnly: true },
        ],
    },
    {
        icon: '⚙️',
        groupKey: 'settings',
        items: [
            { keys: ['⌘', ','], labelIdx: 0, appOnly: true },
            { keys: ['⌘', 'U'], labelIdx: 1, appOnly: true },
            { keys: ['Click'], labelIdx: 2 },
            { keys: ['⌘', 'Hold'], labelIdx: 3, qlDisabled: true },
        ],
    },
];

function detectLang(): Lang {
    return currentRendererLanguage();
}

export class HelpOverlay {
    private overlayEl: HTMLElement | null = null;
    private toastEl: HTMLElement | null = null;
    private isVisible = false;

    private cmdHoldTimer: ReturnType<typeof setTimeout> | null = null;
    private cmdHoldActive = false;
    private toastTimers: Array<ReturnType<typeof setTimeout>> = [];
    private toastPendingMount = false;
    private toastSuppressedUntilCommit = false;
    private keydownHandler: ((e: KeyboardEvent) => void) | null = null;
    private keyupHandler: ((e: KeyboardEvent) => void) | null = null;
    private blurHandler: (() => void) | null = null;
    private wheelOrGestureHandler: (() => void) | null = null;
    private unsubscribeWheel: (() => void) | null = null;
    private overlayChangeHandler: (() => void) | null = null;
    private previousFocus: HTMLElement | null = null;
    private shieldedSiblings: Array<{ el: Element; prevAriaHidden: string | null }> = [];
    private renderedLang: Lang | null = null;
    private renderedContext: string | null = null;

    private isCmdHoldEnabled(): boolean {
        try {
            const stored = localStorage.getItem(CMD_HOLD_ENABLED_KEY);
            return stored === null ? true : stored === '1';
        } catch {
            return true;
        }
    }

    private setCmdHoldEnabled(enabled: boolean): void {
        try {
            localStorage.setItem(CMD_HOLD_ENABLED_KEY, enabled ? '1' : '0');
        } catch {}
    }

    constructor() {
        this.createOverlay();
        this.registerKeyListeners();
        this.showFirstRunToast();
    }

    private createOverlay(): void {
        const strings = STRINGS[detectLang()];
        const overlay = document.createElement('div');
        overlay.id = 'help-overlay';
        overlay.setAttribute('role', 'dialog');
        overlay.setAttribute('aria-modal', 'true');
        overlay.setAttribute('aria-label', strings.title);

        this.renderedLang = detectLang();
        this.renderedContext = window.__fluxContext || 'app';
        overlay.innerHTML = this.buildOverlayHTML();
        overlay.addEventListener('click', (e) => {
            if (e.target === overlay) this.hide();
        });
        overlay.querySelector('#help-overlay-close')?.addEventListener('click', () => this.hide());

        document.body.appendChild(overlay);
        this.overlayEl = overlay;
    }

    private buildOverlayHTML(): string {
        const isQuickLook = window.__fluxContext === 'quicklook';
        const lang = detectLang();
        const s = STRINGS[lang];

        const contextBadge = isQuickLook
            ? `<span class="help-context-badge help-context-ql">${escapeHtml(s.contextBadgeQL)}</span>`
            : `<span class="help-context-badge help-context-app">${escapeHtml(s.contextBadgeApp)}</span>`;

        const gestureLabels = GESTURE_KEY_LABELS[lang] || GESTURE_KEY_LABELS.en;
        const gestureGuide = `<p class="help-gesture-guide">${escapeHtml(workflowLabels().gestures)}</p>`;
        const groups = SHORTCUT_GROUPS.map(g => {
            const groupStrings = s.groups[g.groupKey];
            const items = g.items.map(item => {
                const isAppOnlyDimmed = isQuickLook && item.appOnly;
                const isQlDisabled = isQuickLook && item.qlDisabled;

                let className = 'help-item';
                if (isAppOnlyDimmed || isQlDisabled) className += ' help-item-dimmed';

                const badges: string[] = [];
                if (item.appOnly) {
                    badges.push(`<span class="help-badge help-badge-app">${escapeHtml(s.badgeApp)}</span>`);
                }

                const label = groupStrings.items[item.labelIdx] ?? '';

                return `
                    <li class="${className}">
                        <span class="help-keys">${item.keys.map(k => `<kbd>${escapeHtml(gestureLabels[k] ?? k)}</kbd>`).join('')}</span>
                        <span class="help-label">${escapeHtml(label)}${badges.join('')}</span>
                    </li>
                `;
            }).join('');
            return `
                <div class="help-group">
                    <h3 class="help-group-title">${g.icon} ${escapeHtml(groupStrings.title)}</h3>
                    <ul class="help-items">${items}</ul>${g.groupKey === 'zoom' ? gestureGuide : ''}
                </div>
            `;
        }).join('');

        const qlBanner = isQuickLook ? `
            <div class="help-ql-banner">
                <span class="help-ql-banner-icon">⚠️</span>
                <span>${s.qlBannerText}</span>
            </div>
        ` : '';

        const footerText = isQuickLook ? `<span>${s.footerQL}</span>` : `<span>${s.footerApp}</span>`;

        const cmdHoldCheckbox = !isQuickLook ? `
            <label class="help-checkbox-label">
                <input type="checkbox" id="help-cmd-hold-checkbox" ${this.isCmdHoldEnabled() ? 'checked' : ''}>
                ${escapeHtml(s.cmdHoldCheckboxLabel)}
            </label>
        ` : '';

        return `
            <div class="help-dialog">
                <div class="help-header">
                    <span class="help-title">${escapeHtml(s.title)}</span>
                    ${contextBadge}
                    <button id="help-overlay-close" class="help-close" aria-label="${escapeHtml(s.closeLabel)}">✕</button>
                </div>
                ${qlBanner}
                <div class="help-body">
                    ${groups}
                </div>
                <div class="help-footer">
                    ${footerText}
                    ${cmdHoldCheckbox}
                    <a class="help-github-star" href="https://github.com/xykong/flux-markdown" title="${escapeHtml(s.starHint)}">
                        <span aria-hidden="true">☆</span> ${escapeHtml(s.starLabel)}
                    </a>
                </div>
            </div>
        `;
    }

    private cancelCmdHold(): void {
        if (this.cmdHoldTimer) {
            clearTimeout(this.cmdHoldTimer);
            this.cmdHoldTimer = null;
        }
        this.unsubscribeWheel?.();
        this.unsubscribeWheel = null;
        this.cmdHoldActive = false;
    }

    /** Cancels a pending Cmd/Ctrl hold timer when modifier scrolling or gesturing begins (W22-35). */
    public cancelPendingHold(): void {
        if (this.cmdHoldTimer) {
            this.cancelCmdHold();
        }
    }

    /** Scrolls the Help modal body when visible instead of moving the background document (W22-30). */
    public scrollContent(x: number, y: number): boolean {
        if (!this.isVisible || !this.overlayEl) return false;
        const body = this.overlayEl.querySelector<HTMLElement>('.help-body');
        if (body && typeof body.scrollBy === 'function') {
            body.scrollBy(x, y);
        }
        return true;
    }

    private registerKeyListeners(): void {
        const MODIFIER_KEYS = new Set(['Meta', 'Control', 'Alt', 'Shift', 'CapsLock', 'Fn', 'FnLock', 'Hyper', 'Super', 'Symbol', 'SymbolLock']);

        this.keydownHandler = (e: KeyboardEvent) => {
            if (
                e.key === '?' &&
                !(e.target instanceof HTMLInputElement) &&
                !(e.target instanceof HTMLTextAreaElement) &&
                !e.metaKey && !e.ctrlKey
            ) {
                if (!this.isHelpAvailableContext()) return;
                e.preventDefault();
                this.toggle();
                return;
            }

            if (isPlainTab(e) && this.isVisible && this.overlayEl) {
                const focusables = this.getFocusableElements();
                if (focusables.length === 0) {
                    e.preventDefault();
                    return;
                }
                const first = focusables[0];
                const last = focusables[focusables.length - 1];
                const active = document.activeElement as HTMLElement | null;
                if (e.shiftKey) {
                    if (!active || !this.overlayEl.contains(active) || active === first) {
                        e.preventDefault();
                        last.focus();
                    }
                } else {
                    if (!active || !this.overlayEl.contains(active) || active === last) {
                        e.preventDefault();
                        first.focus();
                    }
                }
                return;
            }

            if (e.key === 'Escape' && this.isVisible) {
                e.preventDefault();
                e.stopPropagation();
                e.stopImmediatePropagation();
                this.hide();
                return;
            }

            if (!MODIFIER_KEYS.has(e.key) && this.cmdHoldTimer) {
                clearTimeout(this.cmdHoldTimer);
                this.cmdHoldTimer = null;
                return;
            }

            if ((e.key === 'Meta' || e.key === 'Control') && !e.repeat && !this.isVisible && !this.cmdHoldActive && !this.cmdHoldTimer && this.isCmdHoldEnabled() && this.isHelpAvailableContext()) {
                this.unsubscribeWheel?.();
                this.unsubscribeWheel = subscribePassiveWheel(() => this.cancelPendingHold());
                this.cmdHoldTimer = setTimeout(() => {
                    this.unsubscribeWheel?.();
                    this.unsubscribeWheel = null;
                    this.cmdHoldActive = true;
                    this.show();
                }, CMD_HOLD_DELAY_MS);
            }
        };

        this.keyupHandler = (e: KeyboardEvent) => {
            if (e.key === 'Meta' || e.key === 'Control') {
                this.cancelCmdHold();
            }
        };

        this.blurHandler = () => this.cancelCmdHold();
        this.wheelOrGestureHandler = () => this.cancelPendingHold();
        this.overlayChangeHandler = () => {
            if (isDiagramFocusOpen()) this.dismissToast();
        };

        document.addEventListener('keydown', this.keydownHandler, true);
        document.addEventListener('keyup', this.keyupHandler);
        window.addEventListener('blur', this.blurHandler);
        window.addEventListener('gesturestart', this.wheelOrGestureHandler, { passive: true, capture: true });
        window.addEventListener('gesturechange', this.wheelOrGestureHandler, { passive: true, capture: true });
        document.addEventListener('flux-overlay-changed', this.overlayChangeHandler);
    }

    private isHelpAvailableContext(): boolean {
        const ctx = window.__fluxContext || document.documentElement.getAttribute('data-context') || 'app';
        return ctx !== 'finder';
    }

    private isToastEligibleContext(): boolean {
        return this.isHelpAvailableContext();
    }

    private clearToastTimers(): void {
        for (const timer of this.toastTimers) clearTimeout(timer);
        this.toastTimers = [];
        this.toastPendingMount = false;
    }

    private showFirstRunToast(): void {
        // Suppress first-run hint in compact Finder preview pane (no Help toolbar button) and
        // persist FIRST_RUN_KEY only when an eligible tip actually displays (W12-14).
        if (this.toastEl && !this.toastEl.isConnected) {
            this.toastEl = null;
        }
        if (!this.isToastEligibleContext() || this.toastEl || this.toastPendingMount) return;
        try {
            if (localStorage.getItem(FIRST_RUN_KEY)) return;
        } catch {
            return;
        }
        this.toastPendingMount = true;
        this.toastTimers.push(setTimeout(() => {
            this.toastPendingMount = false;
            this.mountToast();
        }, 1500));
    }

    private mountToast(): void {
        // Do not mount the first-run tip while Help or Diagram Focus owns modal focus,
        // while running in compact Finder mode, or after the document surface has been reset/invalidated
        // (W9-26, W12-14, R45 F-12).
        if (this.isVisible || isDiagramFocusOpen() || !this.overlayEl || !this.isToastEligibleContext() || this.toastSuppressedUntilCommit) return;
        try {
            if (localStorage.getItem(FIRST_RUN_KEY)) return;
            localStorage.setItem(FIRST_RUN_KEY, '1');
        } catch {
            return;
        }
        const lang = detectLang();
        const s = STRINGS[lang];
        const toast = document.createElement('div');
        toast.id = 'help-toast';
        toast.className = 'help-toast';
        toast.innerHTML = `
            <span class="help-toast-text">${s.toastText}</span>
            <button class="help-toast-close" aria-label="${escapeHtml(s.closeLabel)}">✕</button>
        `;

        toast.querySelector('.help-toast-close')?.addEventListener('click', () => this.dismissToast());
        document.body.appendChild(toast);
        this.toastEl = toast;

        requestAnimationFrame(() => {
            requestAnimationFrame(() => toast.classList.add('help-toast-visible'));
        });

        this.toastTimers.push(setTimeout(() => this.dismissToast(), 6000));
    }

    private dismissToast(): void {
        // Always cancel any pending first-run mount timer even before the toast exists (W9-26).
        this.clearToastTimers();
        if (!this.toastEl) return;
        const toast = this.toastEl;
        toast.classList.remove('help-toast-visible');
        this.toastTimers.push(setTimeout(() => {
            toast.remove();
            if (this.toastEl === toast) this.toastEl = null;
        }, 400));
    }

    private getFocusableElements(): HTMLElement[] {
        if (!this.overlayEl) return [];
        const candidates = Array.from(
            this.overlayEl.querySelectorAll<HTMLElement>('button:not([disabled]), a[href], input:not([disabled]), textarea:not([disabled]), summary, [tabindex]:not([tabindex="-1"])')
        );
        return candidates.filter(el => !el.hidden && !el.closest('[hidden], [aria-hidden="true"], [inert]'));
    }

    private shieldBackground(): void {
        if (!this.overlayEl) return;
        this.unshieldBackground();
        for (const sibling of Array.from(document.body.children)) {
            if (sibling === this.overlayEl) continue;
            this.shieldedSiblings.push({ el: sibling, prevAriaHidden: sibling.getAttribute('aria-hidden') });
            markRendererOwned(sibling, 'overlay-shield');
            sibling.setAttribute('aria-hidden', 'true');
        }
    }

    private unshieldBackground(): void {
        for (const { el, prevAriaHidden } of this.shieldedSiblings) {
            unmarkRendererOwned(el, 'overlay-shield');
            if (prevAriaHidden === null) el.removeAttribute('aria-hidden');
            else el.setAttribute('aria-hidden', prevAriaHidden);
        }
        this.shieldedSiblings = [];
    }

    public isOpen(): boolean {
        return this.isVisible;
    }

    public refreshLanguage(): void {
        if (!this.overlayEl) return;
        const lang = detectLang();
        const ctx = window.__fluxContext || 'app';
        const strings = STRINGS[lang];
        this.overlayEl.setAttribute('aria-label', strings.title);
        if (!this.isToastEligibleContext()) {
            this.dismissToast();
            this.hide();
        } else {
            // W31-18: Refresh an already-mounted first-run shortcut tip in place on live language change
            // while preserving its dismissal timer and FIRST_RUN_KEY state.
            if (this.toastEl) {
                const textEl = this.toastEl.querySelector<HTMLElement>('.help-toast-text');
                if (textEl) textEl.innerHTML = strings.toastText;
                const closeEl = this.toastEl.querySelector<HTMLElement>('.help-toast-close');
                if (closeEl) closeEl.setAttribute('aria-label', strings.closeLabel);
            }
            if (this.renderedContext !== ctx) {
                // Re-evaluate first-run hint eligibility upon promotion from compact Finder to expanded preview (W12-14).
                this.showFirstRunToast();
            }
        }
        if (this.renderedLang === lang && this.renderedContext === ctx) return;
        this.renderedLang = lang;
        this.renderedContext = ctx;
        if (this.isVisible) {
            const active = document.activeElement as HTMLElement | null;
            let focusSelector = '#help-overlay-close';
            if (active && this.overlayEl.contains(active)) {
                if (active.id === 'help-cmd-hold-checkbox') focusSelector = '#help-cmd-hold-checkbox';
                else if (active.classList.contains('help-github-star')) focusSelector = '.help-github-star';
            }
            const hostedLinkNotice = this.overlayEl.querySelector<HTMLElement>('#flux-link-open-failure-notice');
            hostedLinkNotice?.remove();
            this.overlayEl.innerHTML = this.buildOverlayHTML();
            if (hostedLinkNotice) {
                this.overlayEl.appendChild(hostedLinkNotice);
            }
            this.overlayEl.querySelector('#help-overlay-close')?.addEventListener('click', () => this.hide());
            const checkbox = this.overlayEl.querySelector<HTMLInputElement>('#help-cmd-hold-checkbox');
            checkbox?.addEventListener('change', () => this.setCmdHoldEnabled(checkbox.checked));
            const target = this.overlayEl.querySelector<HTMLElement>(focusSelector)
                ?? this.overlayEl.querySelector<HTMLElement>('#help-overlay-close');
            target?.focus({ preventScroll: true });
        }
    }

    public dispose(): void {
        const hostedLinkNotice = this.overlayEl?.querySelector<HTMLElement>('#flux-link-open-failure-notice');
        if (hostedLinkNotice) {
            document.body.appendChild(hostedLinkNotice);
        }
        this.unshieldBackground();
        this.cancelCmdHold();
        this.clearToastTimers();
        if (this.keydownHandler) document.removeEventListener('keydown', this.keydownHandler, true);
        if (this.keyupHandler) document.removeEventListener('keyup', this.keyupHandler);
        if (this.blurHandler) window.removeEventListener('blur', this.blurHandler);
        this.unsubscribeWheel?.();
        this.unsubscribeWheel = null;
        if (this.wheelOrGestureHandler) {
            window.removeEventListener('gesturestart', this.wheelOrGestureHandler, true);
            window.removeEventListener('gesturechange', this.wheelOrGestureHandler, true);
        }
        if (this.overlayChangeHandler) document.removeEventListener('flux-overlay-changed', this.overlayChangeHandler);
        this.keydownHandler = null;
        this.keyupHandler = null;
        this.blurHandler = null;
        this.wheelOrGestureHandler = null;
        this.overlayChangeHandler = null;
        this.overlayEl?.remove();
        this.overlayEl = null;
        this.toastEl?.remove();
        this.toastEl = null;
        this.previousFocus = null;
        const wasVisible = this.isVisible;
        this.isVisible = false;
        if (wasVisible) document.dispatchEvent(new CustomEvent('flux-overlay-changed'));
    }

    public show(): boolean {
        if (!this.isHelpAvailableContext()) {
            this.hide();
            return false;
        }
        if (this.isVisible || !this.overlayEl) return this.isVisible;
        if (!this.overlayEl.isConnected) {
            document.body.appendChild(this.overlayEl);
        }
        // Single modal owner: close Diagram Focus before Help shields siblings so aria-hidden stays consistent.
        closeDiagramFocus();
        this.previousFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
        this.isVisible = true;
        const lang = detectLang();
        this.renderedLang = lang;
        this.renderedContext = window.__fluxContext || 'app';
        const strings = STRINGS[lang];
        this.overlayEl.setAttribute('aria-label', strings.title);
        // Move ONLY the renderer-owned live link-open failure notice into Help BEFORE rebuilding
        // HTML and shielding background siblings so authored headings/elements with that ID are
        // never removed from the document (W24-16, W29-02).
        const existingLinkNotice = Array.from(document.querySelectorAll<HTMLElement>('#flux-link-open-failure-notice'))
            .find(el => isRendererOwned(el, 'ui-control')) ?? null;
        existingLinkNotice?.remove();
        this.overlayEl.innerHTML = this.buildOverlayHTML();
        if (existingLinkNotice) {
            this.overlayEl.appendChild(existingLinkNotice);
        }
        this.overlayEl.querySelector('#help-overlay-close')?.addEventListener('click', () => this.hide());

        const checkbox = this.overlayEl.querySelector<HTMLInputElement>('#help-cmd-hold-checkbox');
        checkbox?.addEventListener('change', () => this.setCmdHoldEnabled(checkbox.checked));

        this.overlayEl.classList.add('help-overlay-visible');
        this.shieldBackground();
        this.dismissToast();

        const closeBtn = this.overlayEl.querySelector<HTMLElement>('#help-overlay-close');
        closeBtn?.focus();
        document.dispatchEvent(new CustomEvent('flux-overlay-changed'));
        return true;
    }

    public hide(): void {
        this.cancelCmdHold();
        if (!this.isVisible || !this.overlayEl) return;
        const hostedLinkNotice = Array.from(this.overlayEl.querySelectorAll<HTMLElement>('#flux-link-open-failure-notice'))
            .find(el => isRendererOwned(el, 'ui-control')) ?? null;
        if (hostedLinkNotice) {
            document.body.appendChild(hostedLinkNotice);
        }
        this.isVisible = false;
        this.overlayEl.classList.remove('help-overlay-visible');
        this.unshieldBackground();
        const toRestore = this.previousFocus;
        this.previousFocus = null;
        if (toRestore && toRestore.isConnected && typeof toRestore.focus === 'function') {
            toRestore.focus();
        }
        // If previousFocus was non-focusable (e.g. document.body) or detached, release focus
        // from inside the now-hidden overlay before notifying listeners.
        if (this.overlayEl.contains(document.activeElement) && document.activeElement instanceof HTMLElement) {
            document.activeElement.blur();
        }
        document.dispatchEvent(new CustomEvent('flux-overlay-changed'));
    }

    /**
     * Cancels pending first-run toast timers, removes any visible hint immediately, and closes
     * the Help overlay when the document surface is reset/invalidated (R45 F-12).
     */
    public resetForDocumentSurface(): void {
        this.toastSuppressedUntilCommit = true;
        this.clearToastTimers();
        if (this.toastEl) {
            this.toastEl.remove();
            this.toastEl = null;
        }
        this.hide();
    }

    /** Re-evaluates first-run toast eligibility once a fresh document has committed (R45 F-12). */
    public scheduleFirstRunToastIfEligible(): void {
        this.toastSuppressedUntilCommit = false;
        this.showFirstRunToast();
    }

    public toggle(): boolean {
        if (!this.isHelpAvailableContext()) {
            this.hide();
            return false;
        }
        if (this.isVisible) {
            this.hide();
            return true;
        }
        return this.show();
    }
}
