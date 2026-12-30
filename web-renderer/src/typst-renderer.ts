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
interface TypstTranspileLiteralContext {
    literals: Map<string, string>;
    escapedLiterals: Set<string>;
    consumedLiterals: Set<string>;
}

function prepareTypstMathForTranspile(typstCode: string): {
    cleaned: string;
    literals: Map<string, string>;
    escapedLiterals: Set<string>;
} {
    const len = typstCode.length;
    const out: string[] = [];
    const literals = new Map<string, string>();
    const escapedLiterals = new Set<string>();
    const prefix = makeUniquePlaceholderPrefix(typstCode);
    const emitLiteralToken = (decoded: string, fromPunctEscape = false): void => {
        const token = `${prefix}${literals.size}Z`;
        literals.set(token, decoded);
        if (fromPunctEscape) {
            escapedLiterals.add(token);
        }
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
            // R44 F-14: Decode unquoted Typst Unicode scalar escapes `\u{HEX}` outside strings
            // and comments, rejecting malformed or surrogate scalars cleanly (matching native Typst).
            if (typstCode[i + 1] === 'u' && typstCode[i + 2] === '{') {
                const closeBrace = typstCode.indexOf('}', i + 3);
                if (closeBrace <= i + 3) {
                    throw new Error('Typst syntax error: invalid Unicode escape');
                }
                const hex = typstCode.slice(i + 3, closeBrace);
                if (!/^[0-9a-fA-F]{1,6}$/.test(hex)) {
                    throw new Error('Typst syntax error: invalid Unicode escape');
                }
                const cp = parseInt(hex, 16);
                if (!Number.isInteger(cp) || cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
                    throw new Error('Typst syntax error: invalid Unicode scalar value');
                }
                const decoded = String.fromCodePoint(cp);
                if (cp < 0x80 && /[!-/:-@[-`{-~]/.test(decoded)) {
                    emitLiteralToken(decoded);
                } else {
                    out.push(decoded);
                }
                i = closeBrace + 1;
                continue;
            }
            // In Typst math, `\` followed by whitespace or EOF is a line break (`\\` in LaTeX),
            // while `\` followed by ASCII punctuation (`\/`, `\~`, `\*`, `\%`, `\\`, etc.) is an
            // escaped literal character. Protect punctuation escapes unsupported by `tex2typst`
            // via literal placeholders so they reach MathJax as escaped `\text{...}` (R43 F-14).
            if (i + 1 < len) {
                const next = typstCode[i + 1];
                if (/\s/.test(next) || next === '#' || next === '$' || next === '&' || next === '_') {
                    out.push(ch, next);
                } else if (/[!-/:-@[-`{-~]/.test(next)) {
                    emitLiteralToken(next, true);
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
        // R44 F-14: Separate `...` ellipses from directly adjacent identifiers/digits (`a...b`)
        // so `typst2tex` tokenizes them as `\dots` rather than an invalid macro name `\a...b`.
        if (ch === '.' && typstCode.startsWith('...', i)) {
            const prevOut = out.length > 0 ? out[out.length - 1] : '';
            const needLeadSpace = prevOut.length > 0 && /[A-Za-z0-9)\]}!]$/.test(prevOut);
            const afterDots = i + 3 < len ? typstCode[i + 3] : '';
            const needTrailSpace = afterDots !== '' && /[A-Za-z0-9(\[{]/.test(afterDots);
            out.push(`${needLeadSpace ? ' ' : ''}...${needTrailSpace ? ' ' : ''}`);
            i += 3;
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
    return { cleaned, literals, escapedLiterals };
}

const TYPST_DELIMITER_CALLS: Record<string, [string, string]> = {
    norm: ['\\left\\lVert', '\\right\\rVert'],
    abs: ['\\left\\lvert', '\\right\\rvert'],
    round: ['\\left\\lfloor', '\\right\\rceil'],
    floor: ['\\left\\lfloor', '\\right\\rfloor'],
    ceil: ['\\left\\lceil', '\\right\\rceil'],
};

const TYPST_LR_DELIM_TO_TEX: Array<[string, string]> = [
    ['bar.v.double', '\\|'],
    ['chevron.l', '\\langle'],
    ['chevron.r', '\\rangle'],
    ['angle.l', '\\langle'],
    ['angle.r', '\\rangle'],
    ['floor.l', '\\lfloor'],
    ['floor.r', '\\rfloor'],
    ['ceil.l', '\\lceil'],
    ['ceil.r', '\\rceil'],
    ['bar.v', '|'],
    ['||', '\\|'],
    ['\\{', '\\{'],
    ['\\}', '\\}'],
    ['\\|', '\\|'],
    ['\\(', '('],
    ['\\)', ')'],
    ['\\[', '['],
    ['\\]', ']'],
    ['(', '('],
    [')', ')'],
    ['[', '['],
    [']', ']'],
    ['{', '\\{'],
    ['}', '\\}'],
    ['|', '|'],
    ['⟨', '\\langle'],
    ['⟩', '\\rangle'],
    ['⌊', '\\lfloor'],
    ['⌋', '\\rfloor'],
    ['⌈', '\\lceil'],
    ['⌉', '\\rceil'],
    ['‖', '\\|'],
];

function isBalancedGrouping(text: string): boolean {
    let p = 0;
    let b = 0;
    let c = 0;
    let inStr = false;
    for (let i = 0; i < text.length; i++) {
        const ch = text[i];
        if (inStr) {
            if (ch === '\\') { i++; continue; }
            if (ch === '"') inStr = false;
            continue;
        }
        if (ch === '"') { inStr = true; continue; }
        if (ch === '\\') { i++; continue; }
        if (ch === '(') p++;
        else if (ch === ')') { if (--p < 0) return false; }
        else if (ch === '[') b++;
        else if (ch === ']') { if (--b < 0) return false; }
        else if (ch === '{') c++;
        else if (ch === '}') { if (--c < 0) return false; }
    }
    return !inStr && p === 0 && b === 0 && c === 0;
}

function splitTypstTopLevel(text: string, separator: ',' | ';'): string[] {
    const parts: string[] = [];
    let p = 0;
    let b = 0;
    let c = 0;
    let inStr = false;
    let start = 0;
    for (let i = 0; i < text.length; i++) {
        const ch = text[i];
        if (inStr) {
            if (ch === '\\') { i++; continue; }
            if (ch === '"') inStr = false;
            continue;
        }
        if (ch === '"') { inStr = true; continue; }
        if (ch === '\\') { i++; continue; }
        if (ch === '(') p++;
        else if (ch === ')') { if (p > 0) p--; }
        else if (ch === '[') b++;
        else if (ch === ']') { if (b > 0) b--; }
        else if (ch === '{') c++;
        else if (ch === '}') { if (c > 0) c--; }
        else if (ch === separator && p === 0 && b === 0 && c === 0) {
            parts.push(text.slice(start, i));
            start = i + 1;
        }
    }
    parts.push(text.slice(start));
    return parts;
}

interface EvaluatedTypstRelative {
    hasPct: boolean;
    totalPct: number;
    hasLen: boolean;
    totalPt: number;
    singleUnit: string | null;
    singleUnitTotal: number;
}

const TYPST_UNIT_TO_PT: Record<string, number> = {
    pt: 1,
    in: 72,
    cm: 72 / 2.54,
    mm: 72 / 25.4,
    em: 10,
    ex: 4.30554,
};

const TYPST_MAX_BY_UNIT: Record<string, number> = {
    pt: 180,
    em: 18,
    ex: 36,
    cm: 6,
    mm: 60,
    in: 2.5,
};

function formatTypstTexNumber(n: number): string {
    const rounded = Number(n.toFixed(3));
    return Object.is(rounded, -0) ? '0' : rounded.toString();
}

function evaluateTypstRelativeExpression(rawValue: string, label: string): EvaluatedTypstRelative {
    const trimmed = rawValue.trim();
    if (!trimmed) {
        throw new Error(`Typst syntax error: empty ${label} value`);
    }
    let expr = trimmed.startsWith('#') ? trimmed.slice(1).trim() : trimmed;
    if (expr.startsWith('(') && expr.endsWith(')') && isBalancedGrouping(expr.slice(1, -1))) {
        expr = expr.slice(1, -1).trim();
    }
    const fullExprRe = /^[+-]?\s*\d+(?:\.\d+)?(?:pt|em|ex|cm|mm|in|%)(?:\s*[+-]\s*\d+(?:\.\d+)?(?:pt|em|ex|cm|mm|in|%))*$/;
    if (!fullExprRe.test(expr)) {
        throw new Error(`Typst transpilation does not support ${label} expression: ${trimmed}`);
    }
    let hasPct = false;
    let totalPct = 0;
    let hasLen = false;
    let totalPt = 0;
    const lenUnits = new Set<string>();
    let singleUnitTotal = 0;

    const termScanner = /([+-]?)\s*(\d+(?:\.\d+)?)(pt|em|ex|cm|mm|in|%)/g;
    let m: RegExpExecArray | null;
    while ((m = termScanner.exec(expr)) !== null) {
        const sign = m[1] === '-' ? -1 : 1;
        const val = parseFloat(m[2]);
        const unit = m[3];
        if (!Number.isFinite(val)) {
            throw new Error(`Typst transpilation does not support ${label} expression: ${trimmed}`);
        }
        const signed = sign * val;
        if (unit === '%') {
            hasPct = true;
            totalPct += signed;
        } else {
            hasLen = true;
            lenUnits.add(unit);
            singleUnitTotal += signed;
            totalPt += signed * TYPST_UNIT_TO_PT[unit];
        }
    }

    return {
        hasPct,
        totalPct,
        hasLen,
        totalPt,
        singleUnit: lenUnits.size === 1 ? Array.from(lenUnits)[0] : null,
        singleUnitTotal,
    };
}

function buildTypstLrSizeStrut(rawSize: string): string {
    const evaluated = evaluateTypstRelativeExpression(rawSize, 'lr size');
    if (evaluated.hasLen && !evaluated.hasPct) {
        if (evaluated.singleUnit) {
            const unit = evaluated.singleUnit;
            const total = evaluated.singleUnitTotal;
            if (total > 0) {
                const clamped = Math.min(total, TYPST_MAX_BY_UNIT[unit] ?? 180);
                return `\\vphantom{\\rule[-${formatTypstTexNumber(clamped / 2)}${unit}]{0pt}{${formatTypstTexNumber(clamped)}${unit}}} `;
            }
            return '';
        }
        if (evaluated.totalPt > 0) {
            const clamped = Math.min(evaluated.totalPt, TYPST_MAX_BY_UNIT.pt);
            return `\\vphantom{\\rule[-${formatTypstTexNumber(clamped / 2)}pt]{0pt}{${formatTypstTexNumber(clamped)}pt}} `;
        }
        return '';
    }
    if (evaluated.hasPct && !evaluated.hasLen) {
        if (evaluated.totalPct > 100) {
            const heightEm = Math.min(TYPST_MAX_BY_UNIT.em, (evaluated.totalPct / 100) * 1.2);
            return `\\vphantom{\\rule[-${formatTypstTexNumber(heightEm / 2)}em]{0pt}{${formatTypstTexNumber(heightEm)}em}} `;
        }
        return '';
    }
    // Mixed relative expression (e.g. `100% + 0pt`, `100% + 10pt`, `150% - 6pt`):
    // `100%` represents natural delimiter height (~1.2em) plus any explicit length offset.
    if (Math.abs(evaluated.totalPct - 100) < 1e-9 && Math.abs(evaluated.totalPt) < 1e-9) {
        return '';
    }
    const baseEm = Math.max(0, (evaluated.totalPct / 100) * 1.2);
    const combinedEm = baseEm + (evaluated.totalPt / TYPST_UNIT_TO_PT.em);
    if (combinedEm > 1.2 + 1e-9) {
        const clamped = Math.min(TYPST_MAX_BY_UNIT.em, combinedEm);
        return `\\vphantom{\\rule[-${formatTypstTexNumber(clamped / 2)}em]{0pt}{${formatTypstTexNumber(clamped)}em}} `;
    }
    return '';
}

interface TypstGapDim {
    value: number;
    unit: string;
}

function resolveTypstGapDimension(rawGap: string, optName: string): TypstGapDim {
    const evaluated = evaluateTypstRelativeExpression(rawGap, optName);
    if (evaluated.hasLen && !evaluated.hasPct) {
        if (evaluated.singleUnit) {
            if (evaluated.singleUnitTotal < -1e-9) {
                throw new Error(`Typst transpilation does not support negative ${optName}: ${rawGap.trim()}`);
            }
            const clamped = Math.min(
                Math.max(0, evaluated.singleUnitTotal),
                TYPST_MAX_BY_UNIT[evaluated.singleUnit] ?? 180
            );
            return { value: clamped, unit: evaluated.singleUnit };
        }
        if (evaluated.totalPt < -1e-9) {
            throw new Error(`Typst transpilation does not support negative ${optName}: ${rawGap.trim()}`);
        }
        return { value: Math.min(Math.max(0, evaluated.totalPt), TYPST_MAX_BY_UNIT.pt), unit: 'pt' };
    }
    const totalEm = (evaluated.totalPct / 100) + (evaluated.totalPt / TYPST_UNIT_TO_PT.em);
    if (totalEm < -1e-9) {
        throw new Error(`Typst transpilation does not support negative ${optName}: ${rawGap.trim()}`);
    }
    return { value: Math.min(Math.max(0, totalEm), TYPST_MAX_BY_UNIT.em), unit: 'em' };
}

function resolveTypstMatrixAlign(rawAlign: string): 'l' | 'c' | 'r' {
    const trimmed = rawAlign.trim();
    const cleaned = trimmed.startsWith('#') ? trimmed.slice(1).trim() : trimmed;
    switch (cleaned) {
        case 'left':
        case 'start':
            return 'l';
        case 'center':
            return 'c';
        case 'right':
        case 'end':
            return 'r';
        default:
            throw new Error(`Typst transpilation does not support matrix align value: ${trimmed}`);
    }
}

interface TypstMatrixAugmentSpec {
    vlines: number[];
    hlines: number[];
}

function parseTypstAugmentIndexList(rawVal: string, axisName: string): number[] {
    const trimmed = rawVal.trim();
    const cleaned = trimmed.startsWith('#') ? trimmed.slice(1).trim() : trimmed;
    if (cleaned === 'none') {
        return [];
    }
    if (/^[+-]?\d+$/.test(cleaned)) {
        return [parseInt(cleaned, 10)];
    }
    if (cleaned.startsWith('(') && cleaned.endsWith(')')) {
        const inner = cleaned.slice(1, -1).trim();
        if (!inner) return [];
        const parts = splitTypstTopLevel(inner, ',');
        const out: number[] = [];
        for (const p of parts) {
            const pt = p.trim();
            if (!pt) continue;
            const item = pt.startsWith('#') ? pt.slice(1).trim() : pt;
            if (!/^[+-]?\d+$/.test(item)) {
                throw new Error(`Typst transpilation does not support mat augment ${axisName} entry: ${pt}`);
            }
            out.push(parseInt(item, 10));
        }
        return out;
    }
    throw new Error(`Typst transpilation does not support mat augment ${axisName} value: ${trimmed}`);
}

function resolveTypstMatrixAugment(rawAugment: string): TypstMatrixAugmentSpec {
    const trimmed = rawAugment.trim();
    const cleaned = trimmed.startsWith('#') ? trimmed.slice(1).trim() : trimmed;
    if (cleaned === 'none') {
        return { vlines: [], hlines: [] };
    }
    if (/^[+-]?\d+$/.test(cleaned)) {
        return { vlines: [parseInt(cleaned, 10)], hlines: [] };
    }
    if (cleaned.startsWith('(') && cleaned.endsWith(')')) {
        const inner = cleaned.slice(1, -1).trim();
        if (!inner) {
            throw new Error(`Typst transpilation does not support mat augment value: ${trimmed}`);
        }
        const entries = splitTypstTopLevel(inner, ',');
        const vlines: number[] = [];
        const hlines: number[] = [];
        let seenValidEntry = false;
        for (const entry of entries) {
            const et = entry.trim();
            if (!et) continue;
            const kv = /^([A-Za-z][A-Za-z0-9-]*)\s*:\s*([\s\S]+)$/.exec(et);
            if (!kv) {
                throw new Error(`Typst transpilation does not support mat augment entry: ${et}`);
            }
            const key = kv[1];
            const val = kv[2].trim();
            if (key === 'vline') {
                vlines.push(...parseTypstAugmentIndexList(val, 'vline'));
                seenValidEntry = true;
            } else if (key === 'hline') {
                hlines.push(...parseTypstAugmentIndexList(val, 'hline'));
                seenValidEntry = true;
            } else {
                throw new Error(`Typst transpilation does not support mat augment option: ${key}`);
            }
        }
        if (!seenValidEntry) {
            throw new Error(`Typst transpilation does not support mat augment value: ${trimmed}`);
        }
        return { vlines, hlines };
    }
    throw new Error(`Typst transpilation does not support mat augment value: ${trimmed}`);
}

function resolveTypstMatrixOuterDelims(
    delimSpec: { env?: string; left?: string; right?: string }
): { left: string; right: string } | null {
    if (delimSpec.left !== undefined && delimSpec.right !== undefined) {
        return { left: delimSpec.left, right: delimSpec.right };
    }
    switch (delimSpec.env ?? 'pmatrix') {
        case 'matrix':
            return null;
        case 'pmatrix':
            return { left: '(', right: ')' };
        case 'bmatrix':
            return { left: '[', right: ']' };
        case 'Bmatrix':
            return { left: '\\{', right: '\\}' };
        case 'vmatrix':
            return { left: '|', right: '|' };
        case 'Vmatrix':
            return { left: '\\|', right: '\\|' };
        default:
            return { left: '(', right: ')' };
    }
}

function resolveTypstMatrixDelim(
    rawDelim: string,
    ctx?: TypstTranspileLiteralContext
): { env?: string; left?: string; right?: string } {
    const trimmed = rawDelim.trim();
    const decodeAtom = (atom: string): string => {
        const t = atom.trim();
        const q = /^"([^"]+)"$/.exec(t);
        if (q && ctx && ctx.literals.has(q[1])) {
            ctx.consumedLiterals.add(q[1]);
            return ctx.literals.get(q[1])!;
        }
        if (t.startsWith('"') && t.endsWith('"') && t.length >= 2) {
            return t.slice(1, -1);
        }
        return t;
    };

    if (trimmed.startsWith('(') && trimmed.endsWith(')')) {
        const inner = trimmed.slice(1, -1);
        const pair = splitTypstTopLevel(inner, ',');
        if (pair.length === 2) {
            const toTex = (part: string): string => {
                const v = decodeAtom(part);
                if (v === '#none' || v === 'none' || v === '') return '.';
                for (const [tok, tex] of TYPST_LR_DELIM_TO_TEX) {
                    if (v === tok || v === `sym.${tok}`) return tex;
                }
                throw new Error(`Unexpected delimiter ${part.trim()}`);
            };
            return { left: toTex(pair[0]), right: toTex(pair[1]) };
        }
    }

    const v = decodeAtom(trimmed);
    switch (v) {
        case '#none':
        case 'none':
        case '':
            return { env: 'matrix' };
        case '[':
        case ']':
            return { env: 'bmatrix' };
        case '(':
        case ')':
            return { env: 'pmatrix' };
        case '{':
        case '}':
            return { env: 'Bmatrix' };
        case '|':
        case 'bar':
        case 'bar.v':
        case 'sym.bar.v':
            return { env: 'vmatrix' };
        case '||':
        case '‖':
        case 'bar.v.double':
        case 'sym.bar.v.double':
            return { env: 'Vmatrix' };
        default:
            for (const [tok, tex] of TYPST_LR_DELIM_TO_TEX) {
                if (v === tok || v === `sym.${tok}`) {
                    return { left: tex, right: tex };
                }
            }
            throw new Error(`Unexpected delimiter ${trimmed}`);
    }
}

function parseTypstLrBody(
    rawBody: string,
    ctx?: TypstTranspileLiteralContext
): { left: string; right: string; inner: string; sizeStrut: string } | null {
    const trimmedInput = rawBody.trim();
    if (!trimmedInput) return null;

    // R47 F-04: Support named `size:` argument on `lr(...)` (before or after the body, e.g.
    // `lr(size: #20pt, (x+x+x))`, `lr(size: 150%, [a/b])`) while preserving comma-bearing bodies
    // such as `lr(1, 2)` and rejecting unsupported `#...` scripting.
    let bodyText = trimmedInput;
    let sizeStrut = '';
    const topParts = splitTypstTopLevel(trimmedInput, ',');
    if (topParts.length > 1) {
        let foundSize: string | null = null;
        const bodyParts: string[] = [];
        for (const part of topParts) {
            const sizeMatch = /^\s*size\s*:\s*([\s\S]+)$/.exec(part);
            if (sizeMatch) {
                if (foundSize !== null) {
                    throw new Error('Typst syntax error: duplicate size argument in lr(...)');
                }
                foundSize = sizeMatch[1];
            } else {
                bodyParts.push(part);
            }
        }
        if (foundSize !== null) {
            sizeStrut = buildTypstLrSizeStrut(foundSize);
            bodyText = bodyParts.join(',').trim();
            if (!bodyText) {
                throw new Error('Typst syntax error: empty lr(...) body');
            }
        }
    } else if (/^\s*size\s*:/.test(trimmedInput)) {
        throw new Error('Typst syntax error: empty lr(...) body');
    }

    const trimmed = bodyText;
    const escapedDelimTex = (ch: string): string | null => {
        switch (ch) {
            case '{': return '\\{';
            case '}': return '\\}';
            case '[': return '[';
            case ']': return ']';
            case '(': return '(';
            case ')': return ')';
            case '|': return '|';
            case '||': return '\\|';
            case '⟨': return '\\langle';
            case '⟩': return '\\rangle';
            case '⌊': return '\\lfloor';
            case '⌋': return '\\rfloor';
            case '⌈': return '\\lceil';
            case '⌉': return '\\rceil';
            case '‖': return '\\|';
            default: return null;
        }
    };

    const matchLeadingDelim = (s: string): { raw: string; tex: string; consumedTokens: string[] } | null => {
        // R47 F-05: Recognize escaped punctuation delimiter placeholders (e.g. `\{`, `\[`, `\|`, `\|\|`)
        // produced by `prepareTypstMathForTranspile` so `lr(\{...\})` emits stretchable `\left\{ ... \right\}`.
        if (ctx) {
            const m2 = /^"([^"]+)"\s*"([^"]+)"/.exec(s);
            if (
                m2 &&
                ctx.escapedLiterals.has(m2[1]) &&
                ctx.escapedLiterals.has(m2[2]) &&
                ctx.literals.get(m2[1]) === '|' &&
                ctx.literals.get(m2[2]) === '|'
            ) {
                return { raw: m2[0], tex: '\\|', consumedTokens: [m2[1], m2[2]] };
            }
            const m1 = /^"([^"]+)"/.exec(s);
            if (m1 && ctx.escapedLiterals.has(m1[1])) {
                const decoded = ctx.literals.get(m1[1]) ?? '';
                const tex = escapedDelimTex(decoded);
                if (tex !== null) {
                    return { raw: m1[0], tex, consumedTokens: [m1[1]] };
                }
            }
        }
        for (const [token, tex] of TYPST_LR_DELIM_TO_TEX) {
            if (!s.startsWith(token)) continue;
            if (/^[A-Za-z]/.test(token)) {
                const next = s[token.length] ?? '';
                if (/[A-Za-z0-9.]/.test(next)) continue;
            }
            return { raw: token, tex, consumedTokens: [] };
        }
        return null;
    };
    const matchTrailingDelim = (s: string): { raw: string; tex: string; consumedTokens: string[] } | null => {
        if (ctx) {
            const m2 = /"([^"]+)"\s*"([^"]+)"$/.exec(s);
            if (
                m2 &&
                ctx.escapedLiterals.has(m2[1]) &&
                ctx.escapedLiterals.has(m2[2]) &&
                ctx.literals.get(m2[1]) === '|' &&
                ctx.literals.get(m2[2]) === '|'
            ) {
                return { raw: m2[0], tex: '\\|', consumedTokens: [m2[1], m2[2]] };
            }
            const m1 = /"([^"]+)"$/.exec(s);
            if (m1 && ctx.escapedLiterals.has(m1[1])) {
                const decoded = ctx.literals.get(m1[1]) ?? '';
                const tex = escapedDelimTex(decoded);
                if (tex !== null) {
                    return { raw: m1[0], tex, consumedTokens: [m1[1]] };
                }
            }
        }
        for (const [token, tex] of TYPST_LR_DELIM_TO_TEX) {
            if (!s.endsWith(token)) continue;
            if (/^[A-Za-z]/.test(token)) {
                const prevIdx = s.length - token.length - 1;
                const prev = prevIdx >= 0 ? s[prevIdx] : '';
                if (/[A-Za-z0-9.]/.test(prev)) continue;
            }
            // Avoid mistaking escaped single chars when the preceding char is an odd backslash run.
            if (!token.startsWith('\\')) {
                let bs = 0;
                for (let k = s.length - token.length - 1; k >= 0 && s[k] === '\\'; k--) bs++;
                if (bs % 2 === 1) continue;
            }
            return { raw: token, tex, consumedTokens: [] };
        }
        return null;
    };

    const markConsumed = (tokens: string[]): void => {
        if (!ctx) return;
        for (const t of tokens) ctx.consumedLiterals.add(t);
    };

    const lead = matchLeadingDelim(trimmed);
    const trail = matchTrailingDelim(trimmed);
    if (lead && trail && lead.raw.length + trail.raw.length <= trimmed.length) {
        const bothInner = trimmed.slice(lead.raw.length, trimmed.length - trail.raw.length);
        if (isBalancedGrouping(bothInner)) {
            markConsumed(lead.consumedTokens);
            markConsumed(trail.consumedTokens);
            return {
                left: `\\left${lead.tex}`,
                right: `\\right${trail.tex}`,
                inner: bothInner,
                sizeStrut,
            };
        }
    }
    if (lead && lead.raw.length < trimmed.length) {
        const leadInner = trimmed.slice(lead.raw.length);
        if (isBalancedGrouping(leadInner)) {
            markConsumed(lead.consumedTokens);
            return {
                left: `\\left${lead.tex}`,
                right: '\\right.',
                inner: leadInner,
                sizeStrut,
            };
        }
    }
    if (trail && trail.raw.length < trimmed.length) {
        const trailInner = trimmed.slice(0, trimmed.length - trail.raw.length);
        if (isBalancedGrouping(trailInner)) {
            markConsumed(trail.consumedTokens);
            return {
                left: '\\left.',
                right: `\\right${trail.tex}`,
                inner: trailInner,
                sizeStrut,
            };
        }
    }
    if (isBalancedGrouping(trimmed)) {
        return {
            left: '\\left.',
            right: '\\right.',
            inner: trimmed,
            sizeStrut,
        };
    }
    return null;
}

