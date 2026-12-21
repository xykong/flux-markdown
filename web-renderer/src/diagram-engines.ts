import { queryRoots, waitForSafeCommit } from './follow-file';
import { escapeHtml } from './frontmatter';
import { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';
import { rendererLabels } from './renderer-strings';
import { sanitizeDiagramHTML } from './safe-html';
import { markRendererOwned } from './renderer-owned';
import { originalDiagramSource, rememberDiagramSource } from './diagram-source-store';
import { rebindMermaidSVG } from './mermaid-layout';

let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;
let mermaidRenderCounter = 0;
let graphvizInstance: { dot: (src: string) => string } | null = null;

function hasExplicitVegaBackground(rawSpec: unknown): boolean {
    if (typeof rawSpec !== 'object' || rawSpec === null) return false;
    const obj = rawSpec as Record<string, unknown>;
    if (obj.background !== undefined) return true;
    const cfg = obj.config;
    return typeof cfg === 'object' && cfg !== null && (cfg as Record<string, unknown>).background !== undefined;
}

/**
 * Applies readable foreground/axis/title/legend defaults for Vega / Vega-Lite in dark mode
 * while preserving any explicit author-specified colors, guide styles, or backgrounds.
 * Checks explicit background intent on the raw pre-compilation spec so Vega-Lite's
 * compiler-injected default `background: "white"` does not block dark mode (W12),
 * and avoids overriding author `config.style['guide-label' | 'guide-title' | ...]` (W13).
 */
function applyVegaThemeConfig(
    vegaSpec: Record<string, unknown>,
    isDark: boolean,
    authorSpecifiedBackground?: boolean
): void {
    const config = (typeof vegaSpec.config === 'object' && vegaSpec.config !== null
        ? { ...(vegaSpec.config as Record<string, unknown>) }
        : {}) as Record<string, unknown>;
    const hasAuthorBg = authorSpecifiedBackground ?? (vegaSpec.background !== undefined || config.background !== undefined);
    if (!hasAuthorBg) {
        const bg = isDark ? '#0d1117' : '#ffffff';
        config.background = bg;
        // Replace compiler-generated top-level default background (e.g. Vega-Lite's `"white"`).
        if (vegaSpec.background !== undefined) {
            vegaSpec.background = bg;
        }
    }
    if (isDark && !hasAuthorBg) {
        const fg = '#e6edf3';
        const subtle = '#8b949e';
        const rule = '#30363d';
        const existingStyle = (typeof config.style === 'object' && config.style !== null
            ? { ...(config.style as Record<string, unknown>) }
            : {}) as Record<string, unknown>;
        const styleHasFill = (name: string): boolean => {
            const entry = existingStyle[name];
            return typeof entry === 'object' && entry !== null && (entry as Record<string, unknown>).fill !== undefined;
        };
        const hasGuideLabelFill = styleHasFill('guide-label');
        const hasGuideTitleFill = styleHasFill('guide-title');
        const hasGroupTitleFill = styleHasFill('group-title');
        const hasGroupSubtitleFill = styleHasFill('group-subtitle');

        const mergeObj = (key: string, defaults: Record<string, unknown>) => {
            const existing = config[key];
            config[key] = typeof existing === 'object' && existing !== null
                ? { ...defaults, ...(existing as Record<string, unknown>) }
                : { ...defaults };
        };
        const axisDefaults: Record<string, unknown> = { domainColor: rule, gridColor: rule, tickColor: rule };
        if (!hasGuideLabelFill) axisDefaults.labelColor = fg;
        if (!hasGuideTitleFill) axisDefaults.titleColor = fg;
        mergeObj('axis', axisDefaults);

        const legendDefaults: Record<string, unknown> = {};
        if (!hasGuideLabelFill) legendDefaults.labelColor = fg;
        if (!hasGuideTitleFill) legendDefaults.titleColor = fg;
        if (Object.keys(legendDefaults).length) mergeObj('legend', legendDefaults);

        const titleDefaults: Record<string, unknown> = {};
        if (!hasGroupTitleFill) titleDefaults.color = fg;
        if (!hasGroupSubtitleFill) titleDefaults.subtitleColor = subtle;
        if (Object.keys(titleDefaults).length) mergeObj('title', titleDefaults);

        const headerDefaults: Record<string, unknown> = {};
        if (!hasGuideLabelFill) headerDefaults.labelColor = fg;
        if (!hasGuideTitleFill) headerDefaults.titleColor = fg;
        if (Object.keys(headerDefaults).length) mergeObj('header', headerDefaults);

        if (!styleHasFill('text')) {
            mergeObj('text', { fill: fg });
        }

        const mergeStyle = (k: string, d: Record<string, unknown>) => {
            const cur = existingStyle[k];
            existingStyle[k] = typeof cur === 'object' && cur !== null ? { ...d, ...(cur as Record<string, unknown>) } : { ...d };
        };
        mergeStyle('text', { fill: fg });
        mergeStyle('guide-label', { fill: fg });
        mergeStyle('guide-title', { fill: fg });
        mergeStyle('group-title', { fill: fg });
        mergeStyle('group-subtitle', { fill: subtle });
        config.style = existingStyle;
    }
    vegaSpec.config = config;
}

export function copySourceRange(from: Element, to: Element): void {
    for (const attribute of ['data-source-line', 'data-source-line-end']) {
        const value = from.getAttribute(attribute);
        if (value !== null) to.setAttribute(attribute, value);
    }
}

export async function renderMermaidDiagrams(
    roots: readonly Element[],
    outputDiv: HTMLElement,
    mermaidTheme: 'dark' | 'default',
    protectSelection: boolean,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    onDiagramMounted?: (el: Element) => void
): Promise<void> {
    const mermaidDivs = queryRoots(roots, '.mermaid');
    if (mermaidDivs.length === 0) return;

    try {
        if (!mermaidInstance) {
            const mermaidModule = await import('mermaid');
            if (!isCurrent()) return;
            mermaidInstance = mermaidModule.default;
        }
        const mermaid = mermaidInstance;
        if (mermaidCurrentTheme !== mermaidTheme) {
            mermaid.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true });
            mermaidCurrentTheme = mermaidTheme;
        }

        if (mermaidDivs.some(div => (div.textContent || '').includes('$$'))) {
            await import('katex/dist/katex.min.css');
            if (!isCurrent()) return;
        }

        for (const div of mermaidDivs) {
            if (!isCurrent()) return;
            const stored = originalDiagramSource(div);
            const code = stored?.source ?? (div.textContent || '');
            rememberDiagramSource(div, 'mermaid', code);
            const processedCode = preprocessMermaidNewlines(
                preprocessMermaidGanttTaskColons(code)
            );
            const id = div.id || `mermaid-${Date.now()}`;
            try {
                const { svg } = await mermaid.render(id + '-svg', processedCode);
                if (!isCurrent()) return;
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent()) return;
                div.innerHTML = sanitizeDiagramHTML(svg);
                onDiagramMounted?.(div);
            } catch (renderErr: unknown) {
                if (!isCurrent()) return;
                const errorMessage = renderErr instanceof Error ? renderErr.message : String(renderErr);
                logToSwift('JS Mermaid render error');
                div.innerHTML = `<div class="mermaid-error">
                    <div class="mermaid-error-title">${rendererLabels().mermaidSyntaxError}</div>
                    <pre class="mermaid-error-message">${escapeHtml(errorMessage)}</pre>
                    <details class="mermaid-error-details"><summary>${rendererLabels().showSourceCode}</summary>
                    <pre class="mermaid-error-source">${escapeHtml(code)}</pre></details>
                </div>`;
                const errNode = div.querySelector('.mermaid-error');
                if (errNode) markRendererOwned(errNode, 'error-node');
            }
        }
    } catch {
        logToSwift('JS Error loading/running mermaid');
        if (isCurrent()) {
            outputDiv.querySelectorAll('.mermaid').forEach(block => {
                block.classList.add('mermaid-error', 'module-load-error');
                markRendererOwned(block, 'error-node');
            });
        }
    }
}

