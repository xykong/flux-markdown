/** Plain-text copying. Document contents stay in memory, never in diagnostic messages. */
import { originalMathSource, originalMathSourceRange } from './math-source-store';
import { originalDiagramSource } from './diagram-source-store';
import { isRendererOwned, markRendererOwned } from './renderer-owned';
import { currentRendererLanguage, rendererLabels } from './renderer-strings';
export interface CopyRequest { id: string; generation: string; text: string }
export interface CopyController {
    copy(block: HTMLElement): Promise<void>;
    /** Adds controls inside `roots`, updates the committed generation if provided, and forgets blocks no longer in the document. */
    extend(roots: readonly Element[], generation?: string): void;
    dispose(options?: { skipDomUnwrap?: boolean }): void;
}
const snapshots = new WeakMap<Element, string>();

const ignored = 'svg, script, style, [hidden], [aria-hidden="true"]';

function isOwnedChrome(el: Element): boolean {
    return isRendererOwned(el, 'ui-control')
        || isRendererOwned(el, 'diagnostic-notice')
        || isRendererOwned(el, 'blockquote-placeholder')
        || isRendererOwned(el, 'diff-marker');
}

/**
 * Checks CSS `display: none` or `[hidden]` / `[aria-hidden="true"]` on a descendant element
 * strictly inside `boundary` (leaving the copy root itself eligible even if collapsed).
 */
function isCopySubtreeExcluded(el: Element, boundary: Element): boolean {
    if (el === boundary) return false;
    if (el.matches(ignored) || isOwnedChrome(el)) return true;
    const inlineDisplay = (el as HTMLElement).style?.display?.trim().toLowerCase() || '';
    if (inlineDisplay === 'none') return true;
    if (typeof getComputedStyle === 'function' && getComputedStyle(el).display === 'none') return true;
    return false;
}

/**
 * Checks CSS `visibility: hidden`/`collapse` walking upward to `boundary`, honoring explicit
 * `visibility: visible` overrides on nearer descendants (matching `selectedContent`, W22-27).
 */