function makeUniqueTokenPrefix(source: string, base: string): string {
    let prefix = base;
    while (source.includes(prefix)) {
        prefix += 'X';
    }
    return prefix;
}

const UNICODE_TYPST_LARGE_OPERATORS: Record<string, string> = {
    '\u2211': 'sum',            // ∑
    '\u220F': 'product',        // ∏
    '\u2210': 'product.co',     // ∐
    '\u222B': 'integral',       // ∫
    '\u222C': 'integral.double',// ∬
    '\u222D': 'integral.triple',// ∭
    '\u2A0C': 'integral.quad',  // ⨌
    '\u222E': 'integral.cont',  // ∮
    '\u222F': 'integral.surf',  // ∯
    '\u2230': 'integral.vol',   // ∰
    '\u22C2': 'inter.big',      // ⋂
    '\u22C3': 'union.big',      // ⋃
    '\u22C0': 'and.big',        // ⋀
    '\u22C1': 'or.big',         // ⋁
    '\u2A04': 'union.plus.big', // ⨄
    '\u2A06': 'union.sq.big',   // ⨆
};

interface TypstMathToken {
    kind: 'ws' | 'str' | 'esc' | 'group' | 'atom' | 'op' | 'script' | 'slash' | 'bang' | 'prime' | 'radical';
    text: string;
    open?: string;
    close?: string;
    inner?: string;
}

