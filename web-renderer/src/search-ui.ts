import { updateReadingControlsLayout, shellElementById } from './reading-controls';
import { isDiagramFocusOpen } from './diagram-focus';
import { registerLocalRecoveryAction } from './error-feedback';
import { markRendererOwned } from './renderer-owned';
import { currentRendererLanguage } from './renderer-strings';
import type { SearchEngine, SearchOptions } from "./search";

const searchLabels = {
	en: { find: 'Find in page', query: 'Search query', previous: 'Previous match', next: 'Next match', close: 'Close', case: 'Match case', word: 'Match whole word', regex: 'Use regular expression', invalidRegex: 'Invalid regular expression', noMatches: 'No matches' },
	zh: { find: '在页面中查找', query: '搜索内容', previous: '上一个匹配项', next: '下一个匹配项', close: '关闭', case: '区分大小写', word: '匹配整个单词', regex: '使用正则表达式', invalidRegex: '正则表达式无效', noMatches: '无匹配项' },
	de: { find: 'Auf der Seite suchen', query: 'Suchanfrage', previous: 'Vorheriger Treffer', next: 'Nächster Treffer', close: 'Schließen', case: 'Groß-/Kleinschreibung beachten', word: 'Ganzes Wort suchen', regex: 'Regulären Ausdruck verwenden', invalidRegex: 'Ungültiger regulärer Ausdruck', noMatches: 'Keine Treffer' },
	fr: { find: 'Rechercher dans la page', query: 'Requête de recherche', previous: 'Résultat précédent', next: 'Résultat suivant', close: 'Fermer', case: 'Respecter la casse', word: 'Mot entier', regex: 'Utiliser une expression régulière', invalidRegex: 'Expression régulière non valide', noMatches: 'Aucun résultat' },
	es: { find: 'Buscar en la página', query: 'Consulta de búsqueda', previous: 'Coincidencia anterior', next: 'Coincidencia siguiente', close: 'Cerrar', case: 'Distinguir mayúsculas', word: 'Coincidir palabra completa', regex: 'Usar expresión regular', invalidRegex: 'Expresión regular no válida', noMatches: 'Sin coincidencias' },
	ar: { find: 'البحث في الصفحة', query: 'نص البحث', previous: 'المطابقة السابقة', next: 'المطابقة التالية', close: 'إغلاق', case: 'مطابقة حالة الأحرف', word: 'مطابقة الكلمة كاملة', regex: 'استخدام تعبير نمطي', invalidRegex: 'تعبير نمطي غير صالح', noMatches: 'لا توجد مطابقات' },
} as const;

function localizedSearchLabels() {
	const language = currentRendererLanguage();
	return searchLabels[language] || searchLabels.en;
}

export class SearchUI {
	private container: HTMLElement;
	private searchEngine: SearchEngine;
	private isVisible: boolean = false;
	private isComposing: boolean = false;
	private hasValidQuery: boolean = false;
	private stateRevision: number = 0;
	private previousFocus: HTMLElement | null = null;

	public getStateRevision(): number {
		return this.stateRevision;
	}

	private toolbarEl!: HTMLDivElement;
	private searchInput!: HTMLInputElement;
	private caseSensitiveCheckbox!: HTMLInputElement;
	private wholeWordCheckbox!: HTMLInputElement;
	private regexCheckbox!: HTMLInputElement;
	private matchCounter!: HTMLSpanElement;
	private errorMessage!: HTMLDivElement;
	private prevButton!: HTMLButtonElement;
	private nextButton!: HTMLButtonElement;
	private closeButton!: HTMLButtonElement;
	private readonly globalKeydownHandler = (e: KeyboardEvent) => this.handleGlobalKeydown(e);

	constructor(containerId: string, searchEngine: SearchEngine) {
		const element = shellElementById(containerId);
		if (!element) {
			throw new Error(`Search container element not found: ${containerId}`);
		}
		this.container = element;
		this.searchEngine = searchEngine;

		this.createUI();
		this.attachEventListeners();
	}