export async function renderVegaDiagrams(
    roots: readonly Element[],
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    outputDiv?: HTMLElement,
    protectSelection = false,
    onDiagramMounted?: (el: Element) => void
): Promise<void> {
    const vegaBlocks = queryRoots(roots, 'pre.hljs code.language-vega, pre.hljs code.language-vega-lite');
    if (vegaBlocks.length === 0) return;

    const needsVegaLite = vegaBlocks.some(block => block.classList.contains('language-vega-lite'));
    let vegaModule: typeof import('vega') | null = null;
    let vegaLiteModule: typeof import('vega-lite') | null = null;

    // Load plain Vega independently from Vega-Lite so a Vega-Lite failure never blocks plain Vega charts.
    try {
        vegaModule = await import('vega');
        if (!isCurrent()) return;
    } catch {
        logToSwift('[Vega] Failed to load vega module');
        if (isCurrent()) {
            vegaBlocks.forEach(block => {
                const pre = block.parentElement;
                if (pre) {
                    pre.classList.add('vega-error', 'module-load-error');
                    markRendererOwned(pre, 'error-node');
                }
            });
        }
        return;
    }

    if (needsVegaLite) {
        try {
            vegaLiteModule = await import('vega-lite');
            if (!isCurrent()) return;
        } catch {
            logToSwift('[Vega] Failed to load vega-lite module');
            if (!isCurrent()) return;
            vegaBlocks.forEach(block => {
                if (block.classList.contains('language-vega-lite') && block.parentElement) {
                    block.parentElement.classList.add('vega-error', 'module-load-error');
                    markRendererOwned(block.parentElement, 'error-node');
                }
            });
        }
    }

    for (const block of vegaBlocks) {
        if (!isCurrent()) return;
        const pre = block.parentElement;
        if (!pre || !pre.isConnected) continue;
        const isVegaLite = block.classList.contains('language-vega-lite');
        if (isVegaLite && !vegaLiteModule) continue;
        const src = block.textContent || '';
        let view: InstanceType<(typeof import('vega'))['View']> | null = null;
        try {
            const rawSpec = JSON.parse(src);
            const authorBg = hasExplicitVegaBackground(rawSpec);
            const vegaSpec = isVegaLite ? vegaLiteModule!.compile(rawSpec).spec : rawSpec;
            const isDark = theme === 'dark';
            applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
            const runtime = vegaModule!.parse(vegaSpec);
            view = new vegaModule!.View(runtime, { renderer: 'svg' });
            const svgStr = await view.toSVG();
            if (!isCurrent()) return;
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, isCurrent)) return;
            if (!isCurrent()) return;
            if (!pre.isConnected) continue;
            const wrapper = document.createElement('div');
            wrapper.className = 'vega-diagram';
            wrapper.setAttribute('data-vega-kind', isVegaLite ? 'vega-lite' : 'vega');
            rememberDiagramSource(wrapper, isVegaLite ? 'vega-lite' : 'vega', src);
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (!isCurrent()) return;
            if (!pre.isConnected) continue;
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift('[Vega] Render error');
            const errDiv = document.createElement('div');
            errDiv.className = 'vega-error';
            errDiv.textContent = `${rendererLabels().vegaError}: ${msg}`;
            copySourceRange(pre, errDiv);
            markRendererOwned(errDiv, 'error-node');
            pre.insertAdjacentElement('afterend', errDiv);
        } finally {
            try { view?.finalize(); } catch { /* ignore */ }
        }
    }
}