function tokenizePreparedTypst(source: string): TypstMathToken[] {
    const tokens: TypstMathToken[] = [];
    const len = source.length;
    let i = 0;
    const isAtomLetter = (c: string): boolean => /[\p{L}]/u.test(c);
    const readCodePoint = (pos: number): { ch: string; step: number } => {
        const cp = source.codePointAt(pos);
        if (cp === undefined) return { ch: '', step: 1 };
        const ch = String.fromCodePoint(cp);
        return { ch, step: ch.length };
    };
    const tryReadPairedDelim = (startPos: number, delim: string): { endPos: number; inner: string } | null => {
        const dLen = delim.length;
        let j = startPos + dLen;
        let depthParen = 0;
        let depthBracket = 0;
        let depthBrace = 0;
        let inStr = false;
        while (j < len) {
            const c = source[j];
            if (inStr) {
                if (c === '\\') { j += 2; continue; }
                if (c === '"') inStr = false;
                j++;
                continue;
            }
            if (c === '"') { inStr = true; j++; continue; }
            if (c === '\\') { j += 2; continue; }
            if (c === '(') { depthParen++; j++; continue; }
            if (c === ')') { if (depthParen > 0) depthParen--; j++; continue; }
            if (c === '[') { depthBracket++; j++; continue; }
            if (c === ']') { if (depthBracket > 0) depthBracket--; j++; continue; }
            if (c === '{') { depthBrace++; j++; continue; }
            if (c === '}') { if (depthBrace > 0) depthBrace--; j++; continue; }
            if (depthParen === 0 && depthBracket === 0 && depthBrace === 0 && source.startsWith(delim, j)) {
                const inner = source.slice(startPos + dLen, j);
                if (inner.trim().length > 0) {
                    return { endPos: j + dLen, inner };
                }
                return null;
            }
            j++;
        }
        return null;
    };

    while (i < len) {
        const { ch, step } = readCodePoint(i);
        if (/\s/.test(ch)) {
            let j = i + step;
            while (j < len) {
                const next = readCodePoint(j);
                if (!/\s/.test(next.ch)) break;
                j += next.step;
            }
            tokens.push({ kind: 'ws', text: source.slice(i, j) });
            i = j;
            continue;
        }
        if (ch === '"') {
            let j = i + 1;
            while (j < len) {
                if (source[j] === '\\') { j += 2; continue; }
                if (source[j] === '"') { j++; break; }
                j++;
            }
            tokens.push({ kind: 'str', text: source.slice(i, j) });
            i = j;
            continue;
        }
        if (ch === '\\') {
            const afterSlash = i + 1 < len ? readCodePoint(i + 1).step : 0;
            const end = Math.min(len, i + 1 + afterSlash);
            tokens.push({ kind: 'esc', text: source.slice(i, end) });
            i = end;
            continue;
        }
        if (ch === '(' || ch === '[' || ch === '{') {
            const closeCh = ch === '(' ? ')' : ch === '[' ? ']' : '}';
            let depth = 1;
            let j = i + 1;
            let inStr = false;
            while (j < len && depth > 0) {
                const c = source[j];
                if (inStr) {
                    if (c === '\\') { j += 2; continue; }
                    if (c === '"') inStr = false;
                    j++;
                    continue;
                }
                if (c === '"') { inStr = true; j++; continue; }
                if (c === '\\') { j += 2; continue; }
                if (c === ch) depth++;
                else if (c === closeCh) depth--;
                j++;
            }
            if (depth === 0) {
                const inner = source.slice(i + 1, j - 1);
                tokens.push({ kind: 'group', text: source.slice(i, j), open: ch, close: closeCh, inner });
                i = j;
                continue;
            }
            tokens.push({ kind: 'op', text: ch });
            i++;
            continue;
        }
        // R45 F-03: Recognize paired norm (`||...||`) and absolute-value (`|...|`) delimiters as
        // grouped expressions so valid scripts like `|x|^2` or `||v||_2` attach to the group.
        if (ch === '|') {
            const delim = source.startsWith('||', i) ? '||' : '|';
            const paired = tryReadPairedDelim(i, delim);
            if (paired) {
                tokens.push({
                    kind: 'group',
                    text: source.slice(i, paired.endPos),
                    open: delim,
                    close: delim,
                    inner: paired.inner,
                });
                i = paired.endPos;
                continue;
            }
            tokens.push({ kind: 'op', text: delim });
            i += delim.length;
            continue;
        }
        if (ch === '\'' || ch === '\u2032' || ch === '\u2033' || ch === '\u2034') {
            let j = i + step;
            while (j < len) {
                const next = readCodePoint(j);
                if (next.ch !== '\'' && next.ch !== '\u2032' && next.ch !== '\u2033' && next.ch !== '\u2034') break;
                j += next.step;
            }
            tokens.push({ kind: 'prime', text: source.slice(i, j) });
            i = j;
            continue;
        }
        if (ch === '^' || ch === '_') {
            tokens.push({ kind: 'script', text: ch });
            i++;
            continue;
        }
        if (ch === '\u221A' || ch === '\u221B' || ch === '\u221C') {
            tokens.push({ kind: 'radical', text: ch });
            i += step;
            continue;
        }
        // R62 W-F06: Convert supported Unicode large operators (`∑`, `∫`, `∏`, etc.) to their
        // Typst named atom tokens outside quoted strings so attached limits (`∑_(i=0)^n i`,
        // `∫_0^1 x dif x`) bind identically to their named controls in Quick Look / Finder.
        const largeOpName = UNICODE_TYPST_LARGE_OPERATORS[ch];
        if (largeOpName !== undefined) {
            const prevTok = tokens.length > 0 ? tokens[tokens.length - 1] : undefined;
            if (prevTok && prevTok.kind === 'atom' && /[A-Za-z0-9.]$/.test(prevTok.text)) {
                tokens.push({ kind: 'ws', text: ' ' });
            }
            tokens.push({ kind: 'atom', text: largeOpName });
            i += step;
            if (i < len && /[A-Za-z0-9.]/.test(source[i])) {
                tokens.push({ kind: 'ws', text: ' ' });
            }
            continue;
        }
        if (ch === '/') {
            tokens.push({ kind: 'slash', text: ch });
            i++;
            continue;
        }
        if (ch === '!') {
            if (i + 1 < len && source[i + 1] === '=') {
                tokens.push({ kind: 'op', text: '!=' });
                i += 2;
                continue;
            }
            tokens.push({ kind: 'bang', text: '!' });
            i++;
            continue;
        }
        if (ch === '.' && source.startsWith('...', i)) {
            tokens.push({ kind: 'op', text: '...' });
            i += 3;
            continue;
        }
        if (/[0-9]/.test(ch)) {
            let j = i + 1;
            while (j < len && /[0-9]/.test(source[j])) j++;
            if (j < len && source[j] === '.' && j + 1 < len && /[0-9]/.test(source[j + 1])) {
                j++;
                while (j < len && /[0-9]/.test(source[j])) j++;
            }
            tokens.push({ kind: 'atom', text: source.slice(i, j) });
            i = j;
            continue;
        }
        if (isAtomLetter(ch)) {
            let j = i + step;
            // Keep ASCII identifiers grouped (e.g. `sin`, `alpha`, `sym.foo`), while leaving
            // single non-ASCII mathematical letters (e.g. `𝑥`, `α`) intact at code-point boundaries.
            if (step === 1 && /[A-Za-z]/.test(ch)) {
                while (j < len && (/[A-Za-z0-9]/.test(source[j]) || (source[j] === '.' && j + 1 < len && /[A-Za-z]/.test(source[j + 1])))) {
                    j++;
                }
            }
            tokens.push({ kind: 'atom', text: source.slice(i, j) });
            i = j;
            continue;
        }
        tokens.push({ kind: 'op', text: ch });
        i += step;
    }
    return tokens;
}