	private createUI(): void {
		const labels = localizedSearchLabels();
		const toolbar = document.createElement("div");
		this.toolbarEl = toolbar;
		toolbar.className = "search-toolbar";
		toolbar.setAttribute("role", "search");
		toolbar.setAttribute("aria-label", labels.find);

		const inputGroup = document.createElement("div");
		inputGroup.className = "search-input-group";

		this.searchInput = document.createElement("input");
		this.searchInput.type = "text";
		this.searchInput.className = "search-input";
		this.searchInput.placeholder = labels.find;
		this.searchInput.setAttribute("aria-label", labels.query);
		// Disable macOS auto-capitalization, auto-correct, and spellcheck
		this.searchInput.setAttribute("autocapitalize", "off");
		this.searchInput.setAttribute("autocomplete", "off");
		this.searchInput.setAttribute("autocorrect", "off");
		this.searchInput.setAttribute("spellcheck", "false");

		this.matchCounter = document.createElement("span");
		this.matchCounter.id = "search-match-counter";
		this.matchCounter.className = "search-match-counter";
		this.matchCounter.setAttribute("role", "status");
		this.matchCounter.setAttribute("aria-live", "polite");
		this.matchCounter.setAttribute("aria-atomic", "true");
		this.matchCounter.textContent = "";
		this.searchInput.setAttribute("aria-describedby", this.matchCounter.id);

		inputGroup.appendChild(this.searchInput);
		inputGroup.appendChild(this.matchCounter);

		this.prevButton = this.createButton("prev", "↑", labels.previous);
		this.nextButton = this.createButton("next", "↓", labels.next);
		this.updateButtonStates(false);

		const optionsGroup = document.createElement("div");
		optionsGroup.className = "search-options";

		this.caseSensitiveCheckbox = this.createCheckbox(
			"case",
			"Aa",
			labels.case,
		);
		this.wholeWordCheckbox = this.createCheckbox(
			"word",
			"ab",
			labels.word,
		);
		this.regexCheckbox = this.createCheckbox(
			"regex",
			".*",
			labels.regex,
		);

		const caseLabel = this.caseSensitiveCheckbox.parentElement;
		const wordLabel = this.wholeWordCheckbox.parentElement;
		const regexLabel = this.regexCheckbox.parentElement;

		if (caseLabel) optionsGroup.appendChild(caseLabel);
		if (wordLabel) optionsGroup.appendChild(wordLabel);
		if (regexLabel) optionsGroup.appendChild(regexLabel);

		this.closeButton = this.createButton("close", "×", labels.close);

		toolbar.appendChild(inputGroup);
		toolbar.appendChild(this.prevButton);
		toolbar.appendChild(this.nextButton);
		toolbar.appendChild(optionsGroup);
		toolbar.appendChild(this.closeButton);

		this.errorMessage = document.createElement("div");
		this.errorMessage.id = "search-error-message";
		this.errorMessage.className = "search-error";
		this.errorMessage.setAttribute("role", "alert");
		this.errorMessage.style.display = "none";
		markRendererOwned(this.errorMessage, 'error-node');
		// W35-11: Register an executable "Find as literal text" recovery action for invalid regexes.
		registerLocalRecoveryAction(this.errorMessage, () => this.findAsLiteralText());

		this.container.appendChild(toolbar);
		this.container.appendChild(this.errorMessage);
	}

	private createButton(
		className: string,
		text: string,
		ariaLabel: string,
	): HTMLButtonElement {
		const button = document.createElement("button");
		button.className = `search-button search-button-${className}`;
		button.textContent = text;
		button.setAttribute("aria-label", ariaLabel);
		button.type = "button";
		return button;
	}

	private createCheckbox(
		name: string,
		label: string,
		ariaLabel: string,
	): HTMLInputElement {
		const wrapper = document.createElement("label");
		wrapper.className = "search-checkbox-label";
		wrapper.title = ariaLabel;

		const checkbox = document.createElement("input");
		checkbox.type = "checkbox";
		checkbox.className = "search-checkbox";
		checkbox.id = `search-${name}`;
		checkbox.setAttribute("aria-label", ariaLabel);

		const labelText = document.createElement("span");
		labelText.textContent = label;

		wrapper.appendChild(checkbox);
		wrapper.appendChild(labelText);

		return checkbox;
	}

