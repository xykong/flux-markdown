import { rendererLabels } from './renderer-strings';
import { typst2tex } from 'tex2typst';

/**
 * Typst math rendering module.
 *
 * Two-tier architecture:
 * - QuickLook/Finder: transpile Typst→LaTeX via tex2typst, render with MathJax 4 SVG
 * - Host App: compile Typst→SVG via typst.ts WASM (lazy-loaded via typst-native.ts)
 */

let typstTranspileCounter = 0;

export function transpileTypstToLatex(typstCode: string): string {
    return typst2tex(typstCode, { blockMathMode: true });
}

function ensureMathStylesheet(css: string): void {
    if (!css) return;
    let style = document.getElementById('flux-math-styles');
    if (!style) {
        style = document.createElement('style');
        style.id = 'flux-math-styles';
        document.head.appendChild(style);
    }
    if (!style.textContent) {
        style.textContent = css;
    }
}

/**
 * Render a Typst math block using transpilation → MathJax 4 SVG.
 * Used in QuickLook/Finder context without requiring Typst WASM or KaTeX fonts.
 */
export async function renderTypstViaTranspilation(
    typstCode: string,
    host?: HTMLElement,
    isCurrent: () => boolean = () => true
): Promise<string> {
    const latex = transpileTypstToLatex(typstCode);
    const { renderMathSources } = await import('./math-engine');
    if (!isCurrent()) return '';
    const id = `typst-transpile-${++typstTranspileCounter}`;
    const result = await renderMathSources(
        [{ id, kind: 'tex', raw: typstCode, payload: latex, display: true, firstLine: 1, lastLine: 1 }],
        `typst-${typstTranspileCounter}`,
        host,
        isCurrent
    );
    if (!isCurrent()) return '';
    ensureMathStylesheet(result.css);
    if (result.errors.length > 0) {
        throw new Error(`MathJax failed to render transpiled Typst (${result.errors[0].code})`);
    }
    return result.items[0]?.html || '';
}

/**
 * Render a Typst math block natively to SVG via WASM (lazy-loaded).
 */
export async function renderTypstViaNative(typstCode: string): Promise<string> {
    const { renderTypstViaNative: renderNative } = await import('./typst-native');
    return renderNative(typstCode);
}

/**
 * Render a Typst math block. Strategy depends on context:
 * - context === "app" → native WASM (high fidelity)
 * - otherwise → transpilation to MathJax 4 SVG (lightweight, zero Typst WASM)
 *
 * Output is already sanitized by the appropriate math/diagram sanitizer.
 * Falls back to transpilation if WASM fails.
 */
export async function renderTypstBlock(
    typstCode: string,
    context: string,
    host?: HTMLElement,
    isCurrent: () => boolean = () => true
): Promise<string> {
    if (context === 'app') {
        try {
            return await renderTypstViaNative(typstCode);
        } catch (err) {
            // Fallback to transpilation if WASM fails to load
            window.webkit?.messageHandlers.logger?.postMessage('Typst native fallback: ' + String(err));
        }
    }
    try {
        const html = await renderTypstViaTranspilation(typstCode, host, isCurrent);
        if (!isCurrent()) return '';
        return `<div class="typst-math-block typst-transpiled">${html}</div>`;
    } catch (err) {
        return `<div class="typst-math-block typst-error">
            <div class="typst-error-title">${rendererLabels().typstRenderError}</div>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
        </div>`;
    }
}

function escapeHtml(value: string): string {
    return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