/**
 * Normalizes Typst math streams before `typst2tex`:
 * - R44 F-14: Right-associatively groups chained identical scripts (`x^2^3` -> `x^(2^3)`,
 *   `a_b_c` -> `a_(b_c)`) and rejects incomplete scripts (`x^`, `a__b`).
 * - R44 F-01: Binds postfix factorials (`n!`, `n!!`, `(a+b)!`, `x^n!`) to their complete
 *   operands around `/` fractions (`x^n/n!` -> `x^n/(n!)`, `n!/k!` -> `(n!)/(k!)`) without
 *   touching `!=`, prefix `!`, or string literals.
 */
function normalizeTypstScriptsAndFactorials(source: string): string {
    const rawTokens = tokenizePreparedTypst(source);
    // Recursively normalize inside balanced group tokens first.
    const tokens: TypstMathToken[] = rawTokens.map(tok => {
        if (tok.kind === 'group' && tok.open !== undefined && tok.close !== undefined && tok.inner !== undefined) {
            const innerNorm = normalizeTypstScriptsAndFactorials(tok.inner);
            return { ...tok, inner: innerNorm, text: `${tok.open}${innerNorm}${tok.close}` };
        }
        return tok;
    });

    const isOperandStart = (tok: TypstMathToken | undefined): boolean =>
        tok !== undefined && (tok.kind === 'atom' || tok.kind === 'str' || tok.kind === 'group');

    interface Node {
        kind: 'ws' | 'slash' | 'other' | 'expr';
        text: string;
        needsSlashGrouping?: boolean;
    }

    const skipWs = (idx: number): number => {
        while (idx < tokens.length && tokens[idx].kind === 'ws') idx++;
        return idx;
    };

    const isScriptSymbolOperand = (tok: TypstMathToken | undefined): boolean => {
        if (!tok) return false;
        if (tok.kind === 'prime' || tok.kind === 'esc') return true;
        if (tok.kind !== 'op') return false;
        // Accept valid single-symbol script operands (`x^+`, `x^-`, `x^*`, `x^∘`, `x^⊥`, `x^⊤`, etc.)
        // while still rejecting stray closing/separator delimiters and incomplete expressions.
        return !/^[\])},;&=<>|]$/.test(tok.text);
    };

    const hasTopLevelComma = (expr: string): boolean => {
        let depthParen = 0;
        let depthBracket = 0;
        let depthBrace = 0;
        let inStr = false;
        for (let p = 0; p < expr.length; p++) {
            const c = expr[p];
            if (inStr) {
                if (c === '\\') { p++; continue; }
                if (c === '"') inStr = false;
                continue;
            }
            if (c === '"') { inStr = true; continue; }
            if (c === '\\') { p++; continue; }
            if (c === '(') depthParen++;
            else if (c === ')') { if (depthParen > 0) depthParen--; }
            else if (c === '[') depthBracket++;
            else if (c === ']') { if (depthBracket > 0) depthBracket--; }
            else if (c === '{') depthBrace++;
            else if (c === '}') { if (depthBrace > 0) depthBrace--; }
            else if (c === ',' && depthParen === 0 && depthBracket === 0 && depthBrace === 0) return true;
        }
        return false;
    };

    const wrapRadicalCall = (radicalOp: string, operand: string): string => {
        if (radicalOp === '\u221B') return `root(3, ${operand})`;
        if (radicalOp === '\u221C') return `root(4, ${operand})`;
        return `sqrt(${operand})`;
    };

    const parseBaseAtom = (startIdx: number): { text: string; next: number; isNonParenGroup: boolean; parenInner?: string } | null => {
        const tok = tokens[startIdx];
        if (!isOperandStart(tok)) return null;
        let text = tok.text;
        let next = startIdx + 1;
        let isNonParenGroup = tok.kind === 'group' && tok.open !== '(';
        let parenInner: string | undefined = tok.kind === 'group' && tok.open === '(' ? tok.inner : undefined;
        // Function call atom like `sin(x)` or `f(n)` (no space between identifier and `(`).
        if (tok.kind === 'atom' && next < tokens.length && tokens[next].kind === 'group' && tokens[next].open === '(') {
            text += tokens[next].text;
            next++;
            isNonParenGroup = false;
            parenInner = undefined;
        }
        // R45 F-03: Attach postfix primes (`x'`, `f''(x)`, `(a+b)'`) directly to the base expression
        // so subsequent scripts (`x'_1`, `x'^2`) bind cleanly instead of raising a missing-base error.
        while (next < tokens.length && tokens[next].kind === 'prime') {
            text += tokens[next].text;
            next++;
            parenInner = undefined;
            if (next < tokens.length && tokens[next].kind === 'group' && tokens[next].open === '(') {
                text += tokens[next].text;
                next++;
            }
        }
        return { text, next, isNonParenGroup, parenInner };
    };

    // R61 W-F02: Parse Unicode prefix radicals (`√`, `∛`, `∜`) together with their single operand
    // (including nested radicals, scripts, and postfix factorials) before `/` and script attachment.
    const parseRadicalExpr = (
        radicalIdx: number,
        parentFilledSlots?: ReadonlySet<string>
    ): { text: string; next: number } => {
        const radicalOp = tokens[radicalIdx].text;
        const idx = skipWs(radicalIdx + 1);
        if (idx >= tokens.length) {
            throw new Error(`Typst syntax error: expected operand after ${radicalOp}`);
        }
        if (tokens[idx].kind === 'radical') {
            const nested = parseRadicalExpr(idx, parentFilledSlots);
            return { text: wrapRadicalCall(radicalOp, nested.text), next: nested.next };
        }
        const base = parseBaseAtom(idx);
        if (!base) {
            throw new Error(`Typst syntax error: unsupported operand after ${radicalOp}`);
        }
        let operandText = base.text;
        let cur = base.next;
        let consumedSuffix = false;
        if (parentFilledSlots) {
            // Inside a script operand (e.g. `x^√2_i` vs `x^√2^3`): adjacent factorials and
            // repeated same-slot scripts bind to the radicand, while an unused opposite script
            // slot remains attached to the outer base (`x`).
            let hasAdjacentBang = false;
            while (cur < tokens.length && tokens[cur].kind === 'bang') {
                operandText += '!';
                hasAdjacentBang = true;
                consumedSuffix = true;
                cur++;
            }
            const look = skipWs(cur);
            if (look < tokens.length && tokens[look].kind === 'script' && parentFilledSlots.has(tokens[look].text)) {
                const nextOp = tokens[look].text;
                const rhs = parseScriptOperand(look + 1, nextOp, new Set<string>([nextOp]));
                if (hasAdjacentBang) operandText = `(${operandText})`;
                operandText = `${operandText}${nextOp}${rhs.text}`;
                consumedSuffix = true;
                cur = rhs.next;
            }
        } else {
            let seenSup = false;
            let seenSub = false;
            while (true) {
                const look = skipWs(cur);
                if (look >= tokens.length || tokens[look].kind !== 'script') break;
                const op = tokens[look].text;
                const rhs = parseScriptOperand(look + 1, op);
                if ((op === '^' && seenSup) || (op === '_' && seenSub)) {
                    operandText = `(${operandText})${op}${rhs.text}`;
                } else {
                    operandText = `${operandText}${op}${rhs.text}`;
                }
                if (op === '^') seenSup = true;
                else seenSub = true;
                consumedSuffix = true;
                cur = rhs.next;
            }
            let hasBang = false;
            while (cur < tokens.length && tokens[cur].kind === 'bang') {
                operandText += '!';
                hasBang = true;
                consumedSuffix = true;
                cur++;
            }
            while (hasBang) {
                const look = skipWs(cur);
                if (look >= tokens.length || tokens[look].kind !== 'script') break;
                const op = tokens[look].text;
                const rhs = parseScriptOperand(look + 1, op);
                operandText = `(${operandText})${op}${rhs.text}`;
                consumedSuffix = true;
                cur = rhs.next;
            }
        }
        // Unwrap a single outer grouping parenthesis (e.g. `√(2/3)` -> `sqrt(2/3)`) unless it has
        // attached suffixes (`√(x)^2` -> `sqrt((x)^2)`) or top-level commas (`√(a, b)` -> `sqrt((a, b))`).
        if (!consumedSuffix && base.parenInner !== undefined && !hasTopLevelComma(base.parenInner)) {
            operandText = base.parenInner;
        }
        return { text: wrapRadicalCall(radicalOp, operandText), next: cur };
    };

    const parseScriptOperand = (
        startIdx: number,
        parentOp: string,
        filledAtLevel: ReadonlySet<string> = new Set([parentOp])
    ): { text: string; next: number } => {
        const idx = skipWs(startIdx);
        let base: { text: string; next: number; isNonParenGroup: boolean } | null = null;
        if (idx < tokens.length && tokens[idx].kind === 'radical') {
            const rad = parseRadicalExpr(idx, filledAtLevel);
            base = { text: rad.text, next: rad.next, isNonParenGroup: false };
        } else {
            base = parseBaseAtom(idx);
            if (!base && isScriptSymbolOperand(tokens[idx])) {
                base = { text: tokens[idx].text, next: idx + 1, isNonParenGroup: false };
            }
        }
        if (!base) {
            throw new Error(`Typst syntax error: expected operand after ${parentOp}`);
        }
        let text = base.text;
        let cur = base.next;
        // R60 W-F01: Balanced non-parenthesis groups (`[...]`, `{...}`, `|...|`, `||...||`)
        // are single script operands in native Typst, whereas `typst2tex` otherwise binds only the
        // opening delimiter. Wrap them in grouping parentheses so `typst2tex` keeps the whole group.
        const needsGroupWrap = base.isNonParenGroup;
        // R46 F-01: Adjacent postfix factorial(s) (`!`, `!!`, with no intervening whitespace) bind
        // to the script operand in native Typst (`x^n!` == `x^(n!)`, `x_n!` == `x_(n!)`), whereas
        // spaced `x^n !` leaves `!` outside the script. Group factorial-bearing operands so
        // `typst2tex` emits `x^{n!}` / `x_{n!}` rather than `x^n!`.
        let hasAdjacentBang = false;
        while (cur < tokens.length && tokens[cur].kind === 'bang') {
            text += '!';
            hasAdjacentBang = true;
            cur++;
        }
        // Attach following scripts; if the script operator repeats ANY slot already filled at the
        // current attachment level (e.g. `x^2^3`, `a_b_c`, OR alternating `T^i_j^k` / `T_i^j_k`),
        // right-associate into explicit parentheses matching native Typst (R59 W-F09).
        // R61 W-F01: When the opposite script slot on the base is still free (`T^[a+b]_i` or
        // `T_[a+b]^i`), group ONLY the bracketed operand so the opposite script stays on the base.
        const look = skipWs(cur);
        if (look < tokens.length && tokens[look].kind === 'script') {
            const nextOp = tokens[look].text;
            const slotAlreadyFilled = filledAtLevel.has(nextOp);
            const nextFilled = slotAlreadyFilled
                ? new Set<string>([nextOp])
                : new Set<string>([...filledAtLevel, nextOp]);
            const rhs = parseScriptOperand(look + 1, nextOp, nextFilled);
            if (hasAdjacentBang) {
                text = `(${text})`;
                hasAdjacentBang = false;
            }
            if (slotAlreadyFilled) {
                text = `(${text}${nextOp}${rhs.text})`;
            } else if (needsGroupWrap) {
                text = `(${text})${nextOp}${rhs.text}`;
            } else {
                text = `${text}${nextOp}${rhs.text}`;
            }
            cur = rhs.next;
        } else if (hasAdjacentBang || needsGroupWrap) {
            text = `(${text})`;
        }
        return { text, next: cur };
    };

    const nodes: Node[] = [];
    let i = 0;
    while (i < tokens.length) {
        const tok = tokens[i];
        if (tok.kind === 'ws') {
            nodes.push({ kind: 'ws', text: tok.text });
            i++;
            continue;
        }
        if (tok.kind === 'slash') {
            nodes.push({ kind: 'slash', text: '/' });
            i++;
            continue;
        }
        if (tok.kind === 'script') {
            throw new Error(`Typst syntax error: unexpected ${tok.text} without base expression`);
        }
        if (tok.kind === 'radical') {
            const rad = parseRadicalExpr(i);
            nodes.push({ kind: 'expr', text: rad.text, needsSlashGrouping: false });
            i = rad.next;
            continue;
        }
        const base = parseBaseAtom(i);
        if (!base) {
            nodes.push({ kind: 'other', text: tok.text });
            i++;
            continue;
        }
        let exprText = base.text;
        let cur = base.next;
        let seenSup = false;
        let seenSub = false;
        while (true) {
            const look = skipWs(cur);
            if (look >= tokens.length || tokens[look].kind !== 'script') break;
            const op = tokens[look].text;
            const rhs = parseScriptOperand(look + 1, op);
            if ((op === '^' && seenSup) || (op === '_' && seenSub)) {
                exprText = `(${exprText})${op}${rhs.text}`;
            } else {
                exprText = `${exprText}${op}${rhs.text}`;
            }
            if (op === '^') seenSup = true;
            else seenSub = true;
            cur = rhs.next;
        }
        // Attach any trailing postfix factorial(s) (`!`, `!!`) to this complete operand.
        let hasBang = false;
        while (cur < tokens.length && tokens[cur].kind === 'bang') {
            exprText += '!';
            hasBang = true;
            cur++;
        }
        // Also support scripts attached after a factorial (e.g. `n!^2`).
        while (hasBang) {
            const look = skipWs(cur);
            if (look >= tokens.length || tokens[look].kind !== 'script') break;
            const op = tokens[look].text;
            const rhs = parseScriptOperand(look + 1, op);
            exprText = `(${exprText})${op}${rhs.text}`;
            cur = rhs.next;
        }
        nodes.push({ kind: 'expr', text: exprText, needsSlashGrouping: hasBang || base.isNonParenGroup });
        i = cur;
    }

    // Wrap factorial-bearing or non-parenthesis grouped operands (`[...]`, `{...}`, `|...|`,
    // `||...||`) immediately adjacent to `/` in `(...)` so `typst2tex` places the entire operand
    // inside the numerator/denominator and strips only the synthetic grouping parens (R44 F-01, R60 W-F01).
    const nextNonWs = (idx: number): number => {
        let j = idx + 1;
        while (j < nodes.length && nodes[j].kind === 'ws') j++;
        return j;
    };
    const prevNonWs = (idx: number): number => {
        let j = idx - 1;
        while (j >= 0 && nodes[j].kind === 'ws') j--;
        return j;
    };
    for (let idx = 0; idx < nodes.length; idx++) {
        const node = nodes[idx];
        if (node.kind !== 'expr' || !node.needsSlashGrouping) continue;
        const pIdx = prevNonWs(idx);
        const nIdx = nextNonWs(idx);
        const adjacentToSlash = (pIdx >= 0 && nodes[pIdx].kind === 'slash')
            || (nIdx < nodes.length && nodes[nIdx].kind === 'slash');
        if (adjacentToSlash) {
            node.text = `(${node.text})`;
        }
    }
    return nodes.map(n => n.text).join('');
}