/**
 * Re-renders already-mounted Mermaid and Vega diagrams when switching themes via the fast path.
 * Stages ALL rendered SVGs off-DOM and publishes them atomically only if this theme revision
 * is still current when every diagram finishes, preventing mixed-theme partial updates (W10).
 */
export async function refreshThemeDependentDiagrams(
    outputDiv: HTMLElement,
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    onDiagramMounted?: (el: Element) => void
): Promise<boolean> {
    const mermaidTheme: 'dark' | 'default' = theme === 'dark' ? 'dark' : 'default';
    // Also check a focused diagram host moved out of `#markdown-preview` into the real focus dialog.
    const scopeRoots: Element[] = [outputDiv];
    const focusDialog = document.querySelector('body > section#diagram-focus[role="dialog"]');
    if (focusDialog) scopeRoots.push(focusDialog);

    const stagedMermaid: Array<{ div: HTMLElement; sanitized: string }> = [];
    const stagedVega: Array<{ div: HTMLElement; sanitized: string }> = [];

    const mermaidDivs = queryRoots(scopeRoots, '.mermaid')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !div.querySelector('.mermaid-error') && !!originalDiagramSource(div));
    if (mermaidDivs.length > 0) {
        try {
            if (!mermaidInstance) {
                const mermaidModule = await import('mermaid');
                if (!isCurrent()) return false;
                mermaidInstance = mermaidModule.default;
            }
            if (mermaidCurrentTheme !== mermaidTheme) {
                mermaidInstance.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true });
                mermaidCurrentTheme = mermaidTheme;
            }
            for (const div of mermaidDivs) {
                if (!isCurrent() || !div.isConnected) return false;
                const code = originalDiagramSource(div)?.source || '';
                if (!code) continue;
                const processedCode = preprocessMermaidNewlines(preprocessMermaidGanttTaskColons(code));
                // Use a fresh unique render ID so Mermaid never removes the live SVG before parsing succeeds.
                const freshRenderId = `mermaid-theme-${++mermaidRenderCounter}`;
                try {
                    const { svg } = await mermaidInstance.render(freshRenderId, processedCode);
                    if (!isCurrent() || !div.isConnected) return false;
                    stagedMermaid.push({ div, sanitized: sanitizeDiagramHTML(svg) });
                } catch {
                    // Keep existing diagram intact on theme refresh failure.
                }
            }
        } catch {
            // Keep existing Mermaid output if module unavailable.
        }
    }

    const vegaDivs = queryRoots(scopeRoots, '.vega-diagram')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !!originalDiagramSource(div));
    if (vegaDivs.length > 0) {
        try {
            const vegaModule = await import('vega');
            if (!isCurrent()) return false;
            const needsVL = vegaDivs.some(d => (originalDiagramSource(d)?.language ?? d.getAttribute('data-vega-kind')) === 'vega-lite');
            const vegaLiteModule = needsVL ? await import('vega-lite') : null;
            if (!isCurrent()) return false;
            const isDark = theme === 'dark';
            for (const div of vegaDivs) {
                if (!isCurrent() || !div.isConnected) return false;
                const stored = originalDiagramSource(div);
                const src = stored?.source || '';
                if (!src) continue;
                const isVL = (stored?.language ?? div.getAttribute('data-vega-kind')) === 'vega-lite';
                let view: InstanceType<(typeof import('vega'))['View']> | null = null;
                try {
                    const rawSpec = JSON.parse(src);
                    const authorBg = hasExplicitVegaBackground(rawSpec);
                    const vegaSpec = isVL && vegaLiteModule ? vegaLiteModule.compile(rawSpec).spec : rawSpec;
                    applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
                    const runtime = vegaModule.parse(vegaSpec);
                    view = new vegaModule.View(runtime, { renderer: 'svg' });
                    const svgStr = await view.toSVG();
                    if (!isCurrent() || !div.isConnected) return false;
                    stagedVega.push({ div, sanitized: sanitizeDiagramHTML(svgStr) });
                } catch {
                    logToSwift('[Vega] Theme refresh skipped');
                } finally {
                    try { view?.finalize(); } catch { /* ignore */ }
                }
            }
        } catch {
            // Keep existing Vega output if module unavailable.
        }
    }

    if (!isCurrent()) return false;

    // Publish all staged Mermaid and Vega SVGs synchronously in one atomic commit.
    for (const { div, sanitized } of stagedMermaid) {
        if (!div.isConnected) continue;
        const viewport = div.querySelector<HTMLElement>('.mermaid-viewport');
        if (viewport) {
            viewport.innerHTML = sanitized;
            const newSvg = viewport.querySelector('svg');
            if (newSvg) rebindMermaidSVG(div, newSvg);
        } else {
            div.innerHTML = sanitized;
        }
        onDiagramMounted?.(div);
    }
    for (const { div, sanitized } of stagedVega) {
        if (!div.isConnected) continue;
        div.innerHTML = sanitized;
        onDiagramMounted?.(div);
    }
    return true;
}

