import MarkdownIt from 'markdown-it';

export interface MathSource {
    kind?: 'tex' | 'mathml';
    id: string;
    raw: string;
    /** Container-relative raw text (without enclosing list markers or quote prefixes) for nested Markdown copy (WR-09). */
    nestedRaw?: string;
    payload: string;
    display: boolean;
    firstLine: number;
    lastLine: number;
}
interface MathMeta {
    raw: string;
    nestedRaw?: string;
    payload: string;
    display: boolean;
    localLine?: number;
    localOffset?: number;
    source?: MathSource;
    mathmlIdx?: number;
}

function escaped(source: string, position: number): boolean {
    let slashes = 0;
    while (position > 0 && source[--position] === '\\') slashes++;
    return slashes % 2 === 1;
}

export function stripTexComment(text: string): string {
    for (let i = 0; i < text.length; i++) {
        if (text[i] === '%' && !escaped(text, i)) {
            return text.slice(0, i);
        }
    }
    return text;
}

export function findUnescapedDisplayCloser(text: string, close: string): number {
    const active = stripTexComment(text);
    let idx = 0;
    while ((idx = active.indexOf(close, idx)) >= 0) {
        if (!escaped(active, idx)) return idx;
        // Advance by one code unit so a literal `\$` immediately preceding `$$` (`\$$$`)
        // still finds the unescaped closing `$$` starting at `idx + 1` (W23-18, W27-01).
        idx += 1;
    }
    return -1;
}

/**
 * Classifies a display-math line using the exact same comment and escape-parity semantics as
 * `flux_math_block` so Follow prefix scanning never disagrees with a full parse (W27-01).
 */
export function advanceDisplayMathLineState(
    openCloseToken: string | null,
    trimmedLine: string
): string | null {
    if (openCloseToken) {
        const closerIdx = findUnescapedDisplayCloser(trimmedLine, openCloseToken);
        if (closerIdx >= 0 && closerIdx === trimmedLine.length - openCloseToken.length) {
            return null;
        }
        return openCloseToken;
    }
    const environment = /^\\begin\{((?:equation|align|gather)\*?)\}/.exec(trimmedLine);
    const open = environment
        ? environment[0]
        : trimmedLine.startsWith('$$')
            ? '$$'
            : trimmedLine.startsWith('\\[')
                ? '\\['
                : '';
    if (!open) return null;
    const close = environment ? `\\end{${environment[1]}}` : open === '$$' ? '$$' : '\\]';
    const afterOpen = trimmedLine.slice(open.length);
    if (afterOpen.length > 0) {
        const firstClose = findUnescapedDisplayCloser(afterOpen, close);
        if (firstClose >= 0 && firstClose === afterOpen.length - close.length) {
            return null;
        }
    }
    return close;
}

const PROTECTED_HTML_TAG_NAMES = new Set([
    'code', 'pre', 'kbd', 'samp', 'var', 'script', 'style', 'textarea', 'svg', 'math',
]);
const VOID_HTML_TAG_NAMES = new Set([
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
    'link', 'meta', 'param', 'source', 'track', 'wbr',
]);
const KNOWN_INLINE_HTML_TAG_NAMES = new Set([
    ...PROTECTED_HTML_TAG_NAMES,
    ...VOID_HTML_TAG_NAMES,
    'a', 'abbr', 'b', 'bdi', 'bdo', 'cite', 'data', 'del', 'dfn', 'em',
    'i', 'ins', 'mark', 'picture', 'q', 'rp', 'rt', 'ruby', 's', 'small',
    'span', 'strong', 'sub', 'sup', 'time', 'u', 'video', 'audio', 'iframe',
    'div', 'p', 'details', 'summary', 'figure', 'figcaption', 'label', 'button',
]);

/**
 * Quote-aware parser for a leading CommonMark HTML start/end tag (W30-07, W35-01).
 * Validates tag and attribute syntax strictly so mathematical comparisons (`$x<y$`, `$<x>$`)
 * never match, while real HTML tags with quoted attributes (e.g. `<img src="price$old.png">`)
 * and void break/media elements (`<br>`, `<br/>`, `<hr>`) are recognized as complete spans.
 */