/**
 * Rewrites balanced Typst delimiter function calls (`norm(x)`, `abs(x)`, `round(x)`, `floor(x)`,
 * `ceil(x)`, and `math.*` qualified forms) into collision-free quoted placeholders whose inner
 * expressions are recursively transpiled so `tex2typst` neither drops norm bars nor emits
 * unsupported `\abs`/`\round` TeX macros (W18-01).
 */
function transpilePreparedTypst(cleaned: string, ctx?: TypstTranspileLiteralContext): string {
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
                const isCustomCall = Boolean(delims)
                    || fnName === 'lr'
                    || fnName === 'underbrace'
                    || fnName === 'overbrace'
                    || fnName === 'mat'
                    || fnName === 'vec';
                if (isCustomCall && nameEnd < len && cleaned[nameEnd] === '(') {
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
                            if (fnName === 'lr' && depthParen === 1 && (depthBracket > 0 || depthBrace > 0)) {
                                // Half-open interval delimiter inside `lr([a, b))` or `lr({a, b))`:
                                // when another `)` immediately follows (ignoring whitespace), this `)`
                                // closes the unmatched `[`/`{` delimiter rather than the outer `lr(...)`.
                                let peek = p + 1;
                                while (peek < len && /\s/.test(cleaned[peek])) peek++;
                                if (peek < len && cleaned[peek] === ')') {
                                    if (depthBracket > 0) depthBracket--;
                                    else depthBrace--;
                                    continue;
                                }
                            }
                            depthParen--;
                            if (depthParen === 0 && (fnName === 'lr' || (depthBracket === 0 && depthBrace === 0))) {
                                closeIdx = p;
                                break;
                            }
                        } else if (c === '[') depthBracket++;
                        else if (c === ']') {
                            if (depthBracket > 0) {
                                depthBracket--;
                            } else if (fnName === 'lr' && depthParen === 2) {
                                // Half-open interval delimiter inside `lr((a, b])`:
                                // when `)` immediately follows, this `]` pairs with the leading `(`.
                                let peek = p + 1;
                                while (peek < len && /\s/.test(cleaned[peek])) peek++;
                                if (peek < len && cleaned[peek] === ')') {
                                    depthParen--;
                                }
                            }
                        } else if (c === '{') depthBrace++;
                        else if (c === '}') {
                            if (depthBrace > 0) {
                                depthBrace--;
                            } else if (fnName === 'lr' && depthParen === 2) {
                                let peek = p + 1;
                                while (peek < len && /\s/.test(cleaned[peek])) peek++;
                                if (peek < len && cleaned[peek] === ')') {
                                    depthParen--;
                                }
                            }
                        } else if (c === ',' && depthParen === 1 && depthBracket === 0 && depthBrace === 0) {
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
                    if (fnName === 'lr') {
                        // R46 F-11, R47 F-04/F-05, R48 F-01: Handle `lr(...)` explicitly with
                        // balanced body/delimiter classification, named `size:`, and escaped
                        // delimiters while never falling through into `tex2typst`'s visible-period output.
                        const parsedLr = parseTypstLrBody(innerRaw, ctx);
                        if (parsedLr === null) {
                            throw new Error(`Typst syntax error: unmatched delimiters in ${qualified ? 'math.' : ''}lr(...)`);
                        }
                        const innerTex = parsedLr.inner.trim()
                            ? transpilePreparedTypst(parsedLr.inner, ctx).trim()
                            : '';
                        const token = `${callPrefix}${replacements.size}Z`;
                        replacements.set(token, `{${parsedLr.left} ${parsedLr.sizeStrut}${innerTex} ${parsedLr.right}}`);
                        out.push(`"${token}"`);
                        i = closeIdx + 1;
                        continue;
                    } else if (fnName === 'underbrace' || fnName === 'overbrace') {
                        // R47 F-02: Support 1-arg (`underbrace(x)_text`, `overbrace(x)^text`,
                        // standalone `underbrace(x)`) and 2-arg (`underbrace(x, y)`) brace calls
                        // instead of crashing inside `tex2typst` when `args[1]` is omitted.
                        const args = splitTypstTopLevel(innerRaw, ',');
                        if (args.length > 2) {
                            throw new Error(`Typst transpilation does not support ${args.length}-argument ${qualified ? 'math.' : ''}${fnName}(...) calls`);
                        }
                        const bodyRaw = args[0].trim();
                        if (!bodyRaw) {
                            throw new Error(`Typst syntax error: empty ${qualified ? 'math.' : ''}${fnName}() body`);
                        }
                        const bodyTex = transpilePreparedTypst(bodyRaw, ctx).trim();
                        const cmd = fnName === 'underbrace' ? '\\underbrace' : '\\overbrace';
                        const token = `${callPrefix}${replacements.size}Z`;
                        if (args.length === 2) {
                            const annRaw = args[1].trim();
                            if (!annRaw) {
                                throw new Error(`Typst syntax error: empty ${qualified ? 'math.' : ''}${fnName}() annotation`);
                            }
                            const annTex = transpilePreparedTypst(annRaw, ctx).trim();
                            const scriptOp = fnName === 'underbrace' ? '_' : '^';
                            replacements.set(token, `{${cmd}{${bodyTex}}${scriptOp}{${annTex}}}`);
                        } else {
                            // Keep bare `\underbrace{...}` without outer `{...}` so directly
                            // attached `_...` / `^...` scripts render centered on the brace.
                            replacements.set(token, `${cmd}{${bodyTex}}`);
                        }
                        out.push(`"${token}"`);
                        i = closeIdx + 1;
                        continue;
                    } else if (fnName === 'mat' || fnName === 'vec') {
                        // R47 F-03 & R48 F-03: Handle `mat(...)` and `vec(...)` with literal-placeholder-aware
                        // `delim:` resolution, recursive cell transpilation, and full translation (or explicit
                        // rejection) of layout options (`align`, `gap`, `row-gap`, `column-gap`, `augment`).
                        let delimSpec: { env?: string; left?: string; right?: string } = { env: 'pmatrix' };
                        let colAlign: 'l' | 'c' | 'r' | null = null;
                        let sharedGap: TypstGapDim | null = null;
                        let explicitRowGap: TypstGapDim | null = null;
                        let explicitColGap: TypstGapDim | null = null;
                        let augmentSpec: TypstMatrixAugmentSpec | null = null;
                        const rows: string[][] = [];
                        const rawRows = fnName === 'mat' ? splitTypstTopLevel(innerRaw, ';') : [innerRaw];
                        for (const rawRow of rawRows) {
                            const rawCells = splitTypstTopLevel(rawRow, ',');
                            const rowCells: string[] = [];
                            for (const rawCell of rawCells) {
                                const cellTrim = rawCell.trim();
                                const namedMatch = /^([A-Za-z][A-Za-z0-9-]*)\s*:\s*([\s\S]+)$/.exec(cellTrim);
                                if (namedMatch) {
                                    const optName = namedMatch[1];
                                    const optVal = namedMatch[2].trim();
                                    if (optName === 'delim') {
                                        delimSpec = resolveTypstMatrixDelim(optVal, ctx);
                                        continue;
                                    }
                                    if (optName === 'align') {
                                        colAlign = resolveTypstMatrixAlign(optVal);
                                        continue;
                                    }
                                    if (optName === 'gap') {
                                        sharedGap = resolveTypstGapDimension(optVal, 'gap');
                                        continue;
                                    }
                                    if (optName === 'row-gap') {
                                        if (fnName !== 'mat') {
                                            throw new Error('Typst syntax error: vec() does not support row-gap option');
                                        }
                                        explicitRowGap = resolveTypstGapDimension(optVal, 'row-gap');
                                        continue;
                                    }
                                    if (optName === 'column-gap') {
                                        if (fnName !== 'mat') {
                                            throw new Error('Typst syntax error: vec() does not support column-gap option');
                                        }
                                        explicitColGap = resolveTypstGapDimension(optVal, 'column-gap');
                                        continue;
                                    }
                                    if (optName === 'augment') {
                                        if (fnName !== 'mat') {
                                            throw new Error('Typst syntax error: vec() does not support augment option');
                                        }
                                        augmentSpec = resolveTypstMatrixAugment(optVal);
                                        continue;
                                    }
                                }
                                if (cellTrim.length > 0 || rawCells.length > 1) {
                                    rowCells.push(cellTrim);
                                }
                            }
                            if (rowCells.length > 0) {
                                if (fnName === 'vec') {
                                    for (const cell of rowCells) {
                                        rows.push([cell]);
                                    }
                                } else {
                                    rows.push(rowCells);
                                }
                            }
                        }
                        if (rows.length === 0) {
                            throw new Error(`Typst syntax error: empty ${qualified ? 'math.' : ''}${fnName}() body`);
                        }
                        const texRowCells = rows.map(row =>
                            row.map(cell => (cell ? transpilePreparedTypst(cell, ctx).trim() : ''))
                        );
                        const texRows = texRowCells.map(cells => cells.join(' & '));

                        const effectiveRowGap = explicitRowGap ?? sharedGap;
                        const effectiveColGap = fnName === 'mat' ? (explicitColGap ?? sharedGap) : null;
                        const hasLayoutOptions =
                            colAlign !== null ||
                            effectiveRowGap !== null ||
                            effectiveColGap !== null ||
                            augmentSpec !== null;

                        let finalTex: string;
                        if (!hasLayoutOptions) {
                            const envName = delimSpec.env ?? 'matrix';
                            const matrixTex = `\\begin{${envName}} ${texRows.join(' \\\\ ')} \\end{${envName}}`;
                            finalTex = delimSpec.left !== undefined && delimSpec.right !== undefined
                                ? `{\\left${delimSpec.left} ${matrixTex} \\right${delimSpec.right}}`
                                : matrixTex;
                        } else {
                            // R63 W-F05: Derive outer matrix column count from the parsed outer Typst
                            // cells BEFORE recursive expansion so `&` separators inside nested `mat(...)`
                            // cells never inflate the outer column count or shift `augment` rules.
                            const countOuterCellCols = (rawCell: string): number => {
                                let cols = 1;
                                let paren = 0;
                                let bracket = 0;
                                let brace = 0;
                                let inString = false;
                                for (let k = 0; k < rawCell.length; k++) {
                                    const ch = rawCell[k];
                                    if (ch === '\\') { k++; continue; }
                                    if (inString) {
                                        if (ch === '"') inString = false;
                                        continue;
                                    }
                                    if (ch === '"') { inString = true; continue; }
                                    if (ch === '(') paren++;
                                    else if (ch === ')') { if (paren > 0) paren--; }
                                    else if (ch === '[') bracket++;
                                    else if (ch === ']') { if (bracket > 0) bracket--; }
                                    else if (ch === '{') brace++;
                                    else if (ch === '}') { if (brace > 0) brace--; }
                                    else if (ch === '&' && paren === 0 && bracket === 0 && brace === 0) {
                                        cols++;
                                    }
                                }
                                return cols;
                            };
                            const numCols = Math.max(
                                1,
                                ...rows.map(row => row.reduce((sum, cell) => sum + countOuterCellCols(cell), 0))
                            );
                            const numRows = texRows.length;
                            const vlineSet = new Set<number>();
                            const hlineSet = new Set<number>();
                            if (augmentSpec) {
                                for (const rawIdx of augmentSpec.vlines) {
                                    const resolved = rawIdx < 0 ? numCols + rawIdx : rawIdx;
                                    if (resolved < 0 || resolved > numCols) {
                                        throw new Error(`Typst mat augment vline index out of range: ${rawIdx}`);
                                    }
                                    vlineSet.add(resolved);
                                }
                                for (const rawIdx of augmentSpec.hlines) {
                                    const resolved = rawIdx < 0 ? numRows + rawIdx : rawIdx;
                                    if (resolved < 0 || resolved > numRows) {
                                        throw new Error(`Typst mat augment hline index out of range: ${rawIdx}`);
                                    }
                                    hlineSet.add(resolved);
                                }
                            }
                            const alignChar = colAlign ?? 'c';
                            const colSpecParts: string[] = [];
                            if (vlineSet.has(0)) colSpecParts.push('|');
                            for (let c = 0; c < numCols; c++) {
                                colSpecParts.push(alignChar);
                                if (c < numCols - 1) {
                                    const hasVline = vlineSet.has(c + 1);
                                    if (effectiveColGap !== null) {
                                        if (hasVline) {
                                            if (effectiveColGap.value > 0) {
                                                const half = `${formatTypstTexNumber(effectiveColGap.value / 2)}${effectiveColGap.unit}`;
                                                colSpecParts.push(`@{\\hspace{${half}}}|@{\\hspace{${half}}}`);
                                            } else {
                                                colSpecParts.push('@{}|@{}');
                                            }
                                        } else if (effectiveColGap.value > 0) {
                                            const full = `${formatTypstTexNumber(effectiveColGap.value)}${effectiveColGap.unit}`;
                                            colSpecParts.push(`@{\\hspace{${full}}}`);
                                        } else {
                                            colSpecParts.push('@{}');
                                        }
                                    } else if (hasVline) {
                                        colSpecParts.push('|');
                                    }
                                }
                            }
                            if (vlineSet.has(numCols)) colSpecParts.push('|');

                            const rowBreak = effectiveRowGap !== null && effectiveRowGap.value > 0
                                ? `\\\\[${formatTypstTexNumber(effectiveRowGap.value)}${effectiveRowGap.unit}]`
                                : '\\\\';
                            const bodyParts: string[] = [];
                            if (hlineSet.has(0)) bodyParts.push('\\hline ');
                            for (let r = 0; r < numRows; r++) {
                                bodyParts.push(texRows[r]);
                                if (r < numRows - 1) {
                                    if (hlineSet.has(r + 1)) {
                                        bodyParts.push(` ${rowBreak} \\hline `);
                                    } else {
                                        bodyParts.push(` ${rowBreak} `);
                                    }
                                }
                            }
                            if (hlineSet.has(numRows)) bodyParts.push(' \\\\ \\hline');
                            const arrayTex = `\\begin{array}{${colSpecParts.join('')}} ${bodyParts.join('')} \\end{array}`;
                            const outerDelims = resolveTypstMatrixOuterDelims(delimSpec);
                            finalTex = outerDelims
                                ? `{\\left${outerDelims.left} ${arrayTex} \\right${outerDelims.right}}`
                                : arrayTex;
                        }
                        const token = `${callPrefix}${replacements.size}Z`;
                        replacements.set(token, finalTex);
                        out.push(`"${token}"`);
                        i = closeIdx + 1;
                        continue;
                    } else {
                        if (hasTopLevelComma) {
                            throw new Error(`Typst transpilation does not support multi-argument ${qualified ? 'math.' : ''}${fnName}(...) calls`);
                        }
                        const innerTex = transpilePreparedTypst(innerRaw, ctx).trim();
                        const token = `${callPrefix}${replacements.size}Z`;
                        const [leftDelim, rightDelim] = delims!;
                        replacements.set(token, `{${leftDelim} ${innerTex} ${rightDelim}}`);
                        out.push(`"${token}"`);
                        i = closeIdx + 1;
                        continue;
                    }
                }
            }
            // Advance past the rest of this identifier (excluding `_` which starts a subscript)
            // so substrings inside identifiers (e.g. `xnorm(x)`) never match.
            let idEnd = i + 1;
            while (idEnd < len && /[A-Za-z0-9]/.test(cleaned[idEnd])) idEnd++;
            const ident = cleaned.slice(i, idEnd);
            // R47 F-02: `tex2typst` translates bare Typst identifier `text` (e.g. `underbrace(x)_text`,
            // `overbrace(x)^text`) into bare `\text` without `{...}`, which MathJax rejects with
            // `Missing argument for \text`. Emit `{ \text{text} }` when `text` is not a function call.
            const nextAfterIdent = idEnd < len ? cleaned[idEnd] : '';
            const prevBeforeIdent = i > 0 ? cleaned[i - 1] : '';
            if (ident === 'text' && nextAfterIdent !== '(' && nextAfterIdent !== '.' && prevBeforeIdent !== '.') {
                const token = `${callPrefix}${replacements.size}Z`;
                replacements.set(token, '{\\text{text}}');
                out.push(`"${token}"`);
                i = idEnd;
                continue;
            }
            out.push(ident);
            i = idEnd;
            continue;
        }
        out.push(ch);
        i++;
    }

    const normalized = normalizeTypstScriptsAndFactorials(out.join(''));
    // R45 F-03: Protect non-BMP Unicode math letters/symbols (such as `𝑥`, U+1D465) with quoted
    // placeholders before `typst2tex` runs, since `tex2typst` iterates UTF-16 code units and splits
    // surrogate pairs into replacement characters.
    let protectedNormalized = normalized;
    if (/[\uD800-\uDFFF]/.test(normalized)) {
        const parts: string[] = [];
        let inStr = false;
        for (let p = 0; p < normalized.length;) {
            const c = normalized[p];
            if (inStr) {
                parts.push(c);
                if (c === '\\' && p + 1 < normalized.length) {
                    parts.push(normalized[p + 1]);
                    p += 2;
                    continue;
                }
                if (c === '"') inStr = false;
                p++;
                continue;
            }
            if (c === '"') {
                inStr = true;
                parts.push(c);
                p++;
                continue;
            }
            const cp = normalized.codePointAt(p)!;
            const sym = String.fromCodePoint(cp);
            if (cp > 0xFFFF) {
                const token = `${callPrefix}U${replacements.size}Z`;
                replacements.set(token, `{${sym}}`);
                parts.push(`"${token}"`);
                p += sym.length;
                continue;
            }
            parts.push(sym);
            p += sym.length;
        }
        protectedNormalized = parts.join('');
    }
    let tex = typst2tex(protectedNormalized, { blockMathMode: true });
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
    const { cleaned, literals, escapedLiterals } = prepareTypstMathForTranspile(typstCode);
    const consumedLiterals = new Set<string>();
    let tex = transpilePreparedTypst(cleaned, { literals, escapedLiterals, consumedLiterals });
    const remainingLiterals = new Map<string, string>();
    for (const [token, decoded] of literals) {
        if (!consumedLiterals.has(token)) {
            remainingLiterals.set(token, decoded);
        }
    }
    if (remainingLiterals.size > 0) {
        // Restore all string-literal placeholders in ONE callback pass over the original transpiled
        // output so a decoded Unicode escape that spells a later placeholder is never re-replaced (W24-21).
        const escapeRe = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        const escapedMap = new Map<string, string>();
        const patterns: string[] = [];
        for (const [token, decoded] of remainingLiterals) {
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
        for (const token of remainingLiterals.keys()) {
            if (!seenTokens.has(token)) {
                throw new Error('Typst transpilation lost string literal placeholder');
            }
        }
    }
    return tex;
}

