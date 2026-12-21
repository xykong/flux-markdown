import { readingLabels, updateReadingControlsLayout } from './reading-controls';
import { currentRendererLanguage, type SupportedLanguage } from './renderer-strings';
import { markRendererOwned } from './renderer-owned';

const expandOneLabels: Record<SupportedLanguage, string> = {
    en: 'Expand quote',
    zh: '展开引用块',
    de: 'Zitat ausklappen',
    fr: 'Déplier la citation',
    es: 'Expandir cita',
    ar: 'توسيع الاقتباس',
};

export class BlockquoteCollapse {
    private container: HTMLElement;
    private preview: HTMLElement;
    private collapsed: boolean = false;
    private button: HTMLButtonElement;

    constructor(containerId: string, previewId: string) {
        const containerEl = document.getElementById(containerId);
        if (!containerEl) {
            throw new Error(`BlockquoteCollapse: container element not found: ${containerId}`);
        }
        const previewEl = document.getElementById(previewId);
        if (!previewEl) {
            throw new Error(`BlockquoteCollapse: preview element not found: ${previewId}`);
        }
        this.container = containerEl;
        this.preview = previewEl;
        this.button = this.createButton();
        this.container.appendChild(this.button);
    }

    private createButton(): HTMLButtonElement {
        const button = document.createElement('button');
        button.type = 'button';
        button.className = 'blockquote-collapse-toggle reading-tool-button';
        button.setAttribute('aria-label', readingLabels().collapse);
        button.textContent = readingLabels().collapse;
        button.addEventListener('click', () => this.toggle());
        return button;
    }

    setInitialState(collapsed: boolean): void {
        this.collapsed = collapsed;
        this.applyState();
    }

    toggle(): void {
        this.collapsed = !this.collapsed;
        this.applyState();
    }

    isCollapsed(): boolean {
        return this.collapsed;
    }

    private targets(): NodeListOf<HTMLElement> {
        return this.preview.querySelectorAll<HTMLElement>('blockquote, .markdown-alert');
    }

    private syncAggregateButtonState(): void {
        const remainingPlaceholders = this.preview.querySelectorAll('.blockquote-placeholder').length;
        const labels = readingLabels();
        if (remainingPlaceholders === 0) {
            this.collapsed = false;
            this.button.setAttribute('aria-label', labels.collapse);
            this.button.textContent = labels.collapse;
            this.button.classList.remove('active');
            this.button.setAttribute('aria-expanded', 'true');
        } else {
            this.collapsed = true;
            this.button.setAttribute('aria-label', labels.expand);
            this.button.textContent = labels.expand;
            this.button.classList.add('active');
            this.button.setAttribute('aria-expanded', 'false');
        }
    }

    private collapseAll(): void {
        this.targets().forEach(el => {
            if (el.previousElementSibling?.classList.contains('blockquote-placeholder')) return;
            const placeholder = this.createPlaceholder(el);
            el.before(placeholder);
            el.style.display = 'none';
        });
        const labels = readingLabels();
        this.button.setAttribute('aria-label', labels.expand);
        this.button.textContent = labels.expand;
        this.button.classList.add('active');
    }

    private expandAll(): void {
        this.preview.querySelectorAll<HTMLElement>('.blockquote-placeholder').forEach(p => p.remove());
        this.targets().forEach(el => {
            el.style.display = '';
        });
        const labels = readingLabels();
        this.button.setAttribute('aria-label', labels.collapse);
        this.button.textContent = labels.collapse;
        this.button.classList.remove('active');
    }

    private createPlaceholder(target: HTMLElement): HTMLButtonElement {
        const ph = document.createElement('button');
        ph.type = 'button';
        ph.className = 'blockquote-placeholder';
        const label = expandOneLabels[currentRendererLanguage()];
        ph.setAttribute('aria-label', label);
        ph.setAttribute('aria-expanded', 'false');
        ph.title = label;
        markRendererOwned(ph, 'blockquote-placeholder');
        ph.addEventListener('click', () => {
            target.style.display = '';
            ph.remove();
            this.syncAggregateButtonState();
            if (!target.hasAttribute('tabindex')) target.setAttribute('tabindex', '-1');
            target.focus({ preventScroll: true });
        });
        return ph;
    }

    private applyState(): void {
        this.container.hidden = this.targets().length === 0 || document.documentElement.dataset.context === 'finder';
        this.button.setAttribute('aria-expanded', String(!this.collapsed));
        if (this.collapsed) {
            this.collapseAll();
        } else {
            this.expandAll();
        }
        updateReadingControlsLayout();
    }
}