	private attachEventListeners(): void {
		this.searchInput.addEventListener("compositionstart", () => {
			this.isComposing = true;
			this.container.dataset.composing = "true";
		});
		this.searchInput.addEventListener("compositionend", () => {
			this.isComposing = false;
			delete this.container.dataset.composing;
		});
		this.searchInput.addEventListener("input", () => {
			this.stateRevision++;
			this.performSearch();
		});
		this.searchInput.addEventListener("keydown", (e) =>
			this.handleInputKeydown(e),
		);

		this.caseSensitiveCheckbox.addEventListener("change", () => {
			this.stateRevision++;
			this.performSearch();
		});
		this.wholeWordCheckbox.addEventListener("change", () => {
			this.stateRevision++;
			this.performSearch();
		});
		this.regexCheckbox.addEventListener("change", () => {
			this.stateRevision++;
			this.performSearch();
		});

		this.prevButton.addEventListener("click", () => this.navigatePrevious());
		this.nextButton.addEventListener("click", () => this.navigateNext());
		this.closeButton.addEventListener("click", () => this.hide());

		document.addEventListener("keydown", this.globalKeydownHandler);
	}

	private isIMEComposing(event: KeyboardEvent): boolean {
		return this.isComposing || event.isComposing === true || event.key === "Process" || event.keyCode === 229;
	}

	private handleInputKeydown(event: KeyboardEvent): void {
		if (this.isIMEComposing(event)) return;
		if (event.key === "Enter") {
			event.preventDefault();
			event.stopPropagation();
			if (event.shiftKey) {
				this.navigatePrevious();
			} else {
				this.navigateNext();
			}
		} else if (event.key === "Escape") {
			event.preventDefault();
			event.stopPropagation();
			this.hide();
		}
	}

	private handleGlobalKeydown(event: KeyboardEvent): void {
		if (!this.isVisible || event.defaultPrevented) return;
		if (this.isIMEComposing(event)) return;
		if (isDiagramFocusOpen()) return;
		const help = document.querySelector<HTMLElement>('body > div#help-overlay[role="dialog"]');
		if (help?.classList.contains('help-overlay-visible')) return;

		if (event.key === "Escape") {
			event.preventDefault();
			event.stopPropagation();
			this.hide();
		}
	}

	private performSearch(searchOpts?: { preserveIndex?: number; scroll?: boolean; revealCollapsed?: boolean }): void {
		const query = this.searchInput.value;

		this.hideError();

		if (!query) {
			this.hasValidQuery = false;
			this.searchEngine.clear();
			this.updateMatchCounter(0, 0, false);
			this.updateButtonStates(false);
			return;
		}

		const options: SearchOptions = {
			caseSensitive: this.caseSensitiveCheckbox.checked,
			wholeWord: this.wholeWordCheckbox.checked,
			useRegex: this.regexCheckbox.checked,
		};

		const matchCount = this.searchEngine.search(query, options, searchOpts);

		if (matchCount === -1) {
			this.hasValidQuery = false;
			this.showError(localizedSearchLabels().invalidRegex);
			this.updateMatchCounter(0, 0, false);
			this.updateButtonStates(false);
			return;
		}

		this.hasValidQuery = true;
		const currentIndex = this.searchEngine.getCurrentIndex();
		this.updateMatchCounter(currentIndex, matchCount, true);
		this.updateButtonStates(matchCount > 0);
	}

	private navigateNext(): void {
		if (!this.hasValidQuery || this.searchEngine.getMatchCount() === 0) return;
		this.stateRevision++;
		this.searchEngine.next();
		const currentIndex = this.searchEngine.getCurrentIndex();
		const matchCount = this.searchEngine.getMatchCount();
		this.updateMatchCounter(currentIndex, matchCount, true);
	}