export class TypstDependencyLoadError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'TypstDependencyLoadError';
    }
}

function isTypstTimeoutError(err: unknown): boolean {
    return err instanceof TypstStageTimeoutError
        || (err instanceof Error && (
            err.name === 'TypstTimeoutError'
            || err.name === 'TypstStageTimeoutError'
            || err.name === 'MathTimeoutError'
        ));
}

function formatTypstError(typstCode: string, err: unknown): string {
    const lbl = rendererLabels();
    if (err instanceof TypstDependencyLoadError) {
        return `<div class="typst-math-block typst-error module-load-error">
            <div class="typst-error-title">${escapeHtml(lbl.typstModuleUnavailable)}</div>
            <p class="typst-error-guidance">${escapeHtml(lbl.diagramModuleUnavailableGuidance)}</p>
            <details class="typst-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            </details>
        </div>`;
    }
    if (isTypstTimeoutError(err)) {
        return `<div class="typst-math-block typst-error typst-timeout-error" data-typst-failure="timeout">
            <div class="typst-error-title">${escapeHtml(lbl.typstTimeoutError)}</div>
            <p class="typst-error-guidance">${escapeHtml(lbl.typstTimeoutGuidance)}</p>
            <details class="typst-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            </details>
        </div>`;
    }
    return `<div class="typst-math-block typst-error">
            <div class="typst-error-title">${escapeHtml(lbl.typstRenderError)}</div>
            <p class="typst-error-guidance">${escapeHtml(lbl.typstErrorGuidance)}</p>
            <details class="typst-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>
            <pre class="typst-error-message">${escapeHtml(String(err))}</pre>
            <pre class="typst-error-source">${escapeHtml(typstCode)}</pre>
            </details>
        </div>`;
}

