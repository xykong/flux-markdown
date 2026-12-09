import { queryRoots, waitForSafeCommit } from './follow-file';
import { escapeHtml } from './frontmatter';
import { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';
import { rendererLabels } from './renderer-strings';
import { sanitizeDiagramHTML } from './safe-html';

let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;
let graphvizInstance: { dot: (src: string) => string } | null = null;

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
    logToSwift: (msg: string) => void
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
            const code = div.textContent || '';
            const processedCode = preprocessMermaidNewlines(
                preprocessMermaidGanttTaskColons(code)
            );
            const id = div.id || `mermaid-${Date.now()}`;
            try {
                const { svg } = await mermaid.render(id + '-svg', processedCode);
                if (!isCurrent()) return;
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                div.innerHTML = sanitizeDiagramHTML(svg);
            } catch (renderErr: unknown) {
                if (!isCurrent()) return;
                const errorMessage = renderErr instanceof Error ? renderErr.message : String(renderErr);
                logToSwift(`JS Mermaid render error for ${id}: ${errorMessage}`);
                div.innerHTML = `<div class="mermaid-error">
                    <div class="mermaid-error-title">${rendererLabels().mermaidSyntaxError}</div>
                    <pre class="mermaid-error-message">${escapeHtml(errorMessage)}</pre>
                    <details class="mermaid-error-details"><summary>${rendererLabels().showSourceCode}</summary>
                    <pre class="mermaid-error-source">${escapeHtml(code)}</pre></details>
                </div>`;
            }
        }
    } catch (err) {
        logToSwift('JS Error loading/running mermaid: ' + err);
        if (isCurrent()) {
            outputDiv.querySelectorAll('.mermaid').forEach(block => block.classList.add('mermaid-error', 'module-load-error'));
        }
    }
}

export async function renderVegaDiagrams(
    roots: readonly Element[],
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void
): Promise<void> {
    const vegaBlocks = queryRoots(roots, 'pre.hljs code.language-vega, pre.hljs code.language-vega-lite');
    if (vegaBlocks.length === 0) return;

    const needsVegaLite = vegaBlocks.some(block => block.classList.contains('language-vega-lite'));
    let vegaModule: typeof import('vega') | null = null;
    let vegaLiteModule: typeof import('vega-lite') | null = null;
    try {
        if (needsVegaLite) {
            [vegaModule, vegaLiteModule] = await Promise.all([import('vega'), import('vega-lite')]);
        } else {
            vegaModule = await import('vega');
        }
        if (!isCurrent()) return;
    } catch (err) {
        logToSwift('[Vega] Failed to load modules: ' + err);
        if (isCurrent()) vegaBlocks.forEach(block => block.parentElement?.classList.add('vega-error', 'module-load-error'));
        return;
    }

    for (const block of vegaBlocks) {
        const pre = block.parentElement;
        if (!pre) continue;
        const isVegaLite = block.classList.contains('language-vega-lite');
        const src = block.textContent || '';
        try {
            const rawSpec = JSON.parse(src);
            const vegaSpec = isVegaLite ? vegaLiteModule!.compile(rawSpec).spec : rawSpec;
            const isDark = theme === 'dark';
            if (!vegaSpec.config) vegaSpec.config = {};
            vegaSpec.config.background = isDark ? '#0d1117' : '#ffffff';
            const runtime = vegaModule!.parse(vegaSpec);
            const view = new vegaModule!.View(runtime, { renderer: 'svg' });
            let svgStr: string;
            try { svgStr = await view.toSVG(); } finally { view.finalize(); }
            if (!isCurrent()) return;
            const wrapper = document.createElement('div');
            wrapper.className = 'vega-diagram';
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
        } catch (err: unknown) {
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(`[Vega] Render error: ${msg}`);
            const errDiv = document.createElement('div');
            errDiv.className = 'vega-error';
            errDiv.textContent = `Vega error: ${msg}`;
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

export async function renderGraphvizDiagrams(
    roots: readonly Element[],
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void
): Promise<void> {
    const dotBlocks = queryRoots(roots, 'pre.hljs code.language-dot, pre.hljs code.language-graphviz');
    if (dotBlocks.length === 0) return;

    if (!graphvizInstance) {
        try {
            const { Graphviz } = await import('@hpcc-js/wasm-graphviz');
            if (!isCurrent()) return;
            graphvizInstance = await Graphviz.load() as unknown as { dot: (src: string) => string };
            if (!isCurrent()) return;
        } catch (err) {
            logToSwift('[Graphviz] Failed to load module: ' + err);
            if (isCurrent()) dotBlocks.forEach(block => block.parentElement?.classList.add('graphviz-error', 'module-load-error'));
            return;
        }
    }

    for (const block of dotBlocks) {
        const pre = block.parentElement;
        if (!pre) continue;
        const src = (block.textContent || '').trim();
        if (!src) {
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${rendererLabels().emptyGraphvizSource}`;
            pre.insertAdjacentElement('afterend', errDiv);
            continue;
        }
        try {
            const svgStr = graphvizInstance.dot(src);
            const wrapper = document.createElement('div');
            wrapper.className = 'graphviz-diagram';
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
        } catch (err: unknown) {
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(`[Graphviz] Render error: ${msg}`);
            const errDiv = document.createElement('div');
            errDiv.className = 'graphviz-error';
            errDiv.textContent = `${rendererLabels().graphvizError}: ${msg}`;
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
    logToSwift: (msg: string) => void
): Promise<void> {
    const typstPlaceholders = queryRoots(roots, '.typst-placeholder');
    if (typstPlaceholders.length === 0) return;

    try {
        const { renderTypstBlock } = await import('./typst-renderer');
        if (!isCurrent()) return;
        for (const placeholder of typstPlaceholders) {
            // HTML parser already decodes attribute entities; do not double-decode.
            const source = placeholder.getAttribute('data-typst-source') || '';
            try {
                const rendered = await renderTypstBlock(source, context, outputDiv, isCurrent);
                if (!isCurrent()) return;
                const block = document.createElement('div');
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                block.innerHTML = rendered;
                const fence = placeholder.closest('pre');
                if (fence) {
                    copySourceRange(fence, block);
                    fence.replaceWith(block);
                } else {
                    placeholder.replaceWith(block);
                }
            } catch (err) {
                if (!isCurrent()) return;
                logToSwift(`JS Typst render error: ${err}`);
                placeholder.innerHTML = `<div class="typst-math-block typst-error">
                    <div class="typst-error-title">${rendererLabels().typstRenderError}</div>
                    <pre class="typst-error-source">${escapeHtml(source)}</pre>
                </div>`;
            }
        }
    } catch (err) {
        logToSwift('JS Error loading typst-renderer: ' + err);
        if (isCurrent()) {
            outputDiv.querySelectorAll('.typst-placeholder').forEach(block => block.classList.add('typst-error', 'module-load-error'));
        }
    }
}