	private navigatePrevious(): void {
		if (!this.hasValidQuery || this.searchEngine.getMatchCount() === 0) return;
		this.stateRevision++;
		this.searchEngine.previous();
		const currentIndex = this.searchEngine.getCurrentIndex();
		const matchCount = this.searchEngine.getMatchCount();
		this.updateMatchCounter(currentIndex, matchCount, true);
	}

	private updateMatchCounter(current: number, total: number, hasValidQuery = false): void {
		if (total === 0) {
			this.matchCounter.textContent = hasValidQuery ? localizedSearchLabels().noMatches : "";
		} else {
			this.matchCounter.textContent = `${current}/${total}`;
		}
	}

	private updateButtonStates(enabled: boolean): void {
		this.prevButton.disabled = !enabled;
		this.nextButton.disabled = !enabled;
	}

	private findAsLiteralText(): void {
		this.regexCheckbox.checked = false;
		this.stateRevision++;
		this.performSearch();
		this.searchInput.focus({ preventScroll: true });
	}

	private showError(message: string): void {
		this.errorMessage.textContent = message;
		this.errorMessage.style.display = "block";
		this.searchInput.setAttribute("aria-invalid", "true");
		this.searchInput.setAttribute("aria-describedby", this.errorMessage.id);
		updateReadingControlsLayout();
		this.searchInput.classList.add("search-input-error");
	}

	private hideError(): void {
		this.errorMessage.style.display = "none";
		this.searchInput.removeAttribute("aria-invalid");
		this.searchInput.setAttribute("aria-describedby", this.matchCounter.id);
		updateReadingControlsLayout();
		this.searchInput.classList.remove("search-input-error");
	}

	public refreshLabels(): void {
		const labels = localizedSearchLabels();
		this.toolbarEl.setAttribute("aria-label", labels.find);
		this.searchInput.placeholder = labels.find;
		this.searchInput.setAttribute("aria-label", labels.query);
		this.prevButton.setAttribute("aria-label", labels.previous);
		this.nextButton.setAttribute("aria-label", labels.next);
		this.closeButton.setAttribute("aria-label", labels.close);
		this.caseSensitiveCheckbox.setAttribute("aria-label", labels.case);
		if (this.caseSensitiveCheckbox.parentElement) this.caseSensitiveCheckbox.parentElement.title = labels.case;
		this.wholeWordCheckbox.setAttribute("aria-label", labels.word);
		if (this.wholeWordCheckbox.parentElement) this.wholeWordCheckbox.parentElement.title = labels.word;
		this.regexCheckbox.setAttribute("aria-label", labels.regex);
		if (this.regexCheckbox.parentElement) this.regexCheckbox.parentElement.title = labels.regex;
		if (this.errorMessage.style.display !== "none") {
			this.errorMessage.textContent = labels.invalidRegex;
		} else if (this.searchInput.value && this.searchEngine.getMatchCount() === 0) {
			this.matchCounter.textContent = labels.noMatches;
		}
	}

	public refresh(opts?: { scroll?: boolean; preserveIndex?: number; revealCollapsed?: boolean }): void {
		this.refreshLabels();
		if (this.isVisible) {
			const fallbackPrev = this.searchEngine.getCurrentIndex() - 1;
			const preserve = opts?.preserveIndex !== undefined
				? opts.preserveIndex
				: (fallbackPrev >= 0 ? fallbackPrev : undefined);
			this.performSearch({
				preserveIndex: preserve,
				scroll: opts?.scroll ?? false,
				revealCollapsed: opts?.revealCollapsed ?? false,
			});
		}
	}