const DEFAULT_TYPST_RENDER_TIMEOUT_MS = 15_000;
let typstMathEngineLoaderForTesting: (() => Promise<typeof import('./math-engine')>) | null = null;
let typstNativeLoaderForTesting: (() => Promise<typeof import('./typst-native')>) | null = null;

export function setTypstMathEngineLoaderForTesting(
    loader: (() => Promise<typeof import('./math-engine')>) | null
): void {
    typstMathEngineLoaderForTesting = loader;
}

export function setTypstNativeLoaderForTesting(
    loader: (() => Promise<typeof import('./typst-native')>) | null
): void {
    typstNativeLoaderForTesting = loader;
}

class TypstStageCancelledError extends Error {
    constructor() {
        super('Typst render cancelled');
        this.name = 'TypstStageCancelledError';
    }
}

export class TypstStageTimeoutError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'TypstStageTimeoutError';
    }
}

function raceWithTypstDeadline<T>(
    operation: () => Promise<T>,
    isStillActive: () => boolean,
    signal: AbortSignal | undefined,
    timeoutMs: number,
    timeoutMessage: string
): Promise<T> {
    if (!isStillActive() || signal?.aborted) {
        return Promise.reject(new TypstStageCancelledError());
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return Promise.reject(new TypstStageTimeoutError(timeoutMessage));
    }
    let opPromise: Promise<T>;
    try {
        opPromise = Promise.resolve(operation());
    } catch (syncErr) {
        return Promise.reject(syncErr);
    }
    opPromise.catch(() => {});

    let timer: ReturnType<typeof setTimeout> | undefined;
    let livenessPoll: ReturnType<typeof setInterval> | undefined;
    let onAbort: (() => void) | undefined;
    const cleanup = (): void => {
        if (timer !== undefined) { clearTimeout(timer); timer = undefined; }
        if (livenessPoll !== undefined) { clearInterval(livenessPoll); livenessPoll = undefined; }
        if (onAbort && signal) { signal.removeEventListener('abort', onAbort); onAbort = undefined; }
    };

    const guardPromise = new Promise<never>((_, reject) => {
        let settled = false;
        const fail = (err: Error): void => {
            if (settled) return;
            settled = true;
            cleanup();
            reject(err);
        };
        onAbort = () => fail(new TypstStageCancelledError());
        if (signal) {
            if (signal.aborted) {
                fail(new TypstStageCancelledError());
                return;
            }
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(() => fail(new TypstStageTimeoutError(timeoutMessage)), timeoutMs);
        livenessPoll = setInterval(() => {
            if (!isStillActive()) fail(new TypstStageCancelledError());
        }, 25);
    });

    return Promise.race([opPromise, guardPromise]).finally(cleanup);
}

/**
 * Render a Typst math block using transpilation → MathJax 4 SVG.
 * Used in QuickLook/Finder context without requiring Typst WASM or KaTeX fonts.
 */
export async function renderTypstViaTranspilation(
    typstCode: string,
    host?: HTMLElement,
    isCurrent: () => boolean = () => true,
    signal?: AbortSignal,
    timeoutMs?: number
): Promise<string> {
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) return '';
    const budgetMs = timeoutMs ?? DEFAULT_TYPST_RENDER_TIMEOUT_MS;
    const deadlineAt = Date.now() + Math.max(1, budgetMs);
    const latex = transpileTypstToLatex(typstCode);
    const loadMathEngine = typstMathEngineLoaderForTesting ?? (() => import('./math-engine'));
    let mathMod: typeof import('./math-engine');
    try {
        mathMod = await raceWithTypstDeadline(
            loadMathEngine,
            isStillActive,
            signal,
            deadlineAt - Date.now(),
            'Typst math engine load timed out'
        );
    } catch (err) {
        if (err instanceof TypstStageCancelledError || !isStillActive()) return '';
        throw new TypstDependencyLoadError(err instanceof Error ? err.message : String(err));
    }
    if (!isStillActive()) return '';
    const remainingMs = deadlineAt - Date.now();
    if (remainingMs <= 0) {
        throw new TypstStageTimeoutError('Typst transpilation math render timed out');
    }
    const id = `typst-transpile-${++typstTranspileCounter}`;
    const configuredMathTimeoutMs =
        typeof mathMod.getMathRenderTimeoutMs === 'function'
            ? mathMod.getMathRenderTimeoutMs()
            : DEFAULT_TYPST_RENDER_TIMEOUT_MS;
    const result = await mathMod.renderMathSources(
        [{ id, kind: 'tex', raw: typstCode, payload: latex, display: true, firstLine: 1, lastLine: 1 }],
        `typst-${typstTranspileCounter}`,
        host,
        isStillActive,
        { signal, timeoutMs: Math.min(remainingMs, configuredMathTimeoutMs) }
    );
    if (!isStillActive()) return '';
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
    signal?: AbortSignal,
    timeoutMs?: number
): Promise<string> {
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) return '';
    const budgetMs = timeoutMs ?? DEFAULT_TYPST_RENDER_TIMEOUT_MS;
    const deadlineAt = Date.now() + Math.max(1, budgetMs);
    const loadTypstNative = typstNativeLoaderForTesting ?? (() => import('./typst-native'));
    let nativeMod: typeof import('./typst-native');
    try {
        nativeMod = await raceWithTypstDeadline(
            loadTypstNative,
            isStillActive,
            signal,
            deadlineAt - Date.now(),
            'Typst native module load timed out'
        );
    } catch (err) {
        if (err instanceof TypstStageCancelledError || !isStillActive()) return '';
        throw new TypstDependencyLoadError(err instanceof Error ? err.message : String(err));
    }
    if (!isStillActive()) return '';
    const remainingMs = deadlineAt - Date.now();
    if (remainingMs <= 0) {
        throw new TypstStageTimeoutError('Typst native render timed out');
    }
    return nativeMod.renderTypstViaNative(typstCode, isStillActive, signal, { timeoutMs: remainingMs });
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
    signal?: AbortSignal,
    timeoutMs?: number
): Promise<string> {
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) return '';
    const deadlineAt = timeoutMs !== undefined ? Date.now() + Math.max(1, timeoutMs) : null;
    if (context === 'app') {
        try {
            const nativeBudget = deadlineAt !== null ? deadlineAt - Date.now() : undefined;
            const nativeHtml = await renderTypstViaNative(typstCode, isStillActive, signal, nativeBudget);
            if (!isStillActive()) return '';
            return nativeHtml;
        } catch (err) {
            if (err instanceof TypstStageCancelledError || !isStillActive()) return '';
            if (err instanceof Error && err.name === 'TypstCompileError') {
                return formatTypstError(typstCode, err);
            }
            if (isTypstTimeoutError(err)) {
                return formatTypstError(typstCode, err);
            }
            if (deadlineAt !== null && deadlineAt - Date.now() <= 0) {
                return formatTypstError(typstCode, new TypstStageTimeoutError('Typst native render timed out'));
            }
            // Fallback to transpilation ONLY when WASM runtime/module fails to load.
            // Never let a throwing logger bridge abort the fallback (W10-23).
            try {
                window.webkit?.messageHandlers?.logger?.postMessage('Typst native fallback');
            } catch { /* ignore */ }
        }
    }
    if (!isStillActive()) return '';
    try {
        const transpileBudget = deadlineAt !== null ? deadlineAt - Date.now() : undefined;
        const html = await renderTypstViaTranspilation(typstCode, host, isStillActive, signal, transpileBudget);
        if (!isStillActive()) return '';
        return `<div class="typst-math-block typst-transpiled">${html}</div>`;
    } catch (err) {
        if (err instanceof TypstStageCancelledError || !isStillActive()) return '';
        return formatTypstError(typstCode, err);
    }
}

function escapeHtml(value: string): string {
    return value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}