function parseLeadingHtmlTag(
    src: string,
    from = 0,
    limit = src.length
): { end: number; closing: boolean; name: string; selfClosing: boolean; hasQuotedAttr: boolean } | null {
    if (from >= limit || src[from] !== '<') return null;
    const head = /^<(\/?)([A-Za-z][A-Za-z0-9-]*)(?=[\s/>]|$)/.exec(src.slice(from, Math.min(limit, from + 40)));
    if (!head) return null;
    const closing = head[1] === '/';
    const name = head[2].toLowerCase();
    let i = from + head[0].length;
    if (closing) {
        while (i < limit && (src[i] === ' ' || src[i] === '\t' || src[i] === '\n' || src[i] === '\r')) {
            if (src[i] === '\n' && src[i + 1] === '\n') return null;
            i++;
        }
        if (i < limit && src[i] === '>') {
            return { end: i + 1, closing: true, name, selfClosing: false, hasQuotedAttr: false };
        }
        return null;
    }
    let hasQuotedAttr = false;
    while (i < limit) {
        const wsStart = i;
        while (i < limit && (src[i] === ' ' || src[i] === '\t' || src[i] === '\n' || src[i] === '\r')) {
            if (src[i] === '\n' && src[i + 1] === '\n') return null;
            i++;
        }
        if (i >= limit) return null;
        if (src[i] === '>') {
            return { end: i + 1, closing: false, name, selfClosing: false, hasQuotedAttr };
        }
        if (src[i] === '/' && i + 1 < limit && src[i + 1] === '>') {
            return { end: i + 2, closing: false, name, selfClosing: true, hasQuotedAttr };
        }
        // Attributes require intervening whitespace after tag name or previous attribute.
        if (i === wsStart) return null;
        const attrName = /^[A-Za-z_:][A-Za-z0-9_.:-]*/.exec(src.slice(i, Math.min(limit, i + 80)));
        if (!attrName) return null;
        i += attrName[0].length;
        const afterName = i;
        while (i < limit && (src[i] === ' ' || src[i] === '\t' || src[i] === '\n' || src[i] === '\r')) {
            if (src[i] === '\n' && src[i + 1] === '\n') return null;
            i++;
        }
        if (i < limit && src[i] === '=') {
            i++;
            while (i < limit && (src[i] === ' ' || src[i] === '\t' || src[i] === '\n' || src[i] === '\r')) {
                if (src[i] === '\n' && src[i + 1] === '\n') return null;
                i++;
            }
            if (i >= limit) return null;
            const quote = src[i];
            if (quote === '"' || quote === "'") {
                hasQuotedAttr = true;
                i++;
                while (i < limit && src[i] !== quote) {
                    if (src[i] === '\n' && src[i + 1] === '\n') return null;
                    i++;
                }
                if (i >= limit) return null;
                i++; // consume closing quote
            } else {
                const valStart = i;
                while (i < limit && !/[\s"'=<>`]/.test(src[i])) i++;
                if (i === valStart) return null;
            }
        } else {
            i = afterName;
        }
    }
    return null;
}

/**
 * Quote-aware parser for a leading HTML start/end tag belonging to `PROTECTED_HTML_TAG_NAMES` (W30-07).
 * Scans past quoted attribute values (`"..."` / `'...'`) before finding the closing `>` so a
 * quoted delimiter like `<code title="1/>2">` is never mistaken for a self-closing tag.
 */
function parseLeadingProtectedHtmlTag(
    src: string,
    from = 0,
    limit = src.length
): { end: number; closing: boolean; name: string; selfClosing: boolean } | null {
    if (from >= limit || src[from] !== '<') return null;
    const head = /^<\s*(\/?)\s*([a-z][a-z0-9-]*)(?=[\s/>])/i.exec(src.slice(from, Math.min(limit, from + 32)));
    if (!head) return null;
    const closing = head[1] === '/';
    const name = head[2].toLowerCase();
    if (!PROTECTED_HTML_TAG_NAMES.has(name)) return null;
    let i = from + head[0].length;
    let quote: '"' | "'" | null = null;
    while (i < limit) {
        const ch = src[i];
        if (quote) {
            if (ch === quote) quote = null;
        } else if (ch === '"' || ch === "'") {
            quote = ch;
        } else if (ch === '>') {
            let prev = i - 1;
            while (prev > from && (src[prev] === ' ' || src[prev] === '\t' || src[prev] === '\n' || src[prev] === '\r')) {
                prev--;
            }
            return {
                end: i + 1,
                closing,
                name,
                selfClosing: !closing && src[prev] === '/',
            };
        }
        i++;
    }
    return null;
}

/** Recognize math before Markdown escapes, leaving TeX interpretation to the engine. */
export function installMathSyntax(md: MarkdownIt, namespace = 'math'): MathSource[] {
    const sources: MathSource[] = [];

    // Incremental O(1)-amortized protected-tag, newline, and link-bracket-depth state per inline
    // parse state so dense emphasis/inline-token/formula paragraphs never rescale quadratically (W9-20).
    const protectedStateByInline = new WeakMap<object, { scannedCount: number; stack: string[] }>();
    const newlineCursorByInline = new WeakMap<object, { pos: number; lines: number }>();
    interface LinkDepthTracker {
        src: string;
        limit: number;
        pos: number;
        depth: number;
        depths: number[];
        unmatchedBacktickLengths: Set<number>;
        mathSpans: Map<number, number>;
    }
    interface SilentLinkDepthTracker {
        src: string;
        limit: number;
        basePos: number;
        baseDepth: number;
        pos: number;
        depth: number;
        depths: Map<number, number>;
        unmatchedBacktickLengths: Set<number>;
        mathSpans: Map<number, number>;
    }
    interface SilentOpaqueSpanStore {
        src: string;
        spans: Map<number, number>;
    }
    const committedLinkDepthByInline = new WeakMap<object, LinkDepthTracker>();
    const silentLinkDepthByInline = new WeakMap<object, SilentLinkDepthTracker>();
    const silentOpaqueSpansByInline = new WeakMap<object, SilentOpaqueSpanStore>();
    // Cache sorted linkify URL spans once per inline state and input bound so dense currency/URL
    // paragraphs never re-run linkify.match quadratically across every `$` (R41 F-01).
    const linkifySpansByInline = new WeakMap<object, {
        src: string;
        limit: number;
        spans: Array<{ index: number; lastIndex: number }>;
    }>();

    function getLinkifySpans(state: {
        src: string;
        posMax: number;
        md: MarkdownIt;
    }): Array<{ index: number; lastIndex: number }> {
        const limit = state.posMax;
        let cached = linkifySpansByInline.get(state);
        if (!cached || cached.src !== state.src || cached.limit !== limit) {
            let spans: Array<{ index: number; lastIndex: number }> = [];
            if (state.md.options.linkify && state.md.linkify) {
                const input = limit === state.src.length ? state.src : state.src.slice(0, limit);
                const matched = state.md.linkify.match(input);
                if (matched && matched.length > 0) {
                    spans = matched.map(m => ({ index: m.index, lastIndex: m.lastIndex }));
                    for (let i = 1; i < spans.length; i++) {
                        if (spans[i].index < spans[i - 1].index) {
                            spans.sort((a, b) => a.index - b.index || a.lastIndex - b.lastIndex);
                            break;
                        }
                    }
                }
            }
            cached = { src: state.src, limit, spans };
            linkifySpansByInline.set(state, cached);
        }
        return cached.spans;
    }

    function getCommittedTracker(state: { src: string; posMax: number }): LinkDepthTracker {
        let tracker = committedLinkDepthByInline.get(state);
        if (!tracker || tracker.src !== state.src) {
            tracker = {
                src: state.src,
                limit: state.posMax,
                pos: 0,
                depth: 0,
                depths: [0],
                unmatchedBacktickLengths: new Set<number>(),
                mathSpans: new Map<number, number>(),
            };
            committedLinkDepthByInline.set(state, tracker);
        } else if (tracker.limit !== state.posMax) {
            if (state.posMax < tracker.pos) {
                tracker.pos = 0;
                tracker.depth = 0;
                tracker.depths = [0];
            }
            tracker.unmatchedBacktickLengths.clear();
            tracker.limit = state.posMax;
        }
        return tracker;
    }

    function advanceDepthScan(
        src: string,
        limit: number,
        startPos: number,
        startDepth: number,
        boundedTarget: number,
        unmatchedBacktickLengths: Set<number>,
        mathSpans: Map<number, number>,
        extraMathSpans: Map<number, number> | null,
        silentOpaqueSpans: Map<number, number> | null,
        writeDepth: (index: number, depth: number) => void
    ): { pos: number; depth: number } {
        let p = startPos;
        let depth = startDepth;
        while (p < boundedTarget) {
            const skippedMathEnd = mathSpans.get(p) ?? extraMathSpans?.get(p) ?? silentOpaqueSpans?.get(p);
            if (skippedMathEnd !== undefined && skippedMathEnd > p && skippedMathEnd <= limit) {
                const stop = Math.min(skippedMathEnd, boundedTarget);
                for (let k = p; k < stop; k++) writeDepth(k, depth);
                if (skippedMathEnd <= boundedTarget) {
                    p = skippedMathEnd;
                    continue;
                }
                p = stop;
                break;
            }
            const c = src[p];
            if (c === '\\') {
                writeDepth(p, depth);
                if (p + 1 <= limit) writeDepth(p + 1, depth);
                p += 2;
                continue;
            }
            if (c === '`') {
                let runEnd = p + 1;
                while (runEnd < limit && src[runEnd] === '`') runEnd++;
                const runLen = runEnd - p;
                let matchedCodeEnd = -1;
                if (!unmatchedBacktickLengths.has(runLen)) {
                    let q = runEnd;
                    while (q < limit) {
                        if (src[q] === '`') {
                            let cEnd = q + 1;
                            while (cEnd < limit && src[cEnd] === '`') cEnd++;
                            if (cEnd - q === runLen) { matchedCodeEnd = cEnd; break; }
                            q = cEnd;
                        } else {
                            q++;
                        }
                    }
                    if (matchedCodeEnd < 0) unmatchedBacktickLengths.add(runLen);
                }
                const spanEnd = matchedCodeEnd >= 0 ? matchedCodeEnd : runEnd;
                for (let k = p; k < spanEnd; k++) writeDepth(k, depth);
                p = spanEnd;
                continue;
            }
            writeDepth(p, depth);
            if (c === '[') depth++;
            else if (c === ']' && depth > 0) depth--;
            p++;
        }
        writeDepth(p, depth);
        return { pos: p, depth };
    }

    function getLinkBracketDepth(state: { src: string; posMax: number }, target: number, silent: boolean): number {
        const committed = getCommittedTracker(state);
        const boundedTarget = Math.max(0, Math.min(target, state.posMax));
        if (!silent) {
            if (boundedTarget < committed.depths.length) {
                return committed.depths[boundedTarget];
            }
            const res = advanceDepthScan(
                committed.src,
                committed.limit,
                committed.pos,
                committed.depth,
                boundedTarget,
                committed.unmatchedBacktickLengths,
                committed.mathSpans,
                null,
                null,
                (idx, d) => { committed.depths[idx] = d; }
            );
            committed.pos = res.pos;
            committed.depth = res.depth;
            return committed.depths[boundedTarget];
        }
        // Keep speculative (silent) Markdown link scans isolated from committed state while
        // preserving O(n) amortized scanning across monotonic silent loops (W9-20, W22-02).
        if (boundedTarget < committed.depths.length) {
            return committed.depths[boundedTarget];
        }
        let spec = silentLinkDepthByInline.get(state);
        if (
            !spec
            || spec.src !== state.src
            || spec.limit !== state.posMax
            || spec.basePos !== committed.pos
            || spec.baseDepth !== committed.depth
            || boundedTarget < spec.pos
        ) {
            spec = {
                src: state.src,
                limit: state.posMax,
                basePos: committed.pos,
                baseDepth: committed.depth,
                pos: committed.pos,
                depth: committed.depth,
                depths: new Map<number, number>([[committed.pos, committed.depth]]),
                unmatchedBacktickLengths: new Set<number>(committed.unmatchedBacktickLengths),
                mathSpans: new Map<number, number>(),
            };
            silentLinkDepthByInline.set(state, spec);
        }
        const cached = spec.depths.get(boundedTarget);
        if (cached !== undefined) return cached;
        const silentOpaqueStore = silentOpaqueSpansByInline.get(state);
        const activeSilentOpaqueSpans = (silentOpaqueStore && silentOpaqueStore.src === state.src)
            ? silentOpaqueStore.spans
            : null;
        const res = advanceDepthScan(
            spec.src,
            spec.limit,
            spec.pos,
            spec.depth,
            boundedTarget,
            spec.unmatchedBacktickLengths,
            committed.mathSpans,
            spec.mathSpans,
            activeSilentOpaqueSpans,
            (idx, d) => { spec!.depths.set(idx, d); }
        );
        spec.pos = res.pos;
        spec.depth = res.depth;
        return spec.depths.get(boundedTarget) ?? spec.depth;
    }

    /** Records an opaque inline HTML or autolink span so brackets inside it never affect link depth (W28-02). */
    function recordConsumedOpaqueSpan(
        state: { src: string; posMax: number },
        spanStart: number,
        spanEnd: number,
        silent: boolean
    ): void {
        if (spanEnd <= spanStart) return;
        const boundedEnd = Math.min(spanEnd, state.posMax);
        if (!silent) {
            const committed = getCommittedTracker(state);
            committed.mathSpans.set(spanStart, boundedEnd);
            if (committed.pos > spanStart) {
                committed.depths.length = Math.min(committed.depths.length, spanStart + 1);
                committed.pos = spanStart;
                committed.depth = committed.depths[spanStart] ?? 0;
            }
            return;
        }
        let store = silentOpaqueSpansByInline.get(state);
        if (!store || store.src !== state.src) {
            store = { src: state.src, spans: new Map<number, number>() };
            silentOpaqueSpansByInline.set(state, store);
        }
        const prev = store.spans.get(spanStart);
        if (prev !== boundedEnd) {
            store.spans.set(spanStart, boundedEnd);
            const spec = silentLinkDepthByInline.get(state);
            if (spec && spec.pos > spanStart) {
                silentLinkDepthByInline.delete(state);
            }
        }
    }

    /** Advances link-bracket depth past a matched math span without altering outer depth (W22-02). */
    function recordConsumedMathSpan(
        state: { src: string; posMax: number },
        spanStart: number,
        spanEnd: number,
        outerDepth: number,
        silent: boolean
    ): void {
        if (spanEnd <= spanStart) return;
        const boundedEnd = Math.min(spanEnd, state.posMax);
        if (!silent) {
            const committed = getCommittedTracker(state);
            committed.mathSpans.set(spanStart, boundedEnd);
            if (committed.depths.length > spanStart + 1) {
                committed.depths.length = spanStart + 1;
            }
            for (let k = spanStart; k <= boundedEnd; k++) {
                committed.depths[k] = outerDepth;
            }
            committed.pos = boundedEnd;
            committed.depth = outerDepth;
            return;
        }
        const spec = silentLinkDepthByInline.get(state);
        if (spec && spec.src === state.src && spec.limit === state.posMax) {
            spec.mathSpans.set(spanStart, boundedEnd);
            for (let k = spanStart; k <= boundedEnd; k++) {
                spec.depths.set(k, outerDepth);
            }
            spec.pos = Math.max(spec.pos, boundedEnd);
            spec.depth = outerDepth;
        }
    }
    function countNewlinesIncremental(state: { src: string }, endExclusive: number): number {
        let cursor = newlineCursorByInline.get(state);
        if (!cursor || endExclusive < cursor.pos) {
            cursor = { pos: 0, lines: 0 };
            newlineCursorByInline.set(state, cursor);
        }
        const src = state.src;
        for (let i = cursor.pos; i < endExclusive; i++) {
            if (src.charCodeAt(i) === 10) cursor.lines++;
        }
        cursor.pos = endExclusive;
        return cursor.lines;
    }
    function isInsideProtectedHTMLTag(state: { tokens: Array<{ type: string; content: string }> }): boolean {
        let tracker = protectedStateByInline.get(state);
        if (!tracker || state.tokens.length < tracker.scannedCount) {
            tracker = { scannedCount: 0, stack: [] };
            protectedStateByInline.set(state, tracker);
        }
        const tokens = state.tokens;
        while (tracker.scannedCount < tokens.length) {
            const token = tokens[tracker.scannedCount++];
            if (token.type !== 'html_inline') continue;
            const tag = parseLeadingProtectedHtmlTag(token.content);
            if (!tag) continue;
            if (tag.closing) {
                const index = tracker.stack.lastIndexOf(tag.name);
                if (index >= 0) tracker.stack.splice(index);
            } else if (!tag.selfClosing) {
                tracker.stack.push(tag.name);
            }
        }
        return tracker.stack.length > 0;
    }

    md.core.ruler.before('normalize', 'flux_math_original_lines', state => {
        const mathEnv = state.env as {
            __fluxMathOriginalLines?: string[];
            __fluxMathScannedRefDefs?: Set<string>;
        };
        mathEnv.__fluxMathOriginalLines = state.src.match(/[^\r\n]*(?:\r\n|\r|\n|$)/g) || [];
        delete mathEnv.__fluxMathScannedRefDefs;
    });

    md.inline.ruler.before('escape', 'flux_math_inline', (state, silent) => {
        const start = state.pos;
        const ch = state.src[start];
        // Fast bail-out BEFORE touching token history or slicing when current char cannot start math.
        if (ch !== '$' && ch !== '\\') return false;

        if (ch === '\\') {
            const next = state.src[start + 1];
            if (next !== '(' && next !== 'e' && next !== 'r') return false;
        }

        if (isInsideProtectedHTMLTag(state)) return false;

        if (ch === '\\' && (state.src.startsWith('\\ref{', start) || state.src.startsWith('\\eqref{', start))) {
            const closeBrace = state.src.indexOf('}', start + 5);
            if (closeBrace > start && closeBrace < state.posMax) {
                const candidate = state.src.slice(start, closeBrace + 1);
                const reference = /^\\(?:eqref|ref)\{[^{}\n]+\}$/.exec(candidate);
                if (reference) {
                    if (!silent) {
                        const token = state.push('flux_math_inline', 'math', 0);
                        token.content = reference[0];
                        token.meta = {
                            raw: reference[0], payload: reference[0], display: false, localOffset: start,
                            localLine: countNewlinesIncremental(state, start)
                        } satisfies MathMeta;
                    }
                    state.pos += reference[0].length;
                    return true;
                }
            }
        }

        const open = state.src.startsWith('\\(', start) ? '\\(' : ch === '$' ? '$' : '';
        if (!open || (open === '$' && (state.src[start - 1] === '$' || state.src[start + 1] === '$' || /\s/.test(state.src[start + 1] || ' ')))) return false;
        const close = open === '$' ? '$' : '\\)';
        const limit = state.posMax;
        let end = -1;
        const openLinkBracketDepth = getLinkBracketDepth(state, start, silent);
        const skipMatchedCodeSpan = (from: number): number => {
            let runEnd = from + 1;
            while (runEnd < limit && state.src[runEnd] === '`') runEnd++;
            const runLen = runEnd - from;
            let q = runEnd;
            while (q < limit) {
                if (state.src[q] === '`') {
                    let cEnd = q + 1;
                    while (cEnd < limit && state.src[cEnd] === '`') cEnd++;
                    if (cEnd - q === runLen) return cEnd;
                    q = cEnd;
                } else {
                    q++;
                }
            }
            return runEnd;
        };

        const skipTexComment = (from: number): number => {
            let pos = from + 1;
            while (pos < limit && state.src[pos] !== '\n' && state.src[pos] !== '\r') pos++;
            return pos;
        };

        // W32-05: Strip matched inline code spans and paired Markdown emphasis spans from prose
        // between a currency amount and a link or void HTML tag so `*` / `_` emphasis delimiters
        // never disable currency protection while preserving real math operators like `$5 * x$`.
        const stripFormattingFromCurrencyPrefix = (raw: string): string => {
            let out = '';
            let i = 0;
            while (i < raw.length) {
                const ch = raw[i];
                if (ch === '\\' && i + 1 < raw.length) {
                    out += raw[i + 1];
                    i += 2;
                    continue;
                }
                if (ch === '`') {
                    let ticks = 1;
                    while (i + ticks < raw.length && raw[i + ticks] === '`') ticks++;
                    const closeIdx = raw.indexOf('`'.repeat(ticks), i + ticks);
                    if (closeIdx >= 0) {
                        out += ' ';
                        i = closeIdx + ticks;
                        continue;
                    }
                }
                if (ch === '*' || ch === '_') {
                    let run = 1;
                    while (i + run < raw.length && raw[i + run] === ch && run < 3) run++;
                    const prev = i > 0 ? raw[i - 1] : '';
                    const next = i + run < raw.length ? raw[i + run] : '';
                    const isIntrawordUnderscore = ch === '_' && /\w/.test(prev) && /\w/.test(next);
                    if (next && !/\s/.test(next) && !isIntrawordUnderscore) {
                        const delim = ch.repeat(run);
                        let search = i + run;
                        let matchedClose = -1;
                        while (search < raw.length) {
                            const idx = raw.indexOf(delim, search);
                            if (idx < 0) break;
                            const beforeClose = raw[idx - 1];
                            const afterClose = raw[idx + run] || '';
                            const validEnd = beforeClose && !/\s/.test(beforeClose)
                                && !(ch === '_' && /\w/.test(beforeClose) && /\w/.test(afterClose));
                            if (validEnd && idx > i + run) {
                                matchedClose = idx;
                                break;
                            }
                            search = idx + 1;
                        }
                        if (matchedClose >= 0) {
                            out += stripFormattingFromCurrencyPrefix(raw.slice(i + run, matchedClose));
                            i = matchedClose + run;
                            continue;
                        }
                    }
                }
                out += ch;
                i++;
            }
            return out;
        };

        // Detect complete protected HTML tags (e.g. `<code>`, `<kbd>`, `<pre>`, `</code>`),
        // complete quoted HTML tags (e.g. `<img src="price$old.png">`), and void break/media
        // elements (`<br>`, `<hr>`, `<img>`) so currency `$5` never pairs across an HTML image
        // or line break while genuine comparisons (`$x<y$`) stay intact (W13-08, W30-07, W35-01).
        const HTML_COMMENT_AT_START = /^<!--[\s\S]*?-->/;
        const checkHtmlBoundary = (from: number): 'abort' | number => {
            if (parseLeadingProtectedHtmlTag(state.src, from, limit)) return 'abort';
            const slice = state.src.slice(from, limit);
            const comment = HTML_COMMENT_AT_START.exec(slice);
            if (comment) return from + comment[0].length;
            if (open === '$') {
                const htmlTag = parseLeadingHtmlTag(state.src, from, limit);
                if (htmlTag && (KNOWN_INLINE_HTML_TAG_NAMES.has(htmlTag.name) || htmlTag.hasQuotedAttr)) {
                    if (!htmlTag.closing && VOID_HTML_TAG_NAMES.has(htmlTag.name)) {
                        const prefix = state.src.slice(start + 1, from);
                        const currencyHead = /^\d+(?:,\d+)*(?:\.\d+)?/.exec(prefix);
                        if (currencyHead) {
                            const tail = prefix.slice(currencyHead[0].length);
                            const validBoundary = tail.length === 0
                                || /^[\s/,，،;；؛:：.。۔!！?？؟\-–—、\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]/u.test(tail);
                            if (validBoundary) {
                                const cleaned = stripFormattingFromCurrencyPrefix(tail);
                                if (!/[\\^_=+*]/.test(cleaned)) {
                                    return 'abort';
                                }
                            }
                        }
                    }
                    return htmlTag.end;
                }
            }
            return from + 1;
        };

        // Check whether a `$` at `pos` is actually the opening delimiter of a complete inner `$...$`
        // wrapped in a Markdown emphasis/strike run or link label that started after `start` (W14-02).
        const findInnerDollarClose = (innerOpen: number, stopAt: number): number => {
            if (innerOpen + 1 >= stopAt || /\s/.test(state.src[innerOpen + 1]) || state.src[innerOpen + 1] === '$') {
                return -1;
            }
            let p = innerOpen + 1;
            while (p < stopAt) {
                const ch2 = state.src[p];
                if (ch2 === '\\') { p += 2; continue; }
                if (ch2 === '%') { p = skipTexComment(p); continue; }
                if (ch2 === '`') { p = skipMatchedCodeSpan(p); continue; }
                if (ch2 === '\n' && state.src[p + 1] === '\n') return -1;
                if (ch2 === '$') {
                    const ok = !/\s/.test(state.src[p - 1])
                        && !/\d/.test(state.src[p + 1] || '')
                        && state.src[p + 1] !== '$';
                    return ok ? p : -1;
                }
                p++;
            }
            return -1;
        };

        // Shared leading currency prefix parser used by both `stealsInnerDelimitedMath` (R43 F-06)
        // and `currencyLinkDestContains` (R43 F-05). Handles integer, decimal, and leading-decimal
        // amounts (`$5`, `$5.50`, `$.50`), optional unit (`/mo`, `/月`) or compact surcharge
        // (`+tax`, `+VAT`, `+税`), and matching enclosing/formatting closers (`($5)`, `**$5**`, `**($5)**`)
        // while leaving genuine formulas (`$.5+x$`, `($5+x$)`, `$5+x$`) unrecognized.
        const parseLeadingCurrencyPrefix = (
            between: string
        ): {
            consumedLength: number;
            suffixText: string | null;
            afterSuffix: string;
            rawRestAfterAmount: string;
        } | null => {
            const currencyAmount = /^(?:\p{Nd}+(?:,\p{Nd}+)*(?:\.\p{Nd}+)?|\.\p{Nd}+)(?:[kKmMbBtT])?/u.exec(between);
            if (!currencyAmount) return null;
            const enclosingPairs: Record<string, string> = {
                '(': ')',
                '（': '）',
                '[': ']',
                '【': '】',
                '「': '」',
                '『': '』',
                '"': '"',
                '“': '”',
                "'": "'",
                '‘': '’',
            };
            const symmetricFormatters = ['***', '**', '*', '___', '__', '_', '~~', '==', '++'] as const;
            const expectedClosers: string[] = [];
            let openPos = start;
            while (openPos > 0) {
                const prevCh = state.src[openPos - 1];
                let matched = false;
                for (const fmt of symmetricFormatters) {
                    if (openPos >= fmt.length && state.src.slice(openPos - fmt.length, openPos) === fmt) {
                        const beforeFmt = openPos - fmt.length - 1;
                        if (beforeFmt >= 0 && state.src[beforeFmt] === '\\') continue;
                        expectedClosers.push(fmt);
                        openPos -= fmt.length;
                        matched = true;
                        break;
                    }
                }
                if (matched) continue;
                const paired = enclosingPairs[prevCh];
                if (paired && !(openPos >= 2 && state.src[openPos - 2] === '\\')) {
                    expectedClosers.push(paired);
                    openPos -= 1;
                    continue;
                }
                break;
            }
            const boundaryAfterPriceRe = /^[\s,，،;；؛:：.。۔!！?？؟\-–—、\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]/u;
            const unitBoundaryRe = /^[\s,，،;；؛:：.。۔!！?？؟\-–—、([{"'“‘«「『（]/u;
            const canCloseSequence = (tail: string): { matchedLen: number; remaining: string } => {
                let pos = 0;
                for (const closer of expectedClosers) {
                    if (tail.startsWith(closer, pos)) {
                        pos += closer.length;
                    } else {
                        break;
                    }
                }
                return { matchedLen: pos, remaining: tail.slice(pos) };
            };
            const afterUnitBoundaryOk = (tail: string): boolean => {
                const closed = canCloseSequence(tail);
                if (closed.matchedLen > 0) {
                    return closed.remaining.length === 0 || boundaryAfterPriceRe.test(closed.remaining);
                }
                return unitBoundaryRe.test(tail);
            };

            const rawRestAfterAmount = between.slice(currencyAmount[0].length);
            const unitMatch = /^\/([\p{L}][\p{L}\p{N}_.-]*)/u.exec(rawRestAfterAmount);
            const validUnitMatch = unitMatch && afterUnitBoundaryOk(rawRestAfterAmount.slice(unitMatch[0].length)) ? unitMatch : null;
            const surchargeMatch = validUnitMatch
                ? null
                : /^\+((?:[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]+|\p{L}\p{M}*\p{L}[\p{L}\p{M}\p{N}_-]*))/u.exec(rawRestAfterAmount);
            const validSurchargeMatch = surchargeMatch && afterUnitBoundaryOk(rawRestAfterAmount.slice(surchargeMatch[0].length)) ? surchargeMatch : null;
            const suffixMatch = validUnitMatch ?? validSurchargeMatch;
            const tailAfterSuffix = suffixMatch ? rawRestAfterAmount.slice(suffixMatch[0].length) : rawRestAfterAmount;
            const closed = canCloseSequence(tailAfterSuffix);
            const closedEnclosingPrice = closed.matchedLen > 0
                && closed.remaining.length > 0
                && boundaryAfterPriceRe.test(closed.remaining);
            const effectiveTail = closedEnclosingPrice ? closed.remaining : tailAfterSuffix;
            const consumedLength = currencyAmount[0].length
                + (suffixMatch ? suffixMatch[0].length : 0)
                + (closedEnclosingPrice ? closed.matchedLen : 0);
            const startsWithBoundary = suffixMatch !== null
                || closedEnclosingPrice
                || (rawRestAfterAmount.length > 0 && boundaryAfterPriceRe.test(rawRestAfterAmount));
            if (!startsWithBoundary) return null;
            return {
                consumedLength,
                suffixText: suffixMatch ? suffixMatch[1] : null,
                afterSuffix: effectiveTail,
                rawRestAfterAmount: closedEnclosingPrice ? closed.remaining : rawRestAfterAmount,
            };
        };

        const stealsInnerDelimitedMath = (candidateClose: number, bracketDepth: number): boolean => {
            // Only an unescaped `$` that could itself open inline math can be stolen from an inner span.
            const innerClose = findInnerDollarClose(candidateClose, limit);
            if (innerClose < 0) return false;

            // Case 1: Crossed an unclosed Markdown link/image `[` before `candidateClose`,
            // and the matching `]` appears after the inner `$...$` closes (e.g. `Costs $5; see [$x$](price.md).`).
            if (bracketDepth > 0) {
                let depth = bracketDepth;
                for (let q = innerClose + 1; q < limit; q++) {
                    const ch2 = state.src[q];
                    if (ch2 === '\\') { q++; continue; }
                    if (ch2 === '[') depth++;
                    else if (ch2 === ']') {
                        depth--;
                        if (depth === 0) return true;
                    }
                }
            }

            // Case 2: Immediately preceded by a left-flanking Markdown emphasis/strikethrough/mark/ins run
            // (`*`, `**`, `***`, `_`, `__`, `~~`, `==`, `++`) that began after `start`, and a matching closing run
            // appears after the inner `$...$` closes (e.g. `Only $5 for **$x$**.`, `Only $5 for ==$x$==.`, `Only $5 for ++$x$++.`) (W14-02, W20-10).
            // Require length >= 2 for `=` and `+` so single math operators (`$5 + x$`, `$5 = x$`) stay valid.
            const prev = state.src[candidateClose - 1];
            if (prev === '*' || prev === '_' || prev === '~' || prev === '=' || prev === '+') {
                let runStart = candidateClose - 1;
                while (runStart > start && state.src[runStart - 1] === prev) runStart--;
                const runLen = candidateClose - runStart;
                const minRunLen = (prev === '=' || prev === '+') ? 2 : 1;
                const beforeRun = runStart > 0 ? state.src[runStart - 1] : '';
                const leftBoundaryOk = runLen >= minRunLen
                    && runStart > start + 1
                    && (!beforeRun || /[\s([{"'“‘\-–—:;,.!?/]/.test(beforeRun));
                if (leftBoundaryOk) {
                    const closingRun = prev.repeat(runLen);
                    let q = innerClose + 1;
                    while (q < limit) {
                        if (state.src[q] === '\\') { q += 2; continue; }
                        if (state.src[q] === '\n' && state.src[q + 1] === '\n') break;
                        if (state.src.startsWith(closingRun, q) && state.src[q - 1] !== prev && state.src[q + runLen] !== prev) {
                            return true;
                        }
                        q++;
                    }
                }
            }
            // Case 3: When the outer `$` opens a currency-like amount (e.g. `Price $5 ($x$).` or
            // `Price $5 and “$x$”`) and `candidateClose` is immediately preceded by `(` or an opening
            // quote whose matching closer appears after the complete inner `$...$`, closing here
            // would consume the inner formula's opener (W17-06, W18-15).
            const quotePairs: Record<string, string> = {
                '(': ')',
                '（': '）',
                '“': '”',
                '‘': '’',
                '"': '"',
                "'": "'",
                '«': '»',
                '「': '」',
                '『': '』',
            };
            const expectedCloser = prev ? quotePairs[prev] : undefined;
            if (expectedCloser && candidateClose - 1 > start) {
                const between = state.src.slice(start + 1, candidateClose - 1);
                const beforeDelim = state.src[candidateClose - 2] || '';
                // WR-01 & R41 F-05: Recognize unit-price (`/month`, `/月`) and compact surcharge
                // (`+VAT`, `+tax`, `+税`) prefixes before a parenthesized/quoted complete inner
                // formula while keeping single arithmetic equations like `$5+x$` and `$5/x$` intact.
                const hasUnitOrSurchargeAtParen = (prev === '(' || prev === '（')
                    && /^\d[\d,.]*(?:\/|\+)(?:[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]+|\p{L}\p{M}*\p{L}[\p{L}\p{M}\p{N}_-]*)(?:[\s,;:\-–—]|$)/u.test(between);
                const looksLikeCurrencyPrefix = hasUnitOrSurchargeAtParen
                    || (/^\d[\d,.]*(?:(?:\/|\+)(?:[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]+|\p{L}\p{M}*\p{L}[\p{L}\p{M}\p{N}_-]*)|\/[\p{L}\p{N}_-]+)?(?:[\s,;:\-–—]|$)/u.test(between)
                        && /[\s([{"'“‘«「『（\-–—:;,.!?/，。；：、]/u.test(beforeDelim));
                if (looksLikeCurrencyPrefix) {
                    if (prev === '(' || prev === '（') {
                        const openP = prev;
                        const closeP = expectedCloser;
                        let parenDepth = 1;
                        for (let q = innerClose + 1; q < limit; q++) {
                            const ch2 = state.src[q];
                            if (ch2 === '\\') { q++; continue; }
                            if (ch2 === '\n' && state.src[q + 1] === '\n') break;
                            if (ch2 === openP) parenDepth++;
                            else if (ch2 === closeP) {
                                parenDepth--;
                                if (parenDepth === 0) return true;
                            }
                        }
                    } else {
                        for (let q = innerClose + 1; q < limit; q++) {
                            const ch2 = state.src[q];
                            if (ch2 === '\\') { q++; continue; }
                            if (ch2 === '\n' && state.src[q + 1] === '\n') break;
                            if (ch2 === expectedCloser) return true;
                        }
                    }
                }
            }
            // Case 4: Immediately preceded by a paired inline HTML opening tag (e.g. `<em>$x$</em>`,
            // `<strong>$x$</strong>`, `<span>$x$</span>`) that started after `start` and has a matching
            // closing tag after the complete inner `$...$` (W21-11).
            if (prev === '>' && candidateClose - 1 > start) {
                const VOID_HTML_TAGS = new Set([
                    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
                    'link', 'meta', 'param', 'source', 'track', 'wbr',
                ]);
                let tagStart = -1;
                for (let k = candidateClose - 2; k > start; k--) {
                    const ch2 = state.src[k];
                    if (ch2 === '>') break;
                    if (ch2 === '\n' && state.src[k - 1] === '\n') break;
                    if (ch2 === '<') {
                        tagStart = k;
                        break;
                    }
                }
                if (tagStart > start) {
                    const tagSlice = state.src.slice(tagStart, candidateClose);
                    const openMatch = /^<([a-z][a-z0-9-]*)(?:\s[^<>]*)?>$/i.exec(tagSlice);
                    if (openMatch && !/\/\s*>$/.test(tagSlice)) {
                        const tagName = openMatch[1].toLowerCase();
                        if (!VOID_HTML_TAGS.has(tagName)) {
                            const openTagRe = new RegExp(`^<${tagName}(?=[\\s/>])[^>]*>`, 'i');
                            const closeTagRe = new RegExp(`^</${tagName}\\s*>`, 'i');
                            let depth = 1;
                            let q = innerClose + 1;
                            while (q < limit) {
                                const ch2 = state.src[q];
                                if (ch2 === '\n' && state.src[q + 1] === '\n') break;
                                if (ch2 === '<') {
                                    const rem = state.src.slice(q, limit);
                                    const cm = closeTagRe.exec(rem);
                                    if (cm) {
                                        depth--;
                                        if (depth === 0) return true;
                                        q += cm[0].length;
                                        continue;
                                    }
                                    const om = openTagRe.exec(rem);
                                    if (om && !/\/\s*>$/.test(om[0])) {
                                        depth++;
                                        q += om[0].length;
                                        continue;
                                    }
                                }
                                q++;
                            }
                        }
                    }
                }
            }
            // Case 5: Outer `$` starts a currency amount followed by prose, CJK/Arabic text, or a
            // Markdown link/punctuation boundary and `candidateClose` opens an independently complete
            // inner `$...$` formula (e.g. `售价 $5，面积为$x^2$。`, `Price **$5**. Total=$x$.`,
            // `Price $.50, total=$x$.`) (W24-08, W31-05, R43 F-06).
            const between = state.src.slice(start + 1, candidateClose);
            const innerBody = state.src.slice(candidateClose + 1, innerClose);
            const parsedCurrency = /[\p{L}\p{N}\p{Sm}\\]/u.test(innerBody)
                ? parseLeadingCurrencyPrefix(between)
                : null;
            if (parsedCurrency) {
                const rawRest = parsedCurrency.rawRestAfterAmount;
                const rest = parsedCurrency.suffixText !== null
                    ? `${parsedCurrency.suffixText} ${parsedCurrency.afterSuffix}`
                    : parsedCurrency.afterSuffix;
                {
                    const hasMarkdownLink = /\]\([^)]*\)/.test(rest);
                    // W30-06: Strip complete inline Markdown constructs (matched backtick code spans,
                    // links, paired `==...==` marks, paired `++...++` insertions, and balanced emphasis)
                    // before checking for math operators so prose formatting between a price and
                    // formula (e.g. `价格为$5，==折扣==为$x$。`, `++折扣++`, `` `rate_id` ``) does not
                    // look like math syntax, while keeping `$5 + x$` and `$5 = y$` as math (W29-10).
                    let restWithoutCode = '';
                    for (let ci = 0; ci < rest.length;) {
                        if (rest[ci] === '`') {
                            let runEnd = ci + 1;
                            while (runEnd < rest.length && rest[runEnd] === '`') runEnd++;
                            const runLen = runEnd - ci;
                            let q = runEnd;
                            let closed = -1;
                            while (q < rest.length) {
                                if (rest[q] === '`') {
                                    let cEnd = q + 1;
                                    while (cEnd < rest.length && rest[cEnd] === '`') cEnd++;
                                    if (cEnd - q === runLen) { closed = cEnd; break; }
                                    q = cEnd;
                                } else {
                                    q++;
                                }
                            }
                            if (closed >= 0) {
                                restWithoutCode += ' ';
                                ci = closed;
                                continue;
                            }
                            restWithoutCode += rest.slice(ci, runEnd);
                            ci = runEnd;
                            continue;
                        }
                        restWithoutCode += rest[ci++];
                    }
                    const restWithoutLinks = restWithoutCode.replace(/\[[^\]]*\]\([^)]*\)/g, ' ');
                    const restWithoutEmphasis = restWithoutLinks
                        .replace(/==(?=[^\s=$])([^$]*?[^\s=$])==/g, ' $1 ')
                        .replace(/\+\+(?=[^\s+$])([^$]*?[^\s+$])\+\+/g, ' $1 ')
                        .replace(/(\*{1,3})(?=[^\s*$])([^$]*?[^\s*$])\1/g, ' $2 ')
                        .replace(/(^|[\s,，،;；؛:：.。۔!！?？؟\-–—、([{"'“‘])(_{1,3})(?=[^\s_$])([^$]*?[^\s_$])\2(?=$|[\s,，،;；؛:：.。۔!！?？؟\-–—、)\]}"'”’])/g, '$1 $3 ');
                    const hasMathSyntaxBase = /[\\^_=+*]/.test(restWithoutEmphasis);
                    // F-09 & R40 F-08: Recognize a prose-labelled formula after a currency clause
                    // (e.g. `Price $5. Total=$x^2$.`, `Price $5, y=$x$.`, `Prix $5, coût=$x$.`,
                    // `售价 $5，折后价=$x$。`) where a trailing assignment `=` precedes a complete
                    // inner `$...$` formula, while keeping genuine `$5 + x$`, `$5/x$`, and `$5 = y$`
                    // math untouched.
                    const trailingLabelEq = /^([\s\S]*?)[\s]*=$/.exec(restWithoutEmphasis);
                    const prefixBeforeEq = trailingLabelEq ? trailingLabelEq[1] : restWithoutEmphasis;
                    const unicodeProseWordRe = /(?:^|[\s,،;؛:(\[{'"“‘\-–—.!?。！？])(\p{L}\p{M}*\p{L}[\p{L}\p{M}]*)(?=$|[\s,،.;؛:!?؟)\]}'"”’\-–—])/u;
                    const hasProseClauseBeforeEq = trailingLabelEq !== null && (
                        /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}，。；：！？、،؛؟۔]/u.test(prefixBeforeEq)
                        || unicodeProseWordRe.test(prefixBeforeEq)
                        || (/^[.,，،;；؛:：。۔!！?？؟]/.test(rawRest) && /\S/.test(prefixBeforeEq.replace(/^[.,，،;；؛:：。۔!！?？؟\s]+/, '')))
                    );
                    const effectiveRest = hasProseClauseBeforeEq ? prefixBeforeEq : restWithoutEmphasis;
                    const hasMathSyntax = hasProseClauseBeforeEq ? /[\\^_=+*]/.test(effectiveRest) : hasMathSyntaxBase;
                    if (!hasMathSyntax) {
                        const hasCjkOrProsePunct = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}，。；：！？、،؛؟۔]/u.test(effectiveRest);
                        const hasProseWord = unicodeProseWordRe.test(effectiveRest);
                        const endsWithClausePunct = /[，,،;:；؛：.۔!?؟。！？]$/.test(rest);
                        if (hasMarkdownLink || hasCjkOrProsePunct || hasProseWord || endsWithClausePunct || hasProseClauseBeforeEq) {
                            return true;
                        }
                    }
                }
            }
            return false;
        };

        // W31-04, W34-05, WR-11 & R41 F-01: When a `$` opens a currency-like amount followed by prose or unit suffix
        // (e.g. `Price $5/month. See [docs](rates/$USD.md).`, `Cost $5. See https://example.com/rates/$USD.`,
        // or `Cost $5. Read [docs][foo$bar].`), do not let a `$` inside a link/image destination,
        // title, autolink, linkified bare URL, or resolved reference label close the price and destroy the link.
        const hasResolvedReference = (rawLabel: string): boolean => {
            const refs = (state.env as { references?: Record<string, unknown> } | undefined)?.references;
            if (!refs) return false;
            const normalized = state.md.utils.normalizeReference(rawLabel);
            return Object.prototype.hasOwnProperty.call(refs, normalized);
        };
        const currencyLinkDestContains = (candidateClose: number): boolean => {
            const between = state.src.slice(start + 1, candidateClose);
            const parsedCurrency = parseLeadingCurrencyPrefix(between);
            let scanStart: number;
            if (parsedCurrency) {
                scanStart = start + 1 + parsedCurrency.consumedLength;
            } else {
                const currencyAmount = /^(?:\p{Nd}+(?:,\p{Nd}+)*(?:\.\p{Nd}+)?|\.\p{Nd}+)(?:[kKmMbBtT])?/u.exec(between);
                if (!currencyAmount) return false;
                const afterCurrency = between.slice(currencyAmount[0].length);
                if (!afterCurrency) return false;
                if (/^\/[\p{L}\p{N}]/u.test(afterCurrency)) {
                    scanStart = start + 1 + currencyAmount[0].length;
                } else if (/^\+(?:$|[\s,，،;；؛:：.。۔!！?？؟\-–—、\[\]'"”’»」』）\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}])/u.test(afterCurrency)) {
                    // R46 F-06: Recognize bare trailing `+` prices (e.g. `$100+ [details](...$value)`)
                    // while keeping arithmetic formulas like `$100+x$` untouched.
                    scanStart = start + 1 + currencyAmount[0].length + 1;
                } else if (/^[A-Z]{2,5}(?=$|[\s,，،;；؛:：.。۔!！?？؟\-–—、\[\]'"”’»」』）\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}])/u.test(afterCurrency)) {
                    // R46 F-06: Recognize attached uppercase currency codes (e.g. `$5.00USD [more](...?q=$calc)`).
                    const codeLen = /^[A-Z]{2,5}/u.exec(afterCurrency)![0].length;
                    scanStart = start + 1 + currencyAmount[0].length + codeLen;
                } else if (afterCurrency[0] === '(' || afterCurrency[0] === '（') {
                    // R45 F-01: Recognize balanced parenthetical price qualifiers such as
                    // `$20（含税）` or `$20(USD)` before checking whether `candidateClose`
                    // lands inside a Markdown link/image destination or autolink.
                    const openP = afterCurrency[0];
                    const closeP = openP === '(' ? ')' : '）';
                    let depth = 1;
                    let idx = 1;
                    let validQualifier = true;
                    while (idx < afterCurrency.length && depth > 0) {
                        const qc = afterCurrency[idx];
                        if (qc === '\\') { idx += 2; continue; }
                        if (qc === '$' || (qc === '\n' && afterCurrency[idx + 1] === '\n')) {
                            validQualifier = false;
                            break;
                        }
                        if (qc === openP) depth++;
                        else if (qc === closeP) depth--;
                        idx++;
                    }
                    if (!validQualifier || depth !== 0) return false;
                    const afterQualifier = afterCurrency.slice(idx);
                    if (!afterQualifier || !/^[\s,，،;；؛:：.。۔!！?？؟\-–—、\[\]'"”’»」』）\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Arabic}]/u.test(afterQualifier)) {
                        return false;
                    }
                    scanStart = start + 1 + currencyAmount[0].length + idx;
                } else {
                    return false;
                }
            }
            // WR-11 & R41 F-01: Binary-search cached sorted linkified URL spans for this inline
            // state so bare URLs containing `$` are protected in O(log k) without re-matching.
            const linkifySpans = getLinkifySpans(state);
            if (linkifySpans.length > 0) {
                let lo = 0;
                let hi = linkifySpans.length - 1;
                let foundIdx = -1;
                while (lo <= hi) {
                    const mid = (lo + hi) >>> 1;
                    if (linkifySpans[mid].index <= candidateClose) {
                        foundIdx = mid;
                        lo = mid + 1;
                    } else {
                        hi = mid - 1;
                    }
                }
                if (foundIdx >= 0) {
                    const span = linkifySpans[foundIdx];
                    if (span.index >= scanStart && candidateClose >= span.index && candidateClose < span.lastIndex) {
                        return true;
                    }
                }
            }
            let p = scanStart;
            while (p < candidateClose) {
                const ch = state.src[p];
                if (ch === '\\') { p += 2; continue; }
                if (ch === '`') { p = skipMatchedCodeSpan(p); continue; }
                if (ch === '<') {
                    const tail = state.src.slice(p, limit);
                    const autoMatch = /^(?:<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*>|<[^<>\s@]+@[^<>\s@]+\.[^<>\s@]+>)/.exec(tail);
                    if (autoMatch) {
                        const destOpen = p;
                        const destClose = p + autoMatch[0].length - 1;
                        if (candidateClose > destOpen && candidateClose < destClose) {
                            return true;
                        }
                        const prefixBeforeLink = stripFormattingFromCurrencyPrefix(state.src.slice(scanStart, p));
                        if (/[\\^_=+*]/.test(prefixBeforeLink)) return false;
                        p = destClose + 1;
                        continue;
                    }
                }
                const isImg = ch === '!' && p + 1 < candidateClose && state.src[p + 1] === '[';
                if (ch === '[' || isImg) {
                    const labelOpen = isImg ? p + 1 : p;
                    let bDepth = 1;
                    let q = labelOpen + 1;
                    while (q < limit && bDepth > 0) {
                        const qc = state.src[q];
                        if (qc === '\\') { q += 2; continue; }
                        if (qc === '`') { q = skipMatchedCodeSpan(q); continue; }
                        if (qc === '\n' && q + 1 < limit && state.src[q + 1] === '\n') break;
                        if (qc === '[') bDepth++;
                        else if (qc === ']') bDepth--;
                        q++;
                    }
                    if (bDepth === 0 && q < limit && state.src[q] === '(') {
                        const destOpen = q;
                        let r = destOpen + 1;
                        let parenDepth = 1;
                        let inAngle = false;
                        let titleQuote: '"' | "'" | null = null;
                        while (r < limit && parenDepth > 0) {
                            const rc = state.src[r];
                            if (rc === '\\') { r += 2; continue; }
                            if (rc === '\n' && r + 1 < limit && state.src[r + 1] === '\n') break;
                            if (titleQuote) {
                                if (rc === titleQuote) titleQuote = null;
                                r++;
                                continue;
                            }
                            if (inAngle) {
                                if (rc === '>') inAngle = false;
                                else if (rc === '\n') break;
                                r++;
                                continue;
                            }
                            if (rc === '<' && r === destOpen + 1) { inAngle = true; r++; continue; }
                            if ((rc === '"' || rc === "'") && r > destOpen + 1 && /\s/.test(state.src[r - 1])) {
                                titleQuote = rc;
                                r++;
                                continue;
                            }
                            if (rc === '(') parenDepth++;
                            else if (rc === ')') parenDepth--;
                            r++;
                        }
                        if (parenDepth === 0) {
                            const destClose = r - 1;
                            // W33-03: Check containment inside a balanced Markdown link/image
                            // destination BEFORE rejecting on prose operators (e.g. `Price $5 + tax.
                            // See [docs](rates/$USD.md).`) while keeping genuine math (`$5 + x$`) intact.
                            if (candidateClose > destOpen && candidateClose < destClose) {
                                return true;
                            }
                            // Only reject on math operators before a non-containing link when no later
                            // destination contains the candidate closer.
                            const prefixBeforeLink = stripFormattingFromCurrencyPrefix(state.src.slice(scanStart, p));
                            if (/[\\^_=+*]/.test(prefixBeforeLink)) return false;
                            p = r;
                            continue;
                        }
                    } else if (bDepth === 0 && q < limit && state.src[q] === '[') {
                        // WR-11: Full or collapsed reference link/image (`[docs][foo$bar]` or `[foo$bar][]`).
                        const refOpen = q;
                        let r = refOpen + 1;
                        let refClosed = false;
                        while (r < limit) {
                            const rc = state.src[r];
                            if (rc === '\\') { r += 2; continue; }
                            if (rc === '\n' && r + 1 < limit && state.src[r + 1] === '\n') break;
                            if (rc === '[') break;
                            if (rc === ']') { refClosed = true; break; }
                            r++;
                        }
                        if (refClosed) {
                            const refClose = r;
                            const firstLabel = state.src.slice(labelOpen + 1, q - 1);
                            const secondLabel = state.src.slice(refOpen + 1, refClose);
                            const lookupLabel = secondLabel.length > 0 ? secondLabel : firstLabel;
                            if (hasResolvedReference(lookupLabel)) {
                                if ((candidateClose > refOpen && candidateClose < refClose)
                                    || (secondLabel.length === 0 && candidateClose > labelOpen && candidateClose < q - 1)) {
                                    return true;
                                }
                                const prefixBeforeLink = stripFormattingFromCurrencyPrefix(state.src.slice(scanStart, p));
                                if (/[\\^_=+*]/.test(prefixBeforeLink)) return false;
                                p = refClose + 1;
                                continue;
                            }
                        }
                    } else if (bDepth === 0) {
                        // WR-11: Shortcut reference link/image (`[foo$bar]`).
                        const firstLabel = state.src.slice(labelOpen + 1, q - 1);
                        if (candidateClose > labelOpen && candidateClose < q - 1 && hasResolvedReference(firstLabel)) {
                            return true;
                        }
                    }
                }
                p++;
            }
            return false;
        };

        if (open === '$') {
            let innerBracketDepth = 0;
            let cursor = start + 1;
            while (cursor < limit) {
                const c = state.src[cursor];
                if (c === '\\') { cursor += 2; continue; }
                // Ignore unescaped TeX comments through end of line inside inline `$...$` (W12-04).
                if (c === '%') {
                    cursor = skipTexComment(cursor);
                    continue;
                }
                // Skip matched CommonMark code spans so `$` inside `` `$z$` `` never closes currency `$5` (W8-05).
                if (c === '`') {
                    cursor = skipMatchedCodeSpan(cursor);
                    continue;
                }
                if (c === '<') {
                    const next = checkHtmlBoundary(cursor);
                    if (next === 'abort') return false;
                    cursor = next;
                    continue;
                }
                if (c === '[') {
                    innerBracketDepth++;
                    cursor++;
                    continue;
                }
                if (c === ']') {
                    if (innerBracketDepth > 0) {
                        innerBracketDepth--;
                        cursor++;
                        continue;
                    }
                    if (openLinkBracketDepth > 0) {
                        // Crossed the enclosing link label boundary without closing `$`.
                        return false;
                    }
                    cursor++;
                    continue;
                }
                if (c === '$') {
                    // Prefer literal currency when closing here would steal an inner `$...$` inside
                    // Markdown emphasis or a link label (W14-02), or land inside a Markdown link or
                    // image destination/title (W31-04).
                    if (stealsInnerDelimitedMath(cursor, innerBracketDepth) || currencyLinkDestContains(cursor)) {
                        return false;
                    }
                    // An unescaped `$` cannot appear inside inline TeX math: the very first unescaped `$`
                    // must either be a valid closer or this `$` is literal currency (not an opener) (W8-05).
                    const validCloser = !/\s/.test(state.src[cursor - 1])
                        && !/\d/.test(state.src[cursor + 1] || '')
                        && state.src[cursor + 1] !== '$';
                    if (validCloser) {
                        end = cursor;
                        break;
                    }
                    return false;
                }
                cursor++;
            }
        } else {
            // Bound inline `\(...\)` to the current inline context: respect CommonMark code spans,
            // stop at an enclosing Markdown link/image label boundary `]`, and reject nested `\(` (W9-04).
            let innerBracketDepth = 0;
            let cursor = start + open.length;
            while (cursor < limit) {
                const c = state.src[cursor];
                if (c === '\\') {
                    if (cursor + 1 < limit) {
                        const next = state.src[cursor + 1];
                        if (next === ')') {
                            end = cursor;
                            break;
                        }
                        if (next === '(') {
                            return false;
                        }
                    }
                    cursor += 2;
                    continue;
                }
                if (c === '%') {
                    // Ignore unescaped TeX comments through end of line inside inline `\(...\)` (W11-09, W12-04).
                    cursor = skipTexComment(cursor);
                    continue;
                }
                if (c === '`') {
                    cursor = skipMatchedCodeSpan(cursor);
                    continue;
                }
                if (c === '<') {
                    const next = checkHtmlBoundary(cursor);
                    if (next === 'abort') return false;
                    cursor = next;
                    continue;
                }
                if (c === '[') {
                    innerBracketDepth++;
                    cursor++;
                    continue;
                }
                if (c === ']') {
                    if (innerBracketDepth > 0) {
                        innerBracketDepth--;
                        cursor++;
                        continue;
                    }
                    if (openLinkBracketDepth > 0) {
                        return false;
                    }
                    cursor++;
                    continue;
                }
                cursor++;
            }
        }

        if (end < 0) return false;
        const payload = state.src.slice(start + open.length, end);
        if (!payload || /\n\s*\n/.test(payload)) return false;
        if (!silent) {
            const token = state.push('flux_math_inline', 'math', 0);
            token.content = payload;
            token.meta = {
                raw: state.src.slice(start, end + close.length), payload, display: false, localOffset: start,
                localLine: countNewlinesIncremental(state, start)
            } satisfies MathMeta;
        }
        const tokenEnd = end + close.length;
        recordConsumedMathSpan(state, start, tokenEnd, openLinkBracketDepth, silent);
        state.pos = tokenEnd;
        return true;
    });

    md.block.ruler.before('fence', 'flux_math_block', (state, start, end, silent) => {
        if (state.sCount[start] - state.blkIndent >= 4) return false;
        const line = state.src.slice(state.bMarks[start] + state.tShift[start], state.eMarks[start]).trim();
        const environment = /^\\begin\{((?:equation|align|gather)\*?)\}/.exec(line);
        const open = environment ? environment[0] : line.startsWith('$$') ? '$$' : line.startsWith('\\[') ? '\\[' : '';
        if (!open) return false;
        const close = environment ? `\\end{${environment[1]}}` : open === '$$' ? '$$' : '\\]';
        const firstUnescapedCloserIndex = (text: string): number => findUnescapedDisplayCloser(text, close);
        const splitUnescapedTableCells = (row: string): string[] => {
            const trimmed = row.trim();
            if (!trimmed) return [];
            const cells: string[] = [];
            let current = '';
            for (let i = 0; i < trimmed.length; i++) {
                const ch = trimmed[i];
                if (ch === '\\' && i + 1 < trimmed.length && trimmed[i + 1] === '|') {
                    current += '|';
                    i++;
                    continue;
                }
                if (ch === '|') {
                    cells.push(current);
                    current = '';
                    continue;
                }
                current += ch;
            }
            cells.push(current);
            if (trimmed.startsWith('|')) cells.shift();
            if (trimmed.endsWith('|') && !escaped(trimmed, trimmed.length - 1)) cells.pop();
            return cells;
        };
        const isMarkdownTableStart = (headerLine: string, delimLine: string): boolean => {
            if (!delimLine || !delimLine.includes('|')) return false;
            if (!/^[ \t|:-]+$/.test(delimLine) || !delimLine.includes('-')) return false;
            const delimCells = splitUnescapedTableCells(delimLine);
            if (delimCells.length === 0) return false;
            if (!delimCells.every(cell => /^[ \t]*:?-+:?[ \t]*$/.test(cell))) return false;
            const headerCells = splitUnescapedTableCells(headerLine);
            return headerCells.length === delimCells.length && headerCells.some(cell => cell.trim().length > 0);
        };
        const startsNewIndependentOpener = (candidate: string): boolean => {
            const active = stripTexComment(candidate).trim();
            if (!active) return false;
            if (open === '$$') {
                // Keep an isolated `$$` terminator valid, but reject a new `$$...` opener line (e.g. `$$x$$`).
                return active.startsWith('$$') && candidate !== '$$';
            }
            return active.startsWith(open);
        };
        const hasPairedDisplayBlockFrom = (openLine: number, depth = 0): boolean => {
            let sawBody = false;
            let sawBlank = false;
            let sawBlankSinceBody = false;
            for (let probe = openLine + 1; probe < end; probe++) {
                if (state.sCount[probe] < state.blkIndent && state.src.slice(state.bMarks[probe], state.eMarks[probe]).trim()) {
                    return false;
                }
                const probeLine = state.src.slice(state.bMarks[probe] + state.tShift[probe], state.eMarks[probe]).trim();
                if (!probeLine) {
                    sawBlank = true;
                    if (sawBody) sawBlankSinceBody = true;
                    continue;
                }
                if (startsIndependentFencedBlock(probe, probeLine, sawBlank)) return false;
                if (startsNewIndependentOpener(probeLine)) return false;
                const probeClose = firstUnescapedCloserIndex(probeLine);
                if (probeClose >= 0) {
                    if (!sawBody && probeLine === close) return false;
                    if (probeClose !== probeLine.length - close.length) return false;
                    // W32-06: Allow internal blank lines inside a genuine multiline `$$` pair
                    // (e.g. `$$\na + b\n\nc + d\n$$`), while ensuring a closing `$$` followed by
                    // blank-separated prose and an independent later `$$...$$` pair is not mistaken
                    // for an opener (depth-bounded single lookahead).
                    if (depth === 0 && open === '$$' && probeLine === '$$' && sawBlank && hasPairedDisplayBlockFrom(probe, 1)) {
                        return false;
                    }
                    return true;
                }
                if (sawBlankSinceBody) {
                    // Preserve multiline display blocks containing internal blank lines.
                    sawBlankSinceBody = false;
                }
                sawBody = true;
            }
            return false;
        };
        const hasMatchingClosingFence = (fenceLine: number, markerChar: '`' | '~', markerLen: number): boolean => {
            for (let probe = fenceLine + 1; probe < end; probe++) {
                if (state.sCount[probe] < state.blkIndent) continue;
                if (state.sCount[probe] - state.blkIndent >= 4) continue;
                const probeLine = state.src.slice(state.bMarks[probe] + state.tShift[probe], state.eMarks[probe]).trim();
                if (!probeLine) continue;
                if (probeLine.length >= markerLen && [...probeLine].every(ch => ch === markerChar)) {
                    return true;
                }
            }
            return false;
        };
        // F-10 & R40 F-07: Lazily index CommonMark link reference definitions ONCE per parse
        // on `state.env` (respecting blockquote container and fenced-code boundaries) while
        // consulting live `state.env.references` separately, avoiding O(blocks * lines) rescans.
        const hasDocumentReferenceDefinition = (rawLabel: string): boolean => {
            const normalized = state.md.utils.normalizeReference(rawLabel);
            if (!normalized) return false;
            const envObj = state.env as {
                references?: Record<string, unknown>;
                __fluxMathScannedRefDefs?: Set<string>;
            } | undefined;
            if (envObj?.references && Object.prototype.hasOwnProperty.call(envObj.references, normalized)) {
                return true;
            }
            let scannedDocumentRefDefs = envObj?.__fluxMathScannedRefDefs;
            if (!scannedDocumentRefDefs) {
                scannedDocumentRefDefs = new Set<string>();
                const docLines = state.src.split('\n');
                const peelQuotePrefix = (raw: string): { quoteDepth: number; indent: number; trimmed: string } => {
                    let pos = 0;
                    let quoteDepth = 0;
                    while (pos < raw.length) {
                        let sp = 0;
                        let p = pos;
                        while (p < raw.length && raw[p] === ' ' && sp < 3) { p++; sp++; }
                        if (p < raw.length && raw[p] === '>') {
                            quoteDepth++;
                            p++;
                            if (p < raw.length && (raw[p] === ' ' || raw[p] === '\t')) p++;
                            pos = p;
                            continue;
                        }
                        break;
                    }
                    let indent = 0;
                    let p = pos;
                    while (p < raw.length) {
                        if (raw[p] === ' ') { indent++; p++; }
                        else if (raw[p] === '\t') { indent += 4 - (indent % 4); p++; }
                        else break;
                    }
                    return { quoteDepth, indent, trimmed: raw.slice(p).trimEnd() };
                };
                let inFenceChar: '`' | '~' | null = null;
                let inFenceLen = 0;
                let inFenceQuoteDepth = 0;
                for (let li = 0; li < docLines.length; li++) {
                    const parsed = peelQuotePrefix(docLines[li]);
                    if (inFenceChar) {
                        if (parsed.quoteDepth < inFenceQuoteDepth) {
                            inFenceChar = null;
                            inFenceLen = 0;
                        } else {
                            if (
                                parsed.quoteDepth === inFenceQuoteDepth
                                && parsed.indent < 4
                                && parsed.trimmed.length >= inFenceLen
                                && [...parsed.trimmed].every(ch => ch === inFenceChar)
                            ) {
                                inFenceChar = null;
                                inFenceLen = 0;
                            }
                            continue;
                        }
                    }
                    if (parsed.indent >= 4) continue;
                    const rawLine = parsed.trimmed;
                    const fBack = /^(`{3,})[^`]*$/.exec(rawLine);
                    if (fBack) { inFenceChar = '`'; inFenceLen = fBack[1].length; inFenceQuoteDepth = parsed.quoteDepth; continue; }
                    const fTilde = /^(~{3,})/.exec(rawLine);
                    if (fTilde) { inFenceChar = '~'; inFenceLen = fTilde[1].length; inFenceQuoteDepth = parsed.quoteDepth; continue; }
                    const defMatch = /^\[((?:\\.|[^\]\\])+)\]:[ \t]*(.*)$/.exec(rawLine);
                    if (!defMatch) continue;
                    let destPart = defMatch[2].trim();
                    if (!destPart && li + 1 < docLines.length) {
                        const nextParsed = peelQuotePrefix(docLines[li + 1]);
                        if (nextParsed.quoteDepth === parsed.quoteDepth && nextParsed.indent < 4) {
                            destPart = nextParsed.trimmed.trim();
                        }
                    }
                    if (destPart && !destPart.startsWith('[')) {
                        const key = state.md.utils.normalizeReference(defMatch[1]);
                        if (key) scannedDocumentRefDefs.add(key);
                    }
                }
                if (envObj) envObj.__fluxMathScannedRefDefs = scannedDocumentRefDefs;
            }
            return scannedDocumentRefDefs.has(normalized);
        };
        const isStandaloneMarkdownLinkOrImageLine = (candidate: string): boolean => {
            // W34-06 & F-10: Recognize a standalone CommonMark inline link `[label](dest)`,
            // reference link/image `[label][ref]` / `[label][]` / `[label]` backed by a document
            // reference definition, image `![alt](dest)`, or URI/email autolink `<scheme:...>`.
            if (/^(?:<[A-Za-z][A-Za-z0-9+.-]{1,31}:[^\s<>]*>|<[^<>\s@]+@[^<>\s@]+\.[^<>\s@]+>)$/.test(candidate)) {
                return true;
            }
            let pos = 0;
            const isImg = candidate.startsWith('![');
            if (isImg) pos = 1;
            if (candidate[pos] !== '[') return false;
            let bDepth = 1;
            let q = pos + 1;
            while (q < candidate.length && bDepth > 0) {
                const qc = candidate[q];
                if (qc === '\\') { q += 2; continue; }
                if (qc === '[') bDepth++;
                else if (qc === ']') bDepth--;
                q++;
            }
            if (bDepth !== 0) return false;
            const label = candidate.slice(pos + 1, q - 1);
            if (!isImg && /\\[A-Za-z]/.test(label)) return false;
            // F-10: Shortcut reference link/image (`[Manual]` / `![Alt]`).
            if (q === candidate.length) {
                return hasDocumentReferenceDefinition(label);
            }
            // F-10: Full or collapsed reference link/image (`[Manual][doc]`, `[Manual][]`, `![Alt][doc]`).
            if (candidate[q] === '[') {
                let r = q + 1;
                let refClosed = false;
                while (r < candidate.length) {
                    const rc = candidate[r];
                    if (rc === '\\') { r += 2; continue; }
                    if (rc === '[') return false;
                    if (rc === ']') { refClosed = true; break; }
                    r++;
                }
                if (!refClosed || r !== candidate.length - 1) return false;
                const refLabel = candidate.slice(q + 1, r);
                return hasDocumentReferenceDefinition(refLabel.length > 0 ? refLabel : label);
            }
            if (candidate[q] !== '(') return false;
            // W35-02 & R40 F-09: Use MarkdownIt's CommonMark link destination/title parsers
            // with a Unicode-aware distinction between links (`[Manual](指南)`, `[Manual](README)`)
            // and bracketed math (`[x](a + b)`, `[f](x)`, `[f](α)`).
            let posAfterOpen = q + 1;
            while (posAfterOpen < candidate.length && /[ \t]/.test(candidate[posAfterOpen])) posAfterOpen++;
            const rawAngleDest = candidate[posAfterOpen] === '<';
            const parsedDest = state.md.helpers.parseLinkDestination(candidate, posAfterOpen, candidate.length);
            if (!parsedDest.ok) return false;
            let afterDest = parsedDest.pos;
            const wsStart = afterDest;
            while (afterDest < candidate.length && /[ \t]/.test(candidate[afterDest])) afterDest++;
            let hasValidTitle = false;
            if (afterDest < candidate.length && candidate[afterDest] !== ')') {
                if (afterDest === wsStart) return false;
                const parsedTitle = state.md.helpers.parseLinkTitle(candidate, afterDest, candidate.length);
                if (!parsedTitle.ok) return false;
                hasValidTitle = true;
                afterDest = parsedTitle.pos;
                while (afterDest < candidate.length && /[ \t]/.test(candidate[afterDest])) afterDest++;
            }
            if (afterDest !== candidate.length - 1 || candidate[afterDest] !== ')') return false;
            const destStr = parsedDest.str;
            if (!destStr) return false;
            if (isImg) return true;
            if (rawAngleDest || /[/.:#?]/.test(destStr)) {
                return true;
            }
            if (/[\\^_=+*]/.test(label)) return false;
            if (hasValidTitle && !/[\s<>()]/.test(destStr)) {
                return true;
            }
            if (/[\\^_=+*<>()[\]\s]|\p{Sm}/u.test(destStr)) return false;
            if (/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u.test(destStr)) {
                return true;
            }
            return /^[\p{L}\p{M}\p{N}._~%-]+$/u.test(destStr)
                && (destStr.match(/[\p{L}\p{N}._~%-]/gu)?.length ?? 0) >= 2;
        };
        const startsIndependentFencedBlock = (lineIdx: number, candidate: string, afterBlank: boolean): boolean => {
            if (state.sCount[lineIdx] - state.blkIndent >= 4) return false;
            const backtickMatch = /^(`{3,})[^`]*$/.exec(candidate);
            if (backtickMatch) {
                return true;
            }
            const tildeMatch = /^(~{3,})(.*)$/.exec(candidate);
            if (tildeMatch) {
                return afterBlank || tildeMatch[2].trim().length > 0 || hasMatchingClosingFence(lineIdx, '~', tildeMatch[1].length);
            }
            return false;
        };
        let last = start;
        let payload: string;
        const afterOpenOnFirstLine = line.slice(open.length);
        const firstLineCloseIdx = firstUnescapedCloserIndex(afterOpenOnFirstLine);
        if (afterOpenOnFirstLine.length > 0 && firstLineCloseIdx >= 0) {
            // Reject lines containing earlier internal closers (e.g. `$$a$$ plus $$b$$` or `$$a$$ + prose`) (W9-03).
            if (firstLineCloseIdx !== afterOpenOnFirstLine.length - close.length) return false;
            payload = afterOpenOnFirstLine.slice(0, firstLineCloseIdx);
        } else {
            let sawBlankLine = false;
            let inBlankSeparatedParagraph = false;
            let crossedMarkdownHeading = false;
            let crossedMarkdownTable = false;
            let crossedMarkdownQuoteOrList = false;
            let crossedMarkdownCodeOrHtml = false;
            for (last = start + 1; last < end; last++) {
                const candidate = state.src.slice(state.bMarks[last] + state.tShift[last], state.eMarks[last]).trim();
                if (!candidate) {
                    sawBlankLine = true;
                    inBlankSeparatedParagraph = false;
                    continue;
                }
                if (state.sCount[last] < state.blkIndent) return false;
                // Stop an unmatched display opener at an independent fenced code block (W19-01).
                if (startsIndependentFencedBlock(last, candidate, sawBlankLine)) return false;
                // Check for a new independent display opener BEFORE accepting a trailing closer so
                // an unclosed `\[unclosed` / `$$unclosed` cannot swallow headings and a later `\[x\]` / `$$x$$` (W9-03).
                if (startsNewIndependentOpener(candidate)) return false;
                const atBlockIndent = state.sCount[last] - state.blkIndent < 4;
                // F-08: Track blank-separated 4-space indented code blocks and standalone HTML
                // blocks so a stray `$$` opener rejects swallowing them into a later paired `$$...$$`,
                // while keeping a single valid indented `$$\n\n    x\n\n$$` equation intact.
                if (sawBlankLine && !atBlockIndent) {
                    crossedMarkdownCodeOrHtml = true;
                } else if (
                    sawBlankLine
                    && atBlockIndent
                    && /^<(?:!--|!DOCTYPE|\?|\/?[A-Za-z][A-Za-z0-9-]*(?:[\s/>]|$))/.test(candidate)
                ) {
                    crossedMarkdownCodeOrHtml = true;
                }
                // Recognize an ATX heading at block indentation whether or not a blank line preceded it
                // (CommonMark §4.2 allows ATX headings to interrupt paragraphs — W27-06, W28-01).
                if (atBlockIndent && /^#{1,6}(?:[ \t]|$)/.test(candidate)) {
                    crossedMarkdownHeading = true;
                } else if (
                    sawBlankLine
                    && atBlockIndent
                    && (
                        /^>/.test(candidate)
                        || /^(?:[-+*]|\d{1,9}[.)])[ \t]+\S/.test(candidate)
                        || /^(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$/.test(candidate)
                        || isStandaloneMarkdownLinkOrImageLine(candidate)
                    )
                ) {
                    // Track independent blank-separated blockquotes (with or without space after `>`,
                    // per CommonMark §5.1 — W22-15, W31-06), lists, thematic breaks (W33-04), and
                    // standalone Markdown link/image paragraphs (W34-06).
                    crossedMarkdownQuoteOrList = true;
                }
                const closerIdx = firstUnescapedCloserIndex(candidate);
                if (closerIdx >= 0) {
                    // Reject lines with an earlier internal closer before the end of the line.
                    if (closerIdx !== candidate.length - close.length) return false;
                    // Reject an unclosed display opener swallowing a blank-line-separated Markdown
                    // heading (ATX or Setext), GFM table, blockquote/list, indented code, or HTML block
                    // into a later independently paired multiline `$$` block (W17-07, W20-09, W22-15, W24-07, F-08).
                    if (
                        open === '$$'
                        && candidate === '$$'
                        && (crossedMarkdownHeading || crossedMarkdownTable || crossedMarkdownQuoteOrList || crossedMarkdownCodeOrHtml)
                        && hasPairedDisplayBlockFrom(last)
                    ) {
                        return false;
                    }
                    break;
                }
                // Recognize blank-separated Setext headings (`Chapter\n=======` or `Chapter\n-------`)
                // at block indentation before consuming a subsequent isolated `$$` opener (W20-09).
                if (sawBlankLine && atBlockIndent) {
                    inBlankSeparatedParagraph = true;
                    sawBlankLine = false;
                }
                if ((sawBlankLine || inBlankSeparatedParagraph) && atBlockIndent && last + 1 < end && state.sCount[last + 1] >= state.blkIndent && state.sCount[last + 1] - state.blkIndent < 4) {
                    const nextLine = state.src.slice(state.bMarks[last + 1] + state.tShift[last + 1], state.eMarks[last + 1]).trim();
                    if (isMarkdownTableStart(candidate, nextLine)) {
                        // Recognize an independent GFM table header + delimiter row after a blank line (W23-05, W24-07).
                        crossedMarkdownTable = true;
                    }
                }
                if (inBlankSeparatedParagraph && last + 1 < end && state.sCount[last + 1] >= state.blkIndent && state.sCount[last + 1] - state.blkIndent < 4) {
                    const nextLine = state.src.slice(state.bMarks[last + 1] + state.tShift[last + 1], state.eMarks[last + 1]).trim();
                    if (/^(?:=+|-+)$/.test(nextLine)) {
                        crossedMarkdownHeading = true;
                    }
                }
            }
            if (last === end) return false;
            if (environment) {
                payload = state.getLines(start, last + 1, state.blkIndent, false);
            } else {
                const rawBlock = state.getLines(start, last + 1, state.blkIndent, false);
                const openIdx = rawBlock.indexOf(open);
                const trimmedRight = rawBlock.replace(/[ \t]*(?:\r\n|\r|\n)?$/, '');
                const closeIdx = trimmedRight.lastIndexOf(close);
                if (openIdx < 0 || closeIdx < openIdx + open.length) return false;
                let inner = trimmedRight.slice(openIdx + open.length, closeIdx);
                // Preserve exact payload formatting when delimiters occupy their own lines.
                if (afterOpenOnFirstLine.length === 0) {
                    inner = inner.replace(/^[ \t]*(?:\r\n|\r|\n)/, '');
                }
                payload = inner;
            }
        }
        if (silent) return true;
        if (environment) payload = state.getLines(start, last + 1, state.blkIndent, false);
        const containerRelativeRaw = state.getLines(start, last + 1, state.blkIndent, false).replace(/(?:\r\n|\r|\n)$/, '');
        const token = state.push('flux_math_block', 'math', 0);
        token.block = true;
        token.map = [start, last + 1];
        token.meta = { payload, raw: containerRelativeRaw, nestedRaw: containerRelativeRaw, display: true } satisfies MathMeta;
        state.line = last + 1;
        return true;
    }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });

    // WR-07: Capture inline `<math>...</math>` before `html_inline` / `entity` splits or normalizes
    // quotes and character entities so original spelling and exact line ranges survive for Find,
    // Copy, fallback, and error feedback.
    md.inline.ruler.before('html_inline', 'flux_mathml_inline', (state, silent) => {
        if (!state.md.options.html) return false;
        const src = state.src;
        const start = state.pos;
        if (src.charCodeAt(start) !== 0x3c /* < */) return false;
        const tail = src.slice(start);
        if (!/^<math(?=[\s/>])/i.test(tail)) return false;

        // Quote- and comment-aware balanced `<math>...</math>` scanner.
        const len = src.length;
        let depth = 0;
        let pos = start;
        let end = -1;
        let openTagEnd = -1;
        while (pos < len) {
            if (src.charCodeAt(pos) !== 0x3c /* < */) {
                pos++;
                continue;
            }
            if (src.startsWith('<!--', pos)) {
                const closeComment = src.indexOf('-->', pos + 4);
                pos = closeComment >= 0 ? closeComment + 3 : len;
                continue;
            }
            let j = pos + 1;
            const isClosing = j < len && src[j] === '/';
            if (isClosing) j++;
            const nameStart = j;
            while (j < len && /[A-Za-z0-9:-]/.test(src[j])) j++;
            const tagName = src.slice(nameStart, j).toLowerCase();
            let quote: '"' | "'" | null = null;
            let k = j;
            while (k < len) {
                const c = src[k];
                if (quote) {
                    if (c === quote) quote = null;
                } else if (c === '"' || c === "'") {
                    quote = c;
                } else if (c === '>') {
                    break;
                }
                k++;
            }
            if (k >= len) return false;
            if (tagName === 'math' && (j === k || /[\s/>]/.test(src[j]))) {
                if (isClosing) {
                    depth--;
                    if (depth === 0) {
                        end = k + 1;
                        break;
                    }
                    if (depth < 0) return false;
                } else {
                    let t = k - 1;
                    while (t >= j && /\s/.test(src[t])) t--;
                    const selfClosing = t >= j && src[t] === '/';
                    if (openTagEnd < 0) openTagEnd = k + 1;
                    if (selfClosing) {
                        if (depth === 0) {
                            end = k + 1;
                            break;
                        }
                    } else {
                        depth++;
                    }
                }
            }
            pos = k + 1;
        }
        if (end <= start) return false;
        const raw = src.slice(start, end);
        const openTag = openTagEnd > start ? src.slice(start, openTagEnd) : raw;
        const display = /\bdisplay\s*=\s*(?:"block"|'block'|block(?=[\s/>]))/i.test(openTag);
        if (!silent) {
            const token = state.push('flux_mathml_inline', '', 0);
            token.content = raw;
            token.meta = {
                raw,
                payload: raw,
                display,
                localOffset: start,
                localLine: countNewlinesIncremental(state, start),
            } satisfies MathMeta;
        }
        recordConsumedOpaqueSpan(state, start, end, silent);
        state.pos = end;
        return true;
    });

    // Wrap markdown-it-footnote's `footnote_inline` rule AND markdown-it's `html_inline` / `autolink`
    // rules so we record exact footnote line offsets (W16-07, W27-07) and exact opaque inline HTML /
    // autolink spans so brackets inside HTML comments/tags never poison math label depth (W28-02).
    const inlineRules = (md.inline.ruler as unknown as {
        __rules__?: Array<{ name: string; fn: (state: any, silent: boolean) => boolean }>;
    }).__rules__;
    if (Array.isArray(inlineRules)) {
        let wrappedAnyRule = false;
        const fnRule = inlineRules.find(r => r.name === 'footnote_inline');
        if (fnRule && !(fnRule.fn as unknown as { __fluxWrapped?: boolean }).__fluxWrapped) {
            const origFn = fnRule.fn;
            const wrappedFn = function (state: any, silent: boolean): boolean {
                const startPos = state.pos as number;
                const beforeLen = state.tokens.length as number;
                const ok = origFn(state, silent);
                if (ok && !silent) {
                    const src = String(state.src || '');
                    const limit = Math.min(src.length, startPos + 2);
                    // W34-14: Reuse the per-inline-state incremental newline cursor instead of
                    // rescanning `[0, startPos + 2)` from 0 on every inline footnote.
                    const nlCount = countNewlinesIncremental(state, limit);
                    for (let idx = beforeLen; idx < state.tokens.length; idx++) {
                        const tok = state.tokens[idx];
                        if (tok?.type === 'footnote_ref' && tok.meta && tok.meta.label === undefined) {
                            tok.meta.inlineStartLine = nlCount;
                            // Record exact normalized content start offset after `^[` so formulas
                            // inside inline table footnotes recover original escaped pipes (W27-07).
                            tok.meta.inlineStartPos = startPos + 2;
                        }
                    }
                }
                return ok;
            };
            (wrappedFn as unknown as { __fluxWrapped?: boolean }).__fluxWrapped = true;
            fnRule.fn = wrappedFn;
            wrappedAnyRule = true;
        }
        for (const opaqueName of ['html_inline', 'autolink'] as const) {
            const rule = inlineRules.find(r => r.name === opaqueName);
            if (rule && !(rule.fn as unknown as { __fluxOpaqueWrapped?: boolean }).__fluxOpaqueWrapped) {
                const origOpaque = rule.fn;
                const wrappedOpaque = function (state: any, silent: boolean): boolean {
                    const startPos = state.pos as number;
                    const ok = origOpaque(state, silent);
                    if (ok && state.pos > startPos) {
                        recordConsumedOpaqueSpan(state, startPos, state.pos as number, silent);
                    }
                    return ok;
                };
                (wrappedOpaque as unknown as { __fluxOpaqueWrapped?: boolean }).__fluxOpaqueWrapped = true;
                rule.fn = wrappedOpaque;
                wrappedAnyRule = true;
            }
        }
        if (wrappedAnyRule) {
            // Clear cached rule chain so markdown-it picks up the wrapped rules immediately.
            (md.inline.ruler as unknown as { __cache__?: unknown }).__cache__ = null;
        }
    }

    md.core.ruler.after('inline', 'flux_math_sources', state => {
        const mathEnv = state.env as { __fluxMathOriginalLines?: string[] };
        const originalLines = mathEnv.__fluxMathOriginalLines ?? [];
        sources.length = 0;
        const ranges: Array<[number, number] | null> = [];
        let table: { original: string; normalized: string; offsets: number[]; cursor: number } | null = null;
        const visitedInlineFootnotes = new Set<number>();

        const restoreLineEndings = (text: string, startLineIdx: number): string => {
            if (!text.includes('\n')) return text;
            const split = text.split('\n');
            return split.map((line, index) => line + (index === split.length - 1 ? '' :
                originalLines[startLineIdx + index]?.match(/(\r\n|\r|\n)$/)?.[0] || '\n')).join('');
        };

        const registerMathToken = (
            child: (typeof state.tokens)[number],
            parentToken: (typeof state.tokens)[number],
            sourceRange: [number, number] | null,
            activeTable: typeof table,
            tableStart: number,
            extraLineOffset = 0,
            lineUnknown = false
        ) => {
            const meta = child.meta as MathMeta | undefined;
            if (!meta || meta.source || meta.mathmlIdx !== undefined) return;
            if (activeTable && tableStart >= 0 && meta.localOffset !== undefined) {
                const first = activeTable.offsets[tableStart + meta.localOffset];
                const last = activeTable.offsets[tableStart + meta.localOffset + meta.raw.length - 1];
                if (first !== undefined && last !== undefined) meta.raw = activeTable.original.slice(first, last + 1);
            }
            const effectiveLocalLine = (meta.localLine || 0) + extraLineOffset;
            if (meta.display && parentToken.map && child.type !== 'flux_mathml_inline') {
                // WR-09: Keep container-relative `nestedRaw` (with original CRLF endings) separate
                // from full-line `raw` so standalone formula copy keeps exact lines while copying
                // inside a list item or blockquote never duplicates outer list/quote markers.
                if (meta.nestedRaw !== undefined) {
                    meta.nestedRaw = restoreLineEndings(meta.nestedRaw, parentToken.map[0]);
                }
                // Markdown-it normalizes CRLF before parsing. Recover the
                // exact original block for copy/fallback from its source map.
                meta.raw = originalLines.slice(parentToken.map[0], parentToken.map[1]).join('').replace(/(?:\r\n|\r|\n)$/, '');
            } else if (!lineUnknown && meta.raw.includes('\n') && parentToken.map) {
                const first = parentToken.map[0] + effectiveLocalLine;
                meta.raw = restoreLineEndings(meta.raw, first);
            }
            const firstLine = lineUnknown
                ? 0
                : (sourceRange?.[0] || 0) + effectiveLocalLine + 1 + Number(state.env.sourceLineOffset || 0);
            const lastLine = lineUnknown
                ? 0
                : firstLine + meta.raw.split(/\r\n|\r|\n/).length - 1;
            if (child.type === 'flux_mathml_inline') {
                const mathmlEnv = state.env as { mathmlBlocks?: Array<{ raw: string; firstLine: number; lastLine: number; isInline?: boolean }> };
                const blocks = mathmlEnv.mathmlBlocks ?? (mathmlEnv.mathmlBlocks = []);
                const idx = blocks.length;
                blocks.push({ raw: meta.raw, firstLine, lastLine, isInline: true });
                meta.mathmlIdx = idx;
                return;
            }
            const source: MathSource = {
                id: `${namespace}-${sources.length}`, raw: meta.raw,
                ...(meta.nestedRaw !== undefined ? { nestedRaw: meta.nestedRaw } : {}),
                payload: meta.payload,
                display: meta.display, firstLine, lastLine
            };
            meta.source = source;
            sources.push(source);
        };

        const footnoteList = (state.env as { footnotes?: { list?: Array<{ label?: string; content?: string; tokens?: typeof state.tokens }> } })?.footnotes?.list;
        const collectInlineChildren = (
            children: typeof state.tokens,
            parentToken: (typeof state.tokens)[number],
            sourceRange: [number, number] | null,
            activeTable: typeof table,
            tableStart: number,
            parentContent: string,
            extraLineOffset = 0,
            lineUnknown = false
        ) => {
            for (const child of children) {
                if (child.type.startsWith('flux_math_') || child.type === 'flux_mathml_inline') {
                    registerMathToken(child, parentToken, sourceRange, activeTable, tableStart, extraLineOffset, lineUnknown);
                } else if (child.type === 'footnote_ref' && child.meta && child.meta.label === undefined) {
                    // Inline footnotes (`^[foo $a$]`) are deferred to `footnote_tail` by markdown-it-footnote.
                    // Compose the exact emission-time `inlineStartLine` offset; if unavailable/ambiguous,
                    // mark line numbers unknown rather than matching an earlier code span via indexOf (W6-01, W7-10, W16-07).
                    const fnId = Number(child.meta.id);
                    const fnEntry = Number.isInteger(fnId) ? footnoteList?.[fnId] : undefined;
                    if (Number.isInteger(fnId) && !visitedInlineFootnotes.has(fnId) && fnEntry?.tokens) {
                        visitedInlineFootnotes.add(fnId);
                        const fnContent = fnEntry.content ?? '';
                        const recordedStart = child.meta.inlineStartLine;
                        const recordedStartPos = child.meta.inlineStartPos;
                        const nextTableStart = (
                            activeTable
                            && tableStart >= 0
                            && typeof recordedStartPos === 'number'
                            && Number.isInteger(recordedStartPos)
                            && recordedStartPos >= 0
                        ) ? tableStart + recordedStartPos : -1;
                        const nextTable = nextTableStart >= 0 ? activeTable : null;
                        if (!lineUnknown && typeof recordedStart === 'number' && Number.isInteger(recordedStart) && recordedStart >= 0) {
                            collectInlineChildren(fnEntry.tokens, parentToken, sourceRange, nextTable, nextTableStart, fnContent, extraLineOffset + recordedStart, false);
                        } else {
                            collectInlineChildren(fnEntry.tokens, parentToken, sourceRange, nextTable, nextTableStart, fnContent, 0, true);
                        }
                    }
                }
            }
        };

        for (const token of state.tokens) {
            if (token.type === 'tr_open') {
                const original = originalLines[token.map?.[0] ?? -1] || '';
                table = { original, normalized: '', offsets: [], cursor: 0 };
                for (let index = 0; index < original.length; index++) {
                    // Match the table parser's escape transformation and retain
                    // offsets into the original row, once per row rather than cell.
                    if (original[index] === '\\' && original[index + 1] === '|') continue;
                    table.offsets.push(index); table.normalized += original[index];
                }
            }
            if (token.type === 'tr_close') table = null;
            if (token.nesting === -1) { ranges.pop(); continue; }
            if (token.nesting === 1) ranges.push(token.map || ranges[ranges.length - 1] || null);
            const sourceRange = token.map || ranges[ranges.length - 1] || null;
            let tableStart = -1;
            if (token.type === 'inline' && !token.map && table) {
                tableStart = table.normalized.indexOf(token.content, table.cursor);
                if (tableStart >= 0) table.cursor = tableStart + token.content.length;
            }
            if (token.type === 'fence' && token.info.trim().split(/\s+/)[0] === 'math') {
                token.type = 'flux_math_block';
                // Reuse pre-indexed `originalLines` instead of splitting the entire document on every fence.
                const range = token.map;
                const raw = range
                    ? originalLines.slice(range[0], range[1]).join('').replace(/(?:\r\n|\r|\n)$/, '')
                    : token.content;
                const fenceMark = token.markup || '```';
                const fenceBody = token.content.endsWith('\n') ? token.content : (token.content ? `${token.content}\n` : '');
                const nestedRaw = `${fenceMark}${token.info}\n${fenceBody}${fenceMark}`;
                token.meta = { payload: token.content, raw, nestedRaw, display: true } satisfies MathMeta;
            }
            if (token.type === 'html_block' && token.map && /^[ \t]*<math(?=[\s>])/i.test(token.content)) {
                const rawOriginalHtmlBlock = originalLines.slice(token.map[0], token.map[1]).join('').replace(/(?:\r\n|\r|\n)$/, '');
                token.meta = Object.assign({}, token.meta, { rawOriginalHtmlBlock });
            }
            if (token.type === 'inline') {
                const taskListConsumedLines = Number((token.meta as { taskListConsumedLines?: number } | undefined)?.taskListConsumedLines || 0);
                collectInlineChildren(token.children || [], token, sourceRange, table, tableStart, token.content, taskListConsumedLines);
            } else if (token.type.startsWith('flux_math_')) {
                registerMathToken(token, token, sourceRange, table, tableStart);
            }
        }
        // Release per-parse line array and reference index immediately so reused parser instances never retain old document state (W10-06, R40 F-07).
        delete mathEnv.__fluxMathOriginalLines;
        delete (mathEnv as { __fluxMathScannedRefDefs?: Set<string> }).__fluxMathScannedRefDefs;
    });
    const render: NonNullable<typeof md.renderer.rules.text> = (tokens, index) => {
        const token = tokens[index];
        const meta = token.meta as MathMeta | undefined;
        const display = meta?.display === true || token.type === 'flux_math_block';
        const raw = meta?.raw ?? token.content ?? '';
        const inInlineToken = token.type !== 'flux_math_block';
        const tag = display && !inInlineToken ? 'div' : 'span';
        const baseClass = display && inInlineToken ? 'flux-math-source flux-math-display-inline' : 'flux-math-source';
        if (!meta?.source) {
            return `<${tag} class="${baseClass} math-error" data-math-failure="output" data-flux-unregistered-math="true">${md.utils.escapeHtml(raw)}</${tag}>`;
        }
        return `<${tag} class="${baseClass}" data-math-id="${meta.source.id}">${md.utils.escapeHtml(raw)}</${tag}>`;
    };
    md.renderer.rules.flux_math_inline = render;
    md.renderer.rules.flux_math_block = render;
    md.renderer.rules.flux_mathml_inline = (tokens, index) => {
        const token = tokens[index];
        const meta = token.meta as MathMeta | undefined;
        const raw = meta?.raw ?? token.content ?? '';
        if (meta?.mathmlIdx !== undefined) {
            return `<span data-flux-mathml-idx="${meta.mathmlIdx}">${raw}</span>`;
        }
        return raw;
    };
    return sources;
}
