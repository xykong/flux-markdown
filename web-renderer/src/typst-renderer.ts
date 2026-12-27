import { rendererLabels } from './renderer-strings';
import { symbolMap, typst2tex } from 'tex2typst';
import { ensureMathStylesheet } from './math-styles';

const SUPPORTED_TYPST_SYMBOL_NAMES: ReadonlySet<string> = (() => {
    const names = new Set<string>();
    if (symbolMap && typeof symbolMap.values === 'function') {
        for (const val of symbolMap.values()) {
            if (typeof val === 'string' && /^[A-Za-z][A-Za-z0-9.]*$/.test(val)) {
                names.add(val);
            }
        }
    }
    // Common Typst dotted symbol forms supported directly by tex2typst's typst2tex translator (WR-12).
    for (const extra of [
        'arrow.r', 'arrow.l', 'arrow.t', 'arrow.b', 'arrow.l.r', 'arrow.r.double', 'arrow.l.double', 'arrow.l.r.double',
        'eq.not', 'in.not', 'lt.eq', 'gt.eq', 'plus.minus', 'minus.plus', 'dot.op', 'subset.eq', 'supset.eq',
        'dots.h', 'dots.c', 'dots.v', 'dots.down', 'infinity', 'emptyset',
    ]) {
        names.add(extra);
    }
    return names;
})();

function isSupportedQualifiedTypstSymbol(symName: string): boolean {
    if (!SUPPORTED_TYPST_SYMBOL_NAMES.has(symName)) return false;
    try {
        const probe = typst2tex(symName, { blockMathMode: true }).trim();
        if (!probe || probe.includes('\\#')) return false;
        // Reject pass-through unresolved dotted commands like `\planck.reduce`.
        if (/\\[A-Za-z]+\.[A-Za-z]/.test(probe)) return false;
        return true;
    } catch {
        return false;
    }
}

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
function makeUniquePlaceholderPrefix(source: string): string {
    let prefix = 'FLUXTYPSTSTR';
    while (source.includes(prefix)) {
        prefix += 'X';
    }
    return prefix;
}

function escapeLatexTextLiteral(raw: string): string {
    let out = '';
    for (let i = 0; i < raw.length; i++) {
        const ch = raw[i];
        switch (ch) {
            case '\\': out += '\\textbackslash{}'; break;
            case '{': out += '\\{'; break;
            case '}': out += '\\}'; break;
            case '%': out += '\\%'; break;
            case '_': out += '\\_'; break;
            case '&': out += '\\&'; break;
            case '#': out += '\\#'; break;
            case '$': out += '\\$'; break;
            case '^': out += '\\textasciicircum{}'; break;
            case '~': out += '\\textasciitilde{}'; break;
            default: out += ch; break;
        }
    }
    return out;
}

/**
 * Single lexical pass over Typst math input before `tex2typst` transpilation (W6-03, W7-02, W15-03, W15-04):
 * - Strips nested block comments and line comments into whitespace while preserving line breaks.
 * - Rejects unclosed string literals and unclosed block comments.
 * - Tokenizes quoted string literals (and escaped `\/`) into collision-free alphanumeric placeholders
 *   so `%`, `_`, `&`, `#`, `$`, `{`, `}`, `^`, `~`, `\` and escaped quotes survive `typst2tex` -> MathJax
 *   as escaped `\text{...}` literals without dropping characters or throwing TeX syntax errors (W15-04).
 * - Maps bare Typst similarity relation `~` (outside strings, comments, escapes, and `~>`/`<~` arrows)
 *   to `∼` (U+223C) so MathJax renders the similarity operator rather than a TeX NBSP (W15-03).
 * - Rejects dangling binary fraction operators (`/`) missing a right-hand operand.
 */