export async function renderGraphvizDiagrams(
    roots: readonly Element[],
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    outputDiv?: HTMLElement,
    protectSelection = false,
    onDiagramMounted?: (el: Element) => void
): Promise<void> {
    const dotBlocks = queryRoots(roots, 'pre.hljs code.language-dot, pre.hljs code.language-graphviz');
    if (dotBlocks.length === 0) return;

    if (!graphvizInstance) {
        try {
            const { Graphviz } = await import('@hpcc-js/wasm-graphviz');
            if (!isCurrent()) return;
            graphvizInstance = await Graphviz.load() as unknown as { dot: (src: string) => string };
            if (!isCurrent()) return;
        } catch {
            logToSwift('[Graphviz] Failed to load module');
            if (isCurrent()) {
                dotBlocks.forEach(block => {
                    if (block.parentElement) {
                        block.parentElement.classList.add('graphviz-error', 'module-load-error');
                        markRendererOwned(block.parentElement, 'error-node');
                    }
                });
            }
            return;
        }
    }

    for (const block of dotBlocks) {
        if (!isCurrent()) return;
        const pre = block.parentElement;
        if (!pre || !pre.isConnected) continue;
        const src = (block.textContent || '').trim();
        if (!src) {
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${rendererLabels().emptyGraphvizSource}`;
            copySourceRange(pre, errDiv);
            markRendererOwned(errDiv, 'error-node');
            pre.insertAdjacentElement('afterend', errDiv);
            continue;
        }
        try {
            const svgStr = graphvizInstance.dot(src);
            if (!isCurrent()) return;
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, isCurrent)) return;
            if (!isCurrent()) return;
            if (!pre.isConnected) continue;
            const wrapper = document.createElement('div');
            wrapper.className = 'graphviz-diagram';
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (!isCurrent()) return;
            if (!pre.isConnected) continue;
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift('[Graphviz] Render error');
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${msg}`;
            copySourceRange(pre, errDiv);
            markRendererOwned(errDiv, 'error-node');
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

export async function renderTypstDiagrams(
    roots: readonly Element[],
    outputDiv: HTMLElement,
    context: string,
    protectSelection: boolean,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    onDiagramMounted?: (el: Element) => void
): Promise<void> {
    const typstPlaceholders = queryRoots(roots, '.typst-placeholder');
    if (typstPlaceholders.length === 0) return;

    try {
        const { renderTypstBlock } = await import('./typst-renderer');
        if (!isCurrent()) return;
        for (const placeholder of typstPlaceholders) {
            if (!isCurrent()) return;
            const source = placeholder.getAttribute('data-typst-source') || '';
            try {
                const rendered = await renderTypstBlock(source, context, outputDiv, isCurrent);
                if (!isCurrent()) return;
                const block = document.createElement('div');
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent()) return;
                block.innerHTML = rendered;
                block.querySelectorAll('.typst-error').forEach(el => markRendererOwned(el, 'error-node'));
                const fence = placeholder.closest('pre');
                if (fence) {
                    copySourceRange(fence, block);
                    fence.replaceWith(block);
                } else {
                    placeholder.replaceWith(block);
                }
                onDiagramMounted?.(block);
            } catch {
                if (!isCurrent()) return;
                logToSwift('JS Typst render error');
                placeholder.innerHTML = `<div class="typst-math-block typst-error">
                    <div class="typst-error-title">${rendererLabels().typstRenderError}</div>
                    <pre class="typst-error-source">${escapeHtml(source)}</pre>
                </div>`;
                const errNode = placeholder.querySelector('.typst-error');
                if (errNode) markRendererOwned(errNode, 'error-node');
            }
        }
    } catch {
        logToSwift('JS Error loading typst-renderer');
        if (isCurrent()) {
            outputDiv.querySelectorAll('.typst-placeholder').forEach(block => {
                block.classList.add('typst-error', 'module-load-error');
                markRendererOwned(block, 'error-node');
            });
        }
    }
}
