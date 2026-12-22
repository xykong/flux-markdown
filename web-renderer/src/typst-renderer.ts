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

/**
 * Rejects dangling binary fraction operators (`/`) missing a right-hand operand outside
 * strings, comments, and escaped `\/` so tex2typst 0.6.2 never silently drops `/` (W6-03).
 */
function validateTypstMathForTranspile(typstCode: string): void {
    const len = typstCode.length;
    let i = 0;
    let inString = false;
    let blockCommentDepth = 0;
    const skipTrivia = (pos: number): number => {
        let p = pos;
        while (p < len) {
            const ch = typstCode[p];
            if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n') { p++; continue; }
            if (ch === '/' && typstCode[p + 1] === '/') {
                p += 2;
                while (p < len && typstCode[p] !== '\n' && typstCode[p] !== '\r') p++;
                continue;
            }
            if (ch === '/' && typstCode[p + 1] === '*') {
                p += 2;
                let depth = 1;
                while (p < len && depth > 0) {
                    if (typstCode[p] === '/' && typstCode[p + 1] === '*') { depth++; p += 2; }
                    else if (typstCode[p] === '*' && typstCode[p + 1] === '/') { depth--; p += 2; }
                    else p++;
                }
                continue;
            }
            break;
        }
        return p;
    };

    while (i < len) {
        const ch = typstCode[i];
        if (blockCommentDepth > 0) {
            if (ch === '/' && typstCode[i + 1] === '*') { blockCommentDepth++; i += 2; continue; }
            if (ch === '*' && typstCode[i + 1] === '/') { blockCommentDepth--; i += 2; continue; }
            i++;
            continue;
        }
        if (inString) {
            if (ch === '\\') { i += 2; continue; }
            if (ch === '"') inString = false;
            i++;
            continue;
        }
        if (ch === '/' && typstCode[i + 1] === '/') {
            i += 2;
            while (i < len && typstCode[i] !== '\n' && typstCode[i] !== '\r') i++;
            continue;
        }
        if (ch === '/' && typstCode[i + 1] === '*') {
            blockCommentDepth = 1;
            i += 2;
            continue;
        }
        if (ch === '"') { inString = true; i++; continue; }
        if (ch === '\\') {
            // In Typst math, `\/` is an escaped literal slash (not a fraction operator), while `\\` is escaped backslash.
            i += 2;
            continue;
        }
        if (ch === '/') {
            const nextPos = skipTrivia(i + 1);
            const nextCh = nextPos < len ? typstCode[nextPos] : '';
            if (!nextCh || nextCh === ')' || nextCh === ']' || nextCh === '}' ||
                nextCh === ',' || nextCh === ';' || nextCh === '&' || nextCh === '/' || nextCh === '=') {
                throw new Error('Typst syntax error: expected expression after /');
            }
            if (nextCh === '\\' && (nextPos + 1 >= len || /\s/.test(typstCode[nextPos + 1]))) {
                throw new Error('Typst syntax error: expected expression after /');
            }
        }
        i++;
    }
}

export function transpileTypstToLatex(typstCode: string): string {
    validateTypstMathForTranspile(typstCode);
    return typst2tex(typstCode, { blockMathMode: true });
}

function formatTypstError(typstCode: string, err: unknown): string {
    return `<div class="typst-math-block typst-error">
            <div class="typst-error-title">${rendererLabels().typstRenderError}</div>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
        </div>`;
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
            if (err instanceof Error && err.name === 'TypstCompileError') {
                return formatTypstError(typstCode, err);
            }
            // Fallback to transpilation ONLY when WASM runtime/module fails to load
            window.webkit?.messageHandlers.logger?.postMessage('Typst native fallback');
        }
    }
    try {
        const html = await renderTypstViaTranspilation(typstCode, host, isCurrent);
        if (!isCurrent()) return '';
        return `<div class="typst-math-block typst-transpiled">${html}</div>`;
    } catch (err) {
        return formatTypstError(typstCode, err);
    }
}

function escapeHtml(value: string): string {
    return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