	public show(): void {
		this.stateRevision++;
		// Save the invoking keyboard target ONLY on the hidden-to-visible transition so
		// repeating Cmd+F while Find is already open preserves the original return point (W22-40).
		if (!this.isVisible) {
			const active = document.activeElement;
			this.previousFocus = (
				active instanceof HTMLElement
				&& active !== document.body
				&& active !== document.documentElement
				&& !this.container.contains(active)
			) ? active : null;
		}
		this.isVisible = true;
		this.container.style.display = "flex";
		// Record monotonic overlay open order so Escape dismisses the topmost non-modal overlay first (W23-21)
		// and synchronize stacking z-index so the topmost overlay stays visually above the other (W31-13).
		const nextOrder = (Number(document.documentElement.dataset.overlayOpenSeq) || 0) + 1;
		document.documentElement.dataset.overlayOpenSeq = String(nextOrder);
		this.container.dataset.overlayOrder = String(nextOrder);
		this.container.style.zIndex = '1003';
		const tocContainer = shellElementById('toc-container');
		if (tocContainer && tocContainer.dataset.layout === 'overlay') {
			tocContainer.style.zIndex = '1002';
		}
		updateReadingControlsLayout();

		this.searchInput.focus({ preventScroll: true });
		this.searchInput.select();
	}

	private isRestorableFocusTarget(el: HTMLElement): boolean {
		if (!el.isConnected) return false;
		if (el.hasAttribute('hidden') || el.closest('[hidden], [aria-hidden="true"], [inert]')) return false;
		if (el.hasAttribute('disabled') || (el as HTMLButtonElement).disabled === true) return false;
		if (isDiagramFocusOpen()) return false;
		const help = document.querySelector<HTMLElement>('body > div#help-overlay[role="dialog"]');
		if (help?.classList.contains('help-overlay-visible')) return false;
		const style = typeof getComputedStyle === 'function' ? getComputedStyle(el) : null;
		if (style && (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse')) return false;
		return true;
	}

	public hide(options?: { restoreFocus?: boolean }): void {
		const wasVisible = this.isVisible;
		const focusInsideSearch = this.container.contains(document.activeElement);
		const returnTarget = this.previousFocus;
		this.previousFocus = null;
		this.stateRevision++;
		this.isVisible = false;
		this.isComposing = false;
		delete this.container.dataset.composing;
		this.container.style.zIndex = '';
		delete this.container.dataset.overlayOrder;
		this.hasValidQuery = false;
		this.container.style.display = "none";
		this.searchEngine.clear();
		this.searchInput.value = "";
		this.updateMatchCounter(0, 0);
		this.updateButtonStates(false);
		this.hideError();
		updateReadingControlsLayout();

		const preview = shellElementById('markdown-preview');
		const sel = window.getSelection();
		const hasLivePreviewSelection = !!(
			preview && sel && sel.rangeCount > 0 && !sel.isCollapsed
			&& sel.anchorNode && sel.focusNode
			&& preview.contains(sel.anchorNode) && preview.contains(sel.focusNode)
		);
		if (
			options?.restoreFocus !== false
			&& wasVisible
			&& (focusInsideSearch || document.activeElement === document.body)
			&& !hasLivePreviewSelection
			&& returnTarget
			&& this.isRestorableFocusTarget(returnTarget)
		) {
			returnTarget.focus({ preventScroll: true });
		} else if (focusInsideSearch && !hasLivePreviewSelection && document.activeElement instanceof HTMLElement) {
			// Never leave stale focus trapped inside the now-hidden Find input without disturbing live selection (W22-23, W23-21).
			document.activeElement.blur();
		}
	}

	public toggle(): void {
		if (this.isVisible) {
			this.hide();
		} else {
			this.show();
		}
	}

	public isSearchVisible(): boolean {
		return this.isVisible;
	}

	public isMounted(): boolean {
		return this.container.isConnected && this.container === shellElementById('search-container');
	}

	/** Removes document-level listeners and clears active highlights before remounting (W15-22). */
	public dispose(): void {
		document.removeEventListener("keydown", this.globalKeydownHandler);
		this.isVisible = false;
		this.isComposing = false;
		delete this.container.dataset.composing;
		this.container.style.zIndex = '';
		delete this.container.dataset.overlayOrder;
		this.hasValidQuery = false;
		this.searchEngine.clear();
		this.toolbarEl?.remove();
		this.errorMessage?.remove();
	}
}