function prepareTypstMathForTranspile(typstCode: string): { cleaned: string; literals: Map<string, string> } {
    const len = typstCode.length;
    const out: string[] = [];
    const literals = new Map<string, string>();
    const prefix = makeUniquePlaceholderPrefix(typstCode);
    const emitLiteralToken = (decoded: string): void => {
        const token = `${prefix}${literals.size}Z`;
        literals.set(token, decoded);
        out.push(`"${token}"`);
    };

    let i = 0;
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
            i++;
            let decoded = '';
            let closed = false;
            while (i < len) {
                const sc = typstCode[i];
                if (sc === '\\') {
                    if (i + 1 >= len) {
                        throw new Error('Typst syntax error: unclosed string literal');
                    }
                    const next = typstCode[i + 1];
                    if (next === '"') { decoded += '"'; i += 2; }
                    else if (next === '\\') { decoded += '\\'; i += 2; }
                    else if (next === 'n' || next === 'r' || next === 't') { decoded += ' '; i += 2; }
                    else if (next === 'u' && typstCode[i + 2] === '{') {
                        const closeBrace = typstCode.indexOf('}', i + 3);
                        if (closeBrace > i + 3) {
                            const hex = typstCode.slice(i + 3, closeBrace);
                            const cp = /^[0-9a-fA-F]{1,6}$/.test(hex) ? parseInt(hex, 16) : NaN;
                            if (Number.isInteger(cp) && cp >= 0 && cp <= 0x10FFFF) {
                                decoded += String.fromCodePoint(cp);
                                i = closeBrace + 1;
                                continue;
                            }
                        }
                        decoded += '\\' + next;
                        i += 2;
                    } else {
                        // Preserve literal backslash for unrecognized Typst string escapes (e.g. "C:\Users", "\alpha")
                        // matching native Typst before LaTeX text escaping (W29-11).
                        decoded += '\\' + next;
                        i += 2;
                    }
                    continue;
                }
                if (sc === '"') {
                    closed = true;
                    i++;
                    break;
                }
                decoded += sc;
                i++;
            }
            if (!closed) {
                throw new Error('Typst syntax error: unclosed string literal');
            }
            emitLiteralToken(decoded);
            continue;
        }
        if (ch === '\\') {
            // In Typst math, `\` followed by whitespace or EOF is a line break (`\\` in LaTeX),
            // while `\` followed by ASCII punctuation (`\/`, `\~`, `\*`, `\%`, `\\`, etc.) is an
            // escaped literal character. Protect punctuation escapes unsupported by `tex2typst`
            // via literal placeholders so they reach MathJax as escaped `\text{...}` (R43 F-14).
            if (i + 1 < len) {
                const next = typstCode[i + 1];
                if (/\s/.test(next) || next === '#' || next === '$' || next === '&' || next === '_') {
                    out.push(ch, next);
                } else if (/[!-/:-@[-`{-~]/.test(next)) {
                    emitLiteralToken(next);
                } else {
                    out.push(ch, next);
                }
                i += 2;
            } else {
                out.push(ch);
                i++;
            }
            continue;
        }
        // R43 F-13: Map Typst double map arrow shorthand `|=>` (`sym.arrow.r.double.bar`, U+2907)
        // outside strings, comments, and escapes so MathJax does not fail on undefined `\Mapsto`.
        if (ch === '|' && typstCode.startsWith('|=>', i)) {
            out.push('⤇');
            i += 3;
            continue;
        }
        // F-06: Match complete Typst squiggly arrow shorthands longest-first outside strings,
        // comments, and escapes, mapping directly to verified MathJax-supported Unicode operators
        // (`⟿`, `⬳`, `⇜`, `⇝`) before translating bare Typst similarity `~` to `∼` (U+223C).
        if (ch === '<') {
            if (typstCode.startsWith('<~~', i)) {
                out.push('⬳');
                i += 3;
                continue;
            }
            if (typstCode.startsWith('<~', i)) {
                out.push('⇜');
                i += 2;
                continue;
            }
        }
        if (ch === '~') {
            if (typstCode.startsWith('~~>', i)) {
                out.push('⟿');
                i += 3;
                continue;
            }
            if (typstCode.startsWith('~>', i)) {
                out.push('⇝');
                i += 2;
                continue;
            }
            out.push('∼');
            i++;
            continue;
        }
        out.push(ch);
        i++;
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
    return { cleaned, literals };
}

const TYPST_DELIMITER_CALLS: Record<string, [string, string]> = {
    norm: ['\\left\\lVert', '\\right\\rVert'],
    abs: ['\\left\\lvert', '\\right\\rvert'],
    round: ['\\left\\lfloor', '\\right\\rceil'],
    floor: ['\\left\\lfloor', '\\right\\rfloor'],
    ceil: ['\\left\\lceil', '\\right\\rceil'],
};

function makeUniqueTokenPrefix(source: string, base: string): string {
    let prefix = base;
    while (source.includes(prefix)) {
        prefix += 'X';
    }
    return prefix;
}

/**
 * Rewrites balanced Typst delimiter function calls (`norm(x)`, `abs(x)`, `round(x)`, `floor(x)`,
 * `ceil(x)`, and `math.*` qualified forms) into collision-free quoted placeholders whose inner
 * expressions are recursively transpiled so `tex2typst` neither drops norm bars nor emits
 * unsupported `\abs`/`\round` TeX macros (W18-01).
 */
function transpilePreparedTypst(cleaned: string): string {
    const callPrefix = makeUniqueTokenPrefix(cleaned, 'FLUXTYPSTCALL');
    const replacements = new Map<string, string>();
    const out: string[] = [];
    const len = cleaned.length;
    let i = 0;

    while (i < len) {
        const ch = cleaned[i];
        if (ch === '"') {
            let j = i + 1;
            while (j < len) {
                if (cleaned[j] === '\\') { j += 2; continue; }
                if (cleaned[j] === '"') { j++; break; }
                j++;
            }
            out.push(cleaned.slice(i, j));
            i = j;
            continue;
        }
        if (ch === '\\') {
            out.push(cleaned.slice(i, Math.min(len, i + 2)));
            i += 2;
            continue;
        }
        if (ch === '#') {
            // WR-12: Handle qualified Typst symbol expressions (`#sym.alpha`, `#sym.arrow.r`, etc.)
            // outside strings and comments, and fail explicitly on unsupported `#...` evaluation
            // syntax instead of letting `typst2tex` emit literal `\#...` program text.
            if (cleaned.startsWith('#sym.', i)) {
                let symEnd = i + 5;
                while (symEnd < len && /[A-Za-z0-9.]/.test(cleaned[symEnd])) symEnd++;
                const symName = cleaned.slice(i + 5, symEnd);
                if (symName && !symName.endsWith('.') && !symName.includes('..') && isSupportedQualifiedTypstSymbol(symName)) {
                    const prevOut = out.length > 0 ? out[out.length - 1] : '';
                    const needLeadSpace = prevOut.length > 0 && /[A-Za-z0-9]$/.test(prevOut);
                    const nextCh = symEnd < len ? cleaned[symEnd] : '';
                    const needTrailSpace = nextCh !== '' && /[A-Za-z0-9]/.test(nextCh);
                    out.push(`${needLeadSpace ? ' ' : ''}${symName}${needTrailSpace ? ' ' : ''}`);
                    i = symEnd;
                    continue;
                }
                throw new Error(`Typst transpilation does not support symbol expression #sym.${symName}`);
            }
            throw new Error('Typst transpilation does not support scripting or evaluation syntax starting with #');
        }
        if (/[A-Za-z]/.test(ch)) {
            const prevCh = i > 0 ? cleaned[i - 1] : '';
            // WR-05 & WR-01: In Typst math, `_` is the subscript attachment operator (not an
            // identifier char), and a standalone numeric coefficient (`2norm(x)`, `1.5abs(x)`,
            // `x^2norm(y)`) ends before a letter, while an alphanumeric identifier (`xnorm(y)`,
            // `x2norm(y)`) continues through digits.
            let isNumericAtomBoundary = false;
            if (prevCh && /[0-9]/.test(prevCh)) {
                let p = i - 1;
                while (p >= 0 && /[0-9]/.test(cleaned[p])) p--;
                if (p >= 0 && cleaned[p] === '.') {
                    if (p > 0 && /[0-9]/.test(cleaned[p - 1])) {
                        p--;
                        while (p >= 0 && /[0-9]/.test(cleaned[p])) p--;
                    } else {
                        const beforeDot = p > 0 ? cleaned[p - 1] : '';
                        if (!beforeDot || !/[A-Za-z0-9.\\]/.test(beforeDot)) {
                            p--;
                        }
                    }
                }
                const beforeNum = p >= 0 ? cleaned[p] : '';
                isNumericAtomBoundary = !beforeNum || !/[A-Za-z.\\]/.test(beforeNum);
            }
            const identBoundaryOk = !prevCh || !/[A-Za-z0-9.\\]/.test(prevCh) || isNumericAtomBoundary;
            if (identBoundaryOk) {
                if (cleaned.startsWith('sym.', i)) {
                    let symEnd = i + 4;
                    while (symEnd < len && /[A-Za-z0-9.]/.test(cleaned[symEnd])) symEnd++;
                    const symName = cleaned.slice(i + 4, symEnd);
                    if (symName && !symName.endsWith('.') && !symName.includes('..') && isSupportedQualifiedTypstSymbol(symName)) {
                        const prevOut = out.length > 0 ? out[out.length - 1] : '';
                        const needLeadSpace = prevOut.length > 0 && /[A-Za-z0-9]$/.test(prevOut);
                        const nextCh = symEnd < len ? cleaned[symEnd] : '';
                        const needTrailSpace = nextCh !== '' && /[A-Za-z0-9]/.test(nextCh);
                        out.push(`${needLeadSpace ? ' ' : ''}${symName}${needTrailSpace ? ' ' : ''}`);
                        i = symEnd;
                        continue;
                    }
                }
                let nameStart = i;
                let qualified = false;
                if (cleaned.startsWith('math.', i)) {
                    nameStart = i + 5;
                    qualified = true;
                }
                let nameEnd = nameStart;
                while (nameEnd < len && /[A-Za-z0-9]/.test(cleaned[nameEnd])) nameEnd++;
                const fnName = cleaned.slice(nameStart, nameEnd);
                const delims = Object.prototype.hasOwnProperty.call(TYPST_DELIMITER_CALLS, fnName)
                    ? TYPST_DELIMITER_CALLS[fnName]
                    : undefined;
                if (delims && nameEnd < len && cleaned[nameEnd] === '(') {
                    // Parse balanced argument list starting at `nameEnd`.
                    let depthParen = 0;
                    let depthBracket = 0;
                    let depthBrace = 0;
                    let inStr = false;
                    let hasTopLevelComma = false;
                    let closeIdx = -1;
                    for (let p = nameEnd; p < len; p++) {
                        const c = cleaned[p];
                        if (inStr) {
                            if (c === '\\') { p++; continue; }
                            if (c === '"') inStr = false;
                            continue;
                        }
                        if (c === '"') { inStr = true; continue; }
                        if (c === '\\') { p++; continue; }
                        if (c === '(') depthParen++;
                        else if (c === ')') {
                            depthParen--;
                            if (depthParen === 0 && depthBracket === 0 && depthBrace === 0) {
                                closeIdx = p;
                                break;
                            }
                        } else if (c === '[') depthBracket++;
                        else if (c === ']' && depthBracket > 0) depthBracket--;
                        else if (c === '{') depthBrace++;
                        else if (c === '}' && depthBrace > 0) depthBrace--;
                        else if (c === ',' && depthParen === 1 && depthBracket === 0 && depthBrace === 0) {
                            hasTopLevelComma = true;
                        }
                    }
                    if (closeIdx < 0) {
                        throw new Error(`Typst syntax error: unclosed ${qualified ? 'math.' : ''}${fnName}(...) call`);
                    }
                    const innerRaw = cleaned.slice(nameEnd + 1, closeIdx);
                    if (!innerRaw.trim()) {
                        throw new Error(`Typst syntax error: empty ${qualified ? 'math.' : ''}${fnName}() argument`);
                    }
                    if (hasTopLevelComma) {
                        throw new Error(`Typst transpilation does not support multi-argument ${qualified ? 'math.' : ''}${fnName}(...) calls`);
                    }
                    const innerTex = transpilePreparedTypst(innerRaw).trim();
                    const token = `${callPrefix}${replacements.size}Z`;
                    const [leftDelim, rightDelim] = delims;
                    replacements.set(token, `{${leftDelim} ${innerTex} ${rightDelim}}`);
                    out.push(`"${token}"`);
                    i = closeIdx + 1;
                    continue;
                }
            }
            // Advance past the rest of this identifier (excluding `_` which starts a subscript)
            // so substrings inside identifiers (e.g. `xnorm(x)`) never match.
            let idEnd = i + 1;
            while (idEnd < len && /[A-Za-z0-9]/.test(cleaned[idEnd])) idEnd++;
            out.push(cleaned.slice(i, idEnd));
            i = idEnd;
            continue;
        }
        out.push(ch);
        i++;
    }

    let tex = typst2tex(out.join(''), { blockMathMode: true });
    if (replacements.size > 0) {
        const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        const replacementMap = new Map<string, string>();
        const patterns: string[] = [];
        for (const [token, replacement] of replacements) {
            replacementMap.set(`\\text{${token}}`, replacement);
            replacementMap.set(token, replacement);
            patterns.push(escapeRe(`\\text{${token}}`), escapeRe(token));
        }
        patterns.sort((a, b) => b.length - a.length);
        const seenTokens = new Set<string>();
        const tokenRe = new RegExp(patterns.join('|'), 'g');
        tex = tex.replace(tokenRe, match => {
            const rawToken = match.startsWith('\\text{') && match.endsWith('}')
                ? match.slice(6, -1)
                : match;
            seenTokens.add(rawToken);
            return replacementMap.get(match) ?? match;
        });
        for (const [token] of replacements) {
            if (!seenTokens.has(token)) {
                throw new Error('Typst transpilation lost delimiter placeholder');
            }
        }
    }
    return tex;
}

export function transpileTypstToLatex(typstCode: string): string {
    const { cleaned, literals } = prepareTypstMathForTranspile(typstCode);
    let tex = transpilePreparedTypst(cleaned);
    if (literals.size > 0) {
        // Restore all string-literal placeholders in ONE callback pass over the original transpiled
        // output so a decoded Unicode escape that spells a later placeholder is never re-replaced (W24-21).
        const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        const escapedMap = new Map<string, string>();
        const patterns: string[] = [];
        for (const [token, decoded] of literals) {
            escapedMap.set(token, escapeLatexTextLiteral(decoded));
            patterns.push(escapeRe(token));
        }
        patterns.sort((a, b) => b.length - a.length);
        const seenTokens = new Set<string>();
        const tokenRe = new RegExp(patterns.join('|'), 'g');
        tex = tex.replace(tokenRe, match => {
            seenTokens.add(match);
            return escapedMap.get(match) ?? match;
        });
        for (const token of literals.keys()) {
            if (!seenTokens.has(token)) {
                throw new Error('Typst transpilation lost string literal placeholder');
            }
        }
    }
    return tex;
}

function formatTypstError(typstCode: string, err: unknown): string {
    const lbl = rendererLabels();
    return `<div class="typst-math-block typst-error">
            <div class="typst-error-title">${escapeHtml(lbl.typstRenderError)}</div>
            <p class="typst-error-guidance">${escapeHtml(lbl.typstErrorGuidance)}</p>
            <details class="typst-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            </details>
        </div>`;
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
    ensureMathStylesheet(result.css, false);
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
                window.webkit?.messageHandlers?.logger?.postMessage('Typst native fallback');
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
