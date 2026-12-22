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
 * Single lexical pass over Typst math input before `tex2typst` transpilation (W6-03, W7-02):
 * - Strips nested block comments and line comments into whitespace while preserving line breaks
 *   so comments are never misinterpreted as division/multiplication operators by `tex2typst`.
 * - Rejects unclosed string literals and unclosed block comments.
 * - Rejects dangling binary fraction operators (`/`) missing a right-hand operand outside
 *   strings, comments, and escaped `\/`.
 */
function prepareTypstMathForTranspile(typstCode: string): string {
    const len = typstCode.length;
    const out: string[] = [];
    let i = 0;
    let inString = false;
    let blockCommentDepth = 0;

    while (i < len) {
        const ch = typstCode[i];
        if (blockCommentDepth > 0) {
            if (ch === '/' && typstCode[i + 1] === '*') {
                blockCommentDepth++;
                out.push('  ');
                i += 2;
                continue;
            }
            if (ch === '*' && typstCode[i + 1] === '/') {
                blockCommentDepth--;
                out.push('  ');
                i += 2;
                continue;
            }
            if (ch === '\n' || ch === '\r') {
                out.push(ch);
            } else {
                out.push(' ');
            }
            i++;
            continue;
        }
        if (inString) {
            if (ch === '\\') {
                if (i + 1 >= len) {
                    throw new Error('Typst syntax error: unclosed string literal');
                }
                out.push(ch, typstCode[i + 1]);
                i += 2;
                continue;
            }
            out.push(ch);
            if (ch === '"') inString = false;
            i++;
            continue;
        }
        if (ch === '/' && typstCode[i + 1] === '/') {
            out.push(' ');
            i += 2;
            while (i < len && typstCode[i] !== '\n' && typstCode[i] !== '\r') i++;
            continue;
        }
        if (ch === '/' && typstCode[i + 1] === '*') {
            blockCommentDepth = 1;
            out.push(' ');
            i += 2;
            continue;
        }
        if (ch === '"') {
            inString = true;
            out.push(ch);
            i++;
            continue;
        }
        if (ch === '\\') {
            // In Typst math, `\/` is an escaped literal slash (not a fraction operator), while `\\` is escaped backslash.
            // Translate `\/` to a Typst string literal `"/"` so `typst2tex` emits `\text{/}` matching native Typst (W14-03).
            if (i + 1 < len) {
                if (typstCode[i + 1] === '/') {
                    out.push('"/"');
                } else {
                    out.push(ch, typstCode[i + 1]);
                }
                i += 2;
            } else {
                out.push(ch);
                i++;
            }
            continue;
        }
        out.push(ch);
        i++;
    }

    if (inString) {
        throw new Error('Typst syntax error: unclosed string literal');
    }
    if (blockCommentDepth > 0) {
        throw new Error('Typst syntax error: unclosed block comment');
    }

    const cleaned = out.join('');
    // Validate binary fraction operators on the comment-stripped stream.
    let k = 0;
    let str = false;
    while (k < cleaned.length) {
        const c = cleaned[k];
        if (str) {
            if (c === '\\') { k += 2; continue; }
            if (c === '"') str = false;
            k++;
            continue;
        }
        if (c === '"') { str = true; k++; continue; }
        if (c === '\\') { k += 2; continue; }
        if (c === '/') {
            let nextPos = k + 1;
            while (nextPos < cleaned.length && /\s/.test(cleaned[nextPos])) nextPos++;
            const nextCh = nextPos < cleaned.length ? cleaned[nextPos] : '';
            if (!nextCh || nextCh === ')' || nextCh === ']' || nextCh === '}' ||
                nextCh === ',' || nextCh === ';' || nextCh === '&' || nextCh === '/' || nextCh === '=') {
                throw new Error('Typst syntax error: expected expression after /');
            }
            if (nextCh === '\\' && (nextPos + 1 >= cleaned.length || /\s/.test(cleaned[nextPos + 1]))) {
                throw new Error('Typst syntax error: expected expression after /');
            }
        }
        k++;
    }
    return cleaned;
}

export function transpileTypstToLatex(typstCode: string): string {
    const cleaned = prepareTypstMathForTranspile(typstCode);
    return typst2tex(cleaned, { blockMathMode: true });
}

function formatTypstError(typstCode: string, err: unknown): string {
    const lbl = rendererLabels();
    return `<div class="typst-math-block typst-error">
            <div class="typst-error-title">${lbl.typstRenderError}</div>
            <details class="typst-error-details"><summary>${lbl.technicalDetails}</summary>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            </details>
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
export async function renderTypstViaNative(
    typstCode: string,
    isCurrent: () => boolean = () => true,
    signal?: AbortSignal
): Promise<string> {
    if (!isCurrent() || signal?.aborted) return '';
    const { renderTypstViaNative: renderNative } = await import('./typst-native');
    if (!isCurrent() || signal?.aborted) return '';
    return renderNative(typstCode, isCurrent, signal);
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
    isCurrent: () => boolean = () => true,
    signal?: AbortSignal
): Promise<string> {
    if (!isCurrent() || signal?.aborted) return '';
    if (context === 'app') {
        try {
            const nativeHtml = await renderTypstViaNative(typstCode, isCurrent, signal);
            if (!isCurrent() || signal?.aborted) return '';
            return nativeHtml;
        } catch (err) {
            if (!isCurrent() || signal?.aborted) return '';
            if (err instanceof Error && err.name === 'TypstCompileError') {
                return formatTypstError(typstCode, err);
            }
            // Fallback to transpilation ONLY when WASM runtime/module fails to load.
            // Never let a throwing logger bridge abort the fallback (W10-23).
            try {
                window.webkit?.messageHandlers.logger?.postMessage('Typst native fallback');
            } catch { /* ignore */ }
        }
    }
    if (!isCurrent() || signal?.aborted) return '';
    try {
        const html = await renderTypstViaTranspilation(typstCode, host, isCurrent);
        if (!isCurrent()) return '';
        return `<div class="typst-math-block typst-transpiled">${html}</div>`;
    } catch (err) {
        if (!isCurrent()) return '';
        return formatTypstError(typstCode, err);
    }
}

function escapeHtml(value: string): string {
    return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