function isCopyVisibilityHidden(el: Element | null, boundary: Element): boolean {
    let cur: Element | null = el;
    while (cur && cur !== boundary) {
        const inlineVis = (cur as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
        const computedVis = typeof getComputedStyle === 'function'
            ? (getComputedStyle(cur).visibility?.trim().toLowerCase() || '')
            : '';
        if (inlineVis === 'visible') return false;
        if (inlineVis === 'hidden' || inlineVis === 'collapse') return true;
        if (computedVis === 'hidden' || computedVis === 'collapse') return true;
        cur = cur.parentElement;
    }
    return false;
}

/** Returns the sole meaningful `<code>` child of a `<pre>` (e.g. generated fenced blocks), or null for mixed HTML `<pre>` (including preformatted whitespace siblings, W16-05). */
export function soleCodeChild(pre: Element): HTMLElement | null {
    let codeEl: HTMLElement | null = null;
    for (const child of Array.from(pre.childNodes)) {
        if (child.nodeType === Node.COMMENT_NODE) continue;
        if (child.nodeType === Node.TEXT_NODE) {
            if ((child.textContent || '').length > 0) return null;
            continue;
        }
        if (child instanceof HTMLElement) {
            if (child.matches(ignored) || isOwnedChrome(child)) continue;
            if (child.tagName === 'CODE' && !codeEl) {
                codeEl = child;
                continue;
            }
            return null;
        }
        return null;
    }
    return codeEl;
}

function readPreNode(node: Node, boundary: Element, inheritedVisHidden: boolean): string {
    if (node.nodeType === Node.TEXT_NODE) {
        return inheritedVisHidden ? '' : (node.textContent || '');
    }
    if (!(node instanceof Element)) return '';
    let visHidden = inheritedVisHidden;
    if (node !== boundary) {
        if (node.matches(ignored) || isOwnedChrome(node)) return '';
        const inlineDisplay = (node as HTMLElement).style?.display?.trim().toLowerCase() || '';
        if (inlineDisplay === 'none') return '';
        const inlineVis = (node as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
        const computed = typeof getComputedStyle === 'function' ? getComputedStyle(node) : null;
        if (computed && computed.display === 'none') return '';
        if (inlineVis === 'visible') {
            visHidden = false;
        } else if (inlineVis === 'hidden' || inlineVis === 'collapse') {
            visHidden = true;
        } else {
            const computedVis = computed?.visibility?.trim().toLowerCase() || '';
            if (computedVis === 'hidden' || computedVis === 'collapse') visHidden = true;
            else if (computedVis === 'visible') visHidden = false;
        }
    }
    if (node.tagName === 'BR') {
        return visHidden ? '' : '\n';
    }
    // W30-09: Match selection-content disclosure visibility inside preformatted containers.
    if (node.tagName === 'DETAILS' && !(node as HTMLDetailsElement).open) {
        const firstSummary = node.querySelector(':scope > summary');
        return firstSummary ? readPreNode(firstSummary, boundary, visHidden) : '';
    }
    let text = '';
    for (const child of Array.from(node.childNodes)) {
        text += readPreNode(child, boundary, visHidden);
    }
    return text;
}

function readPreText(pre: Element, boundary: Element = pre): string {
    const initialHidden = pre !== boundary && isCopyVisibilityHidden(pre, boundary);
    const sole = soleCodeChild(pre);
    // Keep `boundary` (`pre` or outer copy root) so hidden CSS/visibility on `sole` or
    // enclosing containers is always enforced with at most one style read per element (W23-13).
    if (sole) return readPreNode(sole, boundary, initialHidden);
    let text = '';
    for (const child of Array.from(pre.childNodes)) {
        text += readPreNode(child, boundary, initialHidden);
    }
    return text;
}

function isAncestorExcludedWithin(node: Element, stopExclusive: Element, boundary: Element): boolean {
    let cur: Element | null = node;
    while (cur && cur !== stopExclusive) {
        if (isCopySubtreeExcluded(cur, boundary)) return true;
        cur = cur.parentElement;
    }
    return false;
}

/** Direct rows owned by `table`, excluding rows belonging to nested descendant tables (W9-08). */
export function directTableRows(table: Element): HTMLTableRowElement[] {
    return Array.from(table.querySelectorAll('tr')).filter(row => row.closest('table') === table);
}

export function recordPreSnapshot(pre: Element, explicitText?: string): void {
    // W33-02: Allow callers (such as truncated YAML frontmatter fallback) to bind the full
    // original payload before line-number or copy decoration snapshots the bounded preview DOM.
    if (explicitText !== undefined) {
        snapshots.set(pre, explicitText);
        return;
    }
    // W31-14: Keep immutable snapshots strictly for static code blocks without interactive
    // `<details>` descendants so toggling a disclosure inside `<pre>` always reflects live state.
    if (pre.querySelector('details')) {
        snapshots.delete(pre);
        return;
    }
    if (!snapshots.has(pre)) {
        snapshots.set(pre, readPreText(pre));
    }
}

export function preOriginalSnapshot(pre: Element): string | undefined {
    if (pre.querySelector('details')) return undefined;
    return snapshots.get(pre);
}
const blocks = new Set([
    'P', 'DIV', 'BLOCKQUOTE', 'PRE', 'UL', 'OL', 'DL', 'TABLE',
    'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
    'SECTION', 'ARTICLE', 'ASIDE', 'HEADER', 'FOOTER', 'MAIN', 'NAV',
    'FIGURE', 'FIGCAPTION', 'DETAILS', 'SUMMARY', 'ADDRESS', 'HGROUP', 'SEARCH',
]);
const labels: Record<string, [string, string, string, string, string]> = {
    en: ['Copy', 'Copied', 'Copy failed. Select the text to copy it manually, or retry.', 'Select Text', 'Copying…'],
    zh: ['复制', '已复制', '复制失败。可选择文本手动复制，或重试。', '选择文本', '正在复制…'],
    de: ['Kopieren', 'Kopiert', 'Kopieren fehlgeschlagen. Text zum manuellen Kopieren auswählen oder erneut versuchen.', 'Text auswählen', 'Wird kopiert…'],
    fr: ['Copier', 'Copié', 'Échec de la copie. Sélectionnez le texte pour le copier manuellement ou réessayez.', 'Sélectionner le texte', 'Copie…'],
    es: ['Copiar', 'Copiado', 'No se pudo copiar. Selecciona el texto para copiarlo manualmente o inténtalo de nuevo.', 'Seleccionar texto', 'Copiando…'],
    ar: ['نسخ', 'تم النسخ', 'تعذر النسخ. حدد النص لنسخه يدويًا أو أعد المحاولة.', 'تحديد النص', 'جارٍ النسخ…'],
};

export function blockPlainText(element: Element): string {
    function read(node: Node): string {
        if (node.nodeType === Node.TEXT_NODE) {
            if (isCopyVisibilityHidden(node.parentElement, element)) return '';
            return node.textContent || '';
        }
        if (!(node instanceof Element) || isCopySubtreeExcluded(node, element)) return '';
        const math = originalMathSource(node);
        if (math !== undefined) return isCopyVisibilityHidden(node, element) ? '' : math;
        // Serialize renderer-owned diagrams (Mermaid, Graphviz, Vega, Typst) from stored source
        // so copying a diagram-containing blockquote never drops it or sends an empty string (W14-08).
        const diagram = originalDiagramSource(node);
        if (diagram !== undefined) return isCopyVisibilityHidden(node, element) ? '' : diagram.source;
        if (node.tagName === 'PRE') return (isCopyVisibilityHidden(node, element) || node.querySelector('details'))
            ? readPreText(node, element)
            : (snapshots.get(node) ?? readPreText(node, element));
        if (node.tagName === 'IMG') return isCopyVisibilityHidden(node, element) ? '' : (node.getAttribute('alt') || '');
        if (node.tagName === 'INPUT' && (node as HTMLInputElement).type === 'checkbox') {
            if (isCopyVisibilityHidden(node, element)) return '';
            if (node.classList.contains('task-list-item-checkbox') || node.closest('li.task-list-item')) {
                return (node as HTMLInputElement).checked ? '[x]' : '[ ]';
            }
            return '';
        }
        if (node.tagName === 'BR') return isCopyVisibilityHidden(node, element) ? '' : '\n';
        // W30-09: Match selection-content disclosure visibility — for a closed `<details>`,
        // serialize only its first direct `<summary>` child and never its hidden body.
        if (node.tagName === 'DETAILS' && !(node as HTMLDetailsElement).open) {
            const firstSummary = node.querySelector(':scope > summary');
            return firstSummary ? read(firstSummary) : '';
        }
        if (node.tagName === 'UL' || node.tagName === 'OL') return Array.from(node.children).map(read).filter(Boolean).join('\n');
        // W35-09: Serialize visible definition list entries (`<dt>`, `<dd>`, and HTML5 `<div>` groups)
        // on distinct lines so adjacent terms and values never merge into one word.
        if (node.tagName === 'DL') {
            const entries: string[] = [];
            const collectDlEntries = (container: Element): void => {
                for (const child of Array.from(container.children)) {
                    if (isCopySubtreeExcluded(child, element)) continue;
                    if (child.tagName === 'DIV') {
                        collectDlEntries(child);
                        continue;
                    }
                    const entryText = read(child);
                    if (isCopyVisibilityHidden(child, element) && entryText.length === 0) continue;
                    if (entryText) entries.push(entryText);
                }
            };
            collectDlEntries(node);
            return entries.join('\n');
        }
        if (node.tagName === 'TABLE') {
            const visibleRows: string[] = [];
            // WR-12: Serialize a visible direct `<caption>` once on its own line before rows,
            // honoring the same exclusion/visibility rules as cells and never stealing captions
            // from nested tables.
            const directCaption = Array.from(node.children).find(child => child.tagName === 'CAPTION');
            if (directCaption && !isCopySubtreeExcluded(directCaption, element)) {
                const captionText = read(directCaption).trim();
                if (!(isCopyVisibilityHidden(directCaption, element) && captionText.length === 0) && captionText.length > 0) {
                    visibleRows.push(captionText);
                }
            }
            for (const row of directTableRows(node)) {
                // Exclude rows whose `<tr>` or `<thead>`/`<tbody>`/`<tfoot>` ancestor is hidden/display:none (W23-13).
                if (isAncestorExcludedWithin(row, node, element)) continue;
                const cells = Array.from(row.children).filter(cell => !isCopySubtreeExcluded(cell, element));
                const cellTexts = cells.map(cell => read(cell));
                if (isCopyVisibilityHidden(row, element) && cellTexts.every(t => t.length === 0)) continue;
                visibleRows.push(cellTexts.join('\t'));
            }
            return visibleRows.join('\n');
        }
        if (node.tagName === 'THEAD' || node.tagName === 'TBODY' || node.tagName === 'TFOOT') {
            const visibleRows: string[] = [];
            for (const row of Array.from(node.children)) {
                if (isCopySubtreeExcluded(row, element)) continue;
                const text = read(row);
                if (isCopyVisibilityHidden(row, element) && text.length === 0) continue;
                if (text) visibleRows.push(text);
            }
            return visibleRows.join('\n');
        }
        if (node.tagName === 'TR') {
            const cells = Array.from(node.children).filter(cell => !isCopySubtreeExcluded(cell, element));
            const cellTexts = cells.map(cell => read(cell));
            if (isCopyVisibilityHidden(node, element) && cellTexts.every(t => t.length === 0)) return '';
            return cellTexts.join('\t');
        }
        let result = '', previousBlock = false, previousWasBR = false, pendingInlineSeparator = false;
        for (const child of Array.from(node.childNodes)) {
            const isBlock = child instanceof Element && blocks.has(child.tagName);
            const isBR = child instanceof Element && child.tagName === 'BR';
            if (child.nodeType === Node.TEXT_NODE) {
                if (isCopyVisibilityHidden(child.parentElement, element)) continue;
                let text = child.textContent || '';
                if (previousWasBR && /^\r?\n/.test(text)) {
                    // Markdown hard breaks render as `<br>\n`; strip the single formatting newline
                    // immediately following `<br>` so `One  \nTwo` copies as `One\nTwo` (W6-20).
                    text = text.replace(/^\r?\n/, '');
                    previousWasBR = false;
                }
                if (!text) continue;
                if (/^\s+$/.test(text) && text.includes('\n')) {
                    // Preserve a space separator for soft line breaks between inline siblings
                    // (`**Hello**\n**World**`, `[A](a)\n[B](b)`) while skipping inter-block formatting (W6-20).
                    if (result && !previousBlock && !previousWasBR) pendingInlineSeparator = true;
                    continue;
                }
                if (previousBlock && result) {
                    pendingInlineSeparator = false;
                    result += result.endsWith('\n\n') ? '' : result.endsWith('\n') ? '\n' : '\n\n';
                } else if (pendingInlineSeparator) {
                    if (result && !/\s$/.test(result) && !/^\s/.test(text)) result += ' ';
                    pendingInlineSeparator = false;
                }
                result += text;
                previousBlock = false;
                previousWasBR = false;
                continue;
            }
            const isCheckbox = child instanceof Element
                && child.tagName === 'INPUT'
                && (child as HTMLInputElement).type === 'checkbox'
                && (child.classList.contains('task-list-item-checkbox') || !!child.closest('li.task-list-item'));
            const text = read(child);
            if (!text) continue;
            if (isBlock || previousBlock) {
                pendingInlineSeparator = false;
                if (result) result += result.endsWith('\n\n') ? '' : result.endsWith('\n') ? '\n' : '\n\n';
            } else if (pendingInlineSeparator) {
                if (!isBR && result && !/\s$/.test(result) && !/^\s/.test(text)) result += ' ';
                pendingInlineSeparator = false;
            }
            result += text;
            if (isCheckbox) pendingInlineSeparator = true;
            previousBlock = isBlock;
            previousWasBR = isBR;
        }
        return result;
    }
    return read(element);
}

let nextID = 0;
export function nextCopyID(): string { return String(++nextID); }
const pending = new Map<string, { generation: string; finish: (success: boolean) => void }>();
export function blockCopyResult(id: string, generation: string, success: boolean): void {
    const request = pending.get(id);
    if (request?.generation === generation) request.finish(success === true);
}
export function cancelNativeCopy(id: string): void { pending.get(id)?.finish(false); }
export function nativeCopy(request: CopyRequest, channel: 'blockCopy' | 'selectionCopy' = 'blockCopy'): Promise<boolean> {
    return new Promise(resolve => {
        const finish = (success: boolean): void => { clearTimeout(timeout); pending.delete(request.id); resolve(success); };
        const timeout = setTimeout(() => finish(false), 5000);
        pending.set(request.id, { generation: request.generation, finish });
        try {
            const bridge = window.webkit?.messageHandlers?.[channel];
            if (!bridge) finish(false);
            else bridge.postMessage(request);
        } catch { finish(false); }
    });
}

export function installBlockCopy(root: HTMLElement, generation: string, send = nativeCopy): CopyController {
    let currentGeneration = generation;
    const strings = labels[currentRendererLanguage()] || labels.en;
    const entries = new Map<HTMLElement, { tools: HTMLElement; button: HTMLButtonElement; status: HTMLElement; wrapper?: HTMLElement; busy: boolean; timer?: ReturnType<typeof setTimeout> }>();
    const requestIDs = new Set<string>();
    const timers = new Set<ReturnType<typeof setTimeout>>();
    let disposed = false;
    const within = (roots: readonly Element[], selector: string) =>
        roots.flatMap(scope => [...(scope.matches(selector) ? [scope] : []), ...Array.from(scope.querySelectorAll(selector))]) as HTMLElement[];
    const controller: CopyController = {
        async copy(block) {
            const entry = entries.get(block);
            if (disposed || !entry || !root.contains(block) || entry.busy) return;
            if (entry.timer) { clearTimeout(entry.timer); timers.delete(entry.timer); }
            entry.tools.dataset.copyState = 'pending';
            entry.busy = true; entry.button.disabled = true; entry.status.textContent = strings[4];
            // Capture the committed generation per request so staged Follow updates use the new
            // generation while keeping any late receipt isolated to its originating request (W15-07).
            const requestGeneration = currentGeneration;
            const id = nextCopyID(); requestIDs.add(id);
            const text = blockPlainText(block);
            const byteLen = text.length > 0 ? new TextEncoder().encode(text).length : 0;
            const oversized = byteLen > 4 * 1024 * 1024;
            const isTruncatedFrontMatter = isRendererOwned(block, 'frontmatter-truncated');
            let success = false;
            // Never send an empty generated payload to native copy (which would wipe the clipboard
            // with nothing useful — W14-08), while preserving intentional whitespace in code blocks (`text.length > 0`).
            // The same 4 MiB UTF-8 bound is enforced natively; never truncate silently.
            if (text.length > 0 && !oversized) {
                try { success = await send({ id, generation: requestGeneration, text }); } catch { success = false; }
            }
            requestIDs.delete(id);
            if (disposed || !root.contains(block)) return;
            entry.busy = false; entry.button.disabled = false;
            entry.tools.querySelector('.block-copy-error')?.remove();
            entry.tools.dataset.copyState = success ? 'success' : 'error';
            // W35-05: Surface the explicit 4 MB copy-limit guidance and oversized incident flag for
            // every over-budget block (not only truncated YAML), keeping Select Text whenever the
            // full block text is visible in the DOM.
            entry.status.textContent = success
                ? strings[1]
                : (oversized ? rendererLabels().copyExceedsLimit : strings[2]);
            if (success) {
                const timer = setTimeout(() => { entry.status.textContent = ''; delete entry.tools.dataset.copyState; timers.delete(timer); }, 2000);
                entry.timer = timer; timers.add(timer);
            } else {
                const failure = document.createElement(originalMathSource(block) !== undefined && block.tagName === 'SPAN' ? 'span' : 'div'); failure.className = 'block-copy-error';
                if (oversized) {
                    failure.setAttribute('data-copy-oversized', 'true');
                }
                // Carry the failing block's own validated source range without adding a duplicate
                // `[data-source-line]` gutter target, including WeakMap-stored inline formula line
                // ranges (W21-14, W22-28).
                const mathRange = originalMathSourceRange(block);
                const rawStart = Number(block.getAttribute('data-source-line') ?? block.getAttribute('data-math-first') ?? mathRange?.firstLine);
                const rawEnd = Number(block.getAttribute('data-source-line-end') ?? block.getAttribute('data-math-last') ?? mathRange?.lastLine ?? rawStart);
                if (Number.isInteger(rawStart) && rawStart > 0 && Number.isInteger(rawEnd) && rawEnd >= rawStart) {
                    failure.setAttribute('data-feedback-line-start', String(rawStart));
                    failure.setAttribute('data-feedback-line-end', String(rawEnd));
                } else {
                    failure.setAttribute('data-feedback-line-absent', 'true');
                }
                markRendererOwned(failure, 'error-node');
                if (!(oversized && isTruncatedFrontMatter)) {
                    const select = document.createElement('button'); select.type = 'button'; select.textContent = strings[3];
                    select.addEventListener('click', event => {
                        event.preventDefault(); event.stopPropagation();
                        const source = failure.querySelector<HTMLTextAreaElement>('.math-copy-source');
                        if (source) { source.focus(); source.select(); return; }
                        const range = document.createRange(); range.selectNodeContents(block.tagName === 'PRE' ? soleCodeChild(block) || block : block);
                        if (block.firstChild === entry.tools && entry.tools.nextSibling) range.setStartBefore(entry.tools.nextSibling);
                        const selection = window.getSelection(); selection?.removeAllRanges(); selection?.addRange(range);
                    });
                    failure.append(select);
                }
                if (originalMathSource(block) !== undefined || (isTruncatedFrontMatter && !oversized)) {
                    const source = document.createElement('textarea');
                    source.className = 'math-copy-source'; source.readOnly = true; source.value = text;
                    source.setAttribute('aria-label', strings[3]);
                    failure.append(source);
                }
                entry.tools.append(failure);
            }
        },
        dispose(disposeOptions?: { skipDomUnwrap?: boolean }) {
            disposed = true;
            for (const id of requestIDs) cancelNativeCopy(id);
            for (const timer of timers) clearTimeout(timer);
            if (!disposeOptions?.skipDomUnwrap) {
                for (const [block, entry] of entries) {
                    entry.tools.remove();
                    if (entry.wrapper?.parentNode) entry.wrapper.replaceWith(block);
                }
            }
            entries.clear();
        },
        extend(roots, nextGeneration) {
            if (nextGeneration !== undefined) {
                currentGeneration = nextGeneration;
            }
            for (const [block, entry] of entries) {
                if (root.contains(block)) continue;
                if (entry.timer) { clearTimeout(entry.timer); timers.delete(entry.timer); }
                entries.delete(block);
            }
            attach(roots);
        },
    };
    const attach = (roots: readonly Element[]) => {
    // Snapshot before line-number decoration (preserving any snapshot already taken before line numbering, W14-07).
    within(roots, 'pre').forEach(pre => recordPreSnapshot(pre));
    within(roots, 'pre, blockquote, .markdown-alert, .flux-math-source').forEach(block => {
        const math = originalMathSource(block);
        if (block.classList.contains('flux-math-source') && math === undefined) return;
        // Failed formula regions expose one feedback entry. A hover-copy toolbar
        // at the same upper-right anchor otherwise draws a second button over it.
        if (math !== undefined && block.classList.contains('math-error')) return;
        // W32-14: Use the same sole-code-child diagram predicate as diagram engines so mixed
        // `<pre>` blocks containing sibling text around a `.language-dot`/`.language-vega` child
        // still receive a Copy button (only skip renderer-owned diagram/Typst hosts).
        if (block.tagName === 'PRE') {
            if (!block.querySelector('code')) return;
            const sole = soleCodeChild(block);
            if (sole && sole.matches('.language-vega, .language-vega-lite, .language-dot, .language-graphviz')) return;
            if (Array.from(block.querySelectorAll('.typst-placeholder')).some(el => isRendererOwned(el, 'typst-placeholder'))) return;
        }
        const inlineMath = math !== undefined && block.tagName === 'SPAN';
        const displayInlineMath = inlineMath && block.classList.contains('flux-math-display-inline');
        const tools = document.createElement(inlineMath ? 'span' : 'div'); tools.className = 'block-copy-tools';
        tools.setAttribute('data-flux-ui-control', 'true');
        markRendererOwned(tools, 'ui-control');
        const button = document.createElement('button'); button.type = 'button'; button.textContent = '⧉';
        button.title = strings[0]; button.setAttribute('aria-label', strings[0]);
        const status = document.createElement('span'); status.setAttribute('role', 'status'); status.setAttribute('aria-live', 'polite');
        tools.append(button, status);
        let wrapper: HTMLElement | undefined;
        if (block.tagName === 'PRE' || math !== undefined) {
            wrapper = document.createElement(inlineMath ? 'span' : 'div'); wrapper.className = 'block-copy-host';
            markRendererOwned(wrapper, 'ui-wrapper');
            if (math !== undefined) wrapper.classList.add('math-copy-host');
            if (displayInlineMath) wrapper.classList.add('math-copy-display-inline');
            else if (inlineMath) wrapper.classList.add('math-copy-inline');
            // Preserve a presentation-only gutter line attribute on display math copy wrappers
            // without duplicating authoritative `[data-source-line]` navigation targets (W7-21).
            if (math !== undefined && !inlineMath) {
                const gutterLine = block.getAttribute('data-source-line');
                if (gutterLine) wrapper.setAttribute('data-gutter-line', gutterLine);
            }
            block.before(wrapper);
            if (inlineMath) wrapper.append(block, tools); else wrapper.append(tools, block);
        } else block.prepend(tools);
        entries.set(block, { tools, button, status, wrapper, busy: false });
        button.addEventListener('pointerdown', event => {
            // A mouse click should copy immediately, without WebKit first
            // moving focus or changing the document's current text selection.
            if (event.button === 0) event.preventDefault();
        });
        button.addEventListener('click', event => {
            event.preventDefault(); event.stopPropagation();
            if (event.isTrusted) void controller.copy(block);
        });
    });
    };
    attach([root]);
    return controller;
}
