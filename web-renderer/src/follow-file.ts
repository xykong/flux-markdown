/** Quick Look session-only follow state. No document contents enter diagnostics. */
import { isCommandOrControlOnly, isUnmodifiedKey } from './keyboard-shortcuts';
import { readingRect } from './reading-geometry';
import { clampRangeToRoot } from './selection-content';
import { isRendererOwned } from './renderer-owned';
import { advanceDisplayMathLineState } from './math-syntax';
import { focusedDiagramHostForRoot } from './diagram-focus';

/**
 * What a followed render keeps so the next append parses only its tail.
 * Lines are absolute, 0-based source lines; `restart` is the last top-level block,
 * the only block an append can extend.
 */
export interface FollowSnapshot {
    text: string;
    key: string;
    prefix: string;
    restart?: { line: number; offset: number; html: string; typstSources?: Array<[string, string]> };
    headings: Array<{ line: number; level: number; text: string; id: string; slug?: string; unicodeSlug?: string; consumedUnicodeSlug?: string }>;
    explicitIds?: Array<{ line: number; id: string }>;
    hasDefinitions: boolean;
    firstMathLine?: number;
    hasUnresolvedPrefixContext?: boolean;
    imageSignature?: string;
    hasSchemeImages?: boolean;
    renderVersion?: number;
    renderedTheme?: 'dark' | 'default';
}

/** Character index where the given 0-based line starts across CRLF, bare CR, and LF, or -1. */
export function lineStart(text: string, line: number): number {
    let index = 0;
    for (let current = 0; current < line; current++) {
        while (index < text.length && text[index] !== '\n' && text[index] !== '\r') index++;
        if (index >= text.length) return -1;
        if (text[index] === '\r' && text[index + 1] === '\n') index += 2;
        else index += 1;
    }
    return index;
}

/**
 * First line of the last top-level block in a token stream.
 * - If the last top-level block is a paragraph immediately following a definition list (`dl_open`),
 *   back up to the preceding `dl_open` because appending `: description` can merge the trailing
 *   paragraph as a new `<dt>/<dd>` into that single `<dl>` (W7-11).
 * - If the last top-level block starts directly on the next line after a preceding `paragraph_open`
 *   with no separating blank line (e.g. a bare `#` heading, `-` list, or `---` hr on a partial last line),
 *   back up to that preceding `paragraph_open` so appending characters that turn the line back into
 *   ordinary paragraph text (e.g. `#` -> `#tag$`) reparses the merged paragraph (W8-02).
 */
export function lastBlockLine(tokens: Array<{ type?: string; level: number; nesting: number; map: [number, number] | null }>): number | undefined {
    const topLevel: Array<{ type?: string; map: [number, number] }> = [];
    for (const token of tokens) {
        if (token.level === 0 && token.nesting !== -1 && token.map) {
            topLevel.push({ type: token.type, map: token.map });
        }
    }
    if (topLevel.length === 0) return undefined;
    let idx = topLevel.length - 1;
    if (idx > 0 && topLevel[idx].type === 'paragraph_open' && topLevel[idx - 1].type === 'dl_open') {
        return topLevel[idx - 1].map[0];
    }
    // Walk back across directly adjacent single-line blocks — and 2-line tables/Setext headings
    // whose mutable final delimiter/underline row can be invalidated by an append and merge back
    // into a touching preceding paragraph (W8-02, WR-06).
    while (idx > 0) {
        const cur = topLevel[idx];
        const prev = topLevel[idx - 1];
        const span = cur.map[1] - cur.map[0];
        const canMergeIntoPrevOnAppend = span <= 1
            || ((cur.type === 'table_open' || cur.type === 'heading_open') && span <= 2);
        if (canMergeIntoPrevOnAppend && prev.map[1] === cur.map[0]) {
            idx--;
            if (prev.type === 'paragraph_open') break;
            continue;
        }
        break;
    }
    return topLevel[idx].map[0];
}

/** The earliest direct child that starts at a 1-based source line, searched from the end. */
export function blockElement(root: ParentNode, sourceLine: number, allowEarlier = false): Element | undefined {
    let earliestMatch: Element | undefined;
    for (let node = root.lastChild; node; node = node.previousSibling) {
        if (node.nodeType !== 1) continue;
        const element = node as Element;
        // Skip standalone sibling diagram error notices (e.g. .vega-error/.graphviz-error wrapped
        // in .error-feedback-region) so we match the actual source block preceding them (W6-04).
        if (isRendererOwned(element, 'error-node') && (element.classList.contains('vega-error') || element.classList.contains('graphviz-error'))) {
            continue;
        }
        let source: Element | null = element;
        if (element.classList.contains('block-copy-host') || element.classList.contains('error-feedback-region')) {
            const inner = element.querySelector(':scope > [data-source-line]');
            if (inner && isRendererOwned(inner, 'error-node') && (inner.classList.contains('vega-error') || inner.classList.contains('graphviz-error'))) {
                continue;
            }
            source = inner;
        }
        const value = source?.getAttribute('data-source-line') ?? null;
        if (value === null) {
            if (earliestMatch) break;
            continue;
        }
        const num = Number(value);
        if (num === sourceLine) {
            earliestMatch = element;
            continue;
        }
        if (earliestMatch) return earliestMatch;
        if (!allowEarlier || num < sourceLine) return undefined;
    }
    return earliestMatch;
}

/** Same algorithm as markdown-it-anchor, with O(1) amortized counter cache per slug (W10-07). */
export function uniqueHeadingSlug(
    slug: string,
    env: { headingSlugs?: Set<string>; headingSlugCounters?: Map<string, number> }
): string {
    const used = env.headingSlugs;
    if (!used) return slug;
    const counters = env.headingSlugCounters ?? (env.headingSlugCounters = new Map<string, number>());
    let candidate: string;
    if (!used.has(slug)) {
        candidate = slug;
        if (!counters.has(slug)) counters.set(slug, 1);
    } else {
        let suffix = counters.get(slug) ?? 1;
        candidate = `${slug}-${suffix}`;
        while (used.has(candidate)) {
            suffix++;
            candidate = `${slug}-${suffix}`;
        }
        counters.set(slug, suffix + 1);
    }
    used.add(candidate);
    return candidate;
}

/** Elements inside or equal to any root; decoration then skips kept blocks. */
export function queryRoots(roots: readonly Element[], selector: string): Element[] {
    return roots.flatMap(root => [...(root.matches(selector) ? [root] : []), ...Array.from(root.querySelectorAll(selector))]);
}

function selectionTargetsForRoot(root: HTMLElement): HTMLElement[] {
    // W30-02: Include any diagram currently moved into Diagram Focus (`body > section#diagram-focus`)
    // alongside `#markdown-preview` so Quick Look selection protection and Follow status dynamically
    // cover focused diagram labels too.
    const focused = focusedDiagramHostForRoot(root);
    return focused && !root.contains(focused) ? [root, focused] : [root];
}

export function documentSelection(root: HTMLElement): boolean {
    const selection = window.getSelection();
    if (!selection || !selection.rangeCount || selection.isCollapsed) return false;
    // W32-04: Match selection-copy's ownership-aware UI control exclusion so authored elements
    // sharing renderer class names (e.g. `<p class="mermaid-tools">`) remain selection-protected
    // while genuine renderer toolbars and native form controls stay excluded.
    const isControl = (node: Node | null): boolean => {
        let cur: Element | null = node instanceof Element ? node : node?.parentElement ?? null;
        while (cur) {
            if (cur.matches('button,input,textarea,select,[contenteditable="true"]')) return true;
            if ((isRendererOwned(cur, 'ui-control') && !cur.classList.contains('source-diff-gutter')) || isRendererOwned(cur, 'blockquote-placeholder')) return true;
            cur = cur.parentElement;
        }
        return false;
    };
    if (isControl(selection.anchorNode) || isControl(selection.focusNode)) return false;
    const range = selection.getRangeAt(0);
    for (const target of selectionTargetsForRoot(root)) {
        const clamped = clampRangeToRoot(target, range);
        if (clamped && (clamped.toString().length > 0 || !!clamped.cloneContents().querySelector('img, svg, hr'))) {
            return true;
        }
    }
    return false;
}
export function copyPending(root: HTMLElement): boolean {
    for (const target of selectionTargetsForRoot(root)) {
        for (const el of Array.from(target.querySelectorAll('[data-copy-state="pending"]'))) {
            if (isRendererOwned(el, 'ui-control')) return true;
        }
    }
    return false;
}
export async function waitForSafeCommit(
    root: HTMLElement,
    isCurrent: () => boolean,
    signal?: AbortSignal
): Promise<boolean> {
    while (documentSelection(root) || copyPending(root)) {
        if (!isCurrent() || signal?.aborted) return false;
        await new Promise<void>(resolve => {
            if (signal?.aborted) {
                resolve();
                return;
            }
            let settled = false;
            const finish = () => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                signal?.removeEventListener('abort', finish);
                resolve();
            };
            const timer = setTimeout(finish, 50);
            signal?.addEventListener('abort', finish, { once: true });
        });
        if (!isCurrent() || signal?.aborted) return false;
    }
    return isCurrent() && !signal?.aborted;
}

/**
 * Waits until none of the live target subtrees currently hold a user text selection or pending
 * copy receipt, re-evaluating all live scopes in one atomic check on every poll so selections
 * cannot jump between Focus and preview mid-wait and unrelated text selections never stall
 * diagram-only updates (W22-11, W22-12).
 */
export async function waitForSafeTargetsCommit(
    getTargets: () => readonly HTMLElement[],
    isCurrent: () => boolean
): Promise<boolean> {
    const anyTargetBlocked = (): boolean => {
        const targets = getTargets();
        for (const target of targets) {
            if (!target.isConnected) continue;
            if (documentSelection(target) || copyPending(target)) return true;
        }
        return false;
    };
    while (anyTargetBlocked()) {
        await new Promise<void>(resolve => setTimeout(resolve, 50));
        if (!isCurrent()) return false;
    }
    return isCurrent() && !anyTargetBlocked();
}

export interface PrefixContextToken {
    type?: string;
    content?: string;
    map: [number, number] | null;
    children?: ReadonlyArray<{ type?: string; content?: string }> | null;
}

const FOLLOW_HTML_VOID_ELEMENTS = new Set([
    'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
    'link', 'meta', 'param', 'source', 'track', 'wbr',
]);

/**
 * Detects an unclosed HTML container (e.g. `<table>` whose `</table>` or next `<tr>` has not yet
 * arrived before `restartLine`) in the Follow prefix so incremental tail parsing never detaches
 * a closing tag or foster-parented sibling from its enclosing HTML block (R43 F-01).
 */
export function hasUnclosedHtmlTagInPrefix(
    tokens: ReadonlyArray<PrefixContextToken> | undefined,
    restartLine: number | undefined,
    sourceLineOffset = 0
): boolean {
    if (!tokens || restartLine === undefined || restartLine <= 0) return false;
    const openStack: string[] = [];

    const scanHtml = (html: string): boolean => {
        const len = html.length;
        for (let i = 0; i < len;) {
            if (html[i] !== '<') {
                i++;
                continue;
            }
            if (html.startsWith('<!--', i)) {
                const endComment = html.indexOf('-->', i + 4);
                if (endComment < 0) return true;
                i = endComment + 3;
                continue;
            }
            if (html[i + 1] === '!' || html[i + 1] === '?') {
                const endDecl = html.indexOf('>', i + 2);
                i = endDecl >= 0 ? endDecl + 1 : len;
                continue;
            }
            let j = i + 1;
            const isClosing = j < len && html[j] === '/';
            if (isClosing) j++;
            const nameStart = j;
            while (j < len && /[A-Za-z0-9-]/.test(html[j])) j++;
            const tagName = html.slice(nameStart, j).toLowerCase();
            if (!tagName || (j < len && !/[\s/>]/.test(html[j]))) {
                i++;
                continue;
            }
            let quote: '"' | "'" | null = null;
            let k = j;
            while (k < len) {
                const ch = html[k];
                if (quote) {
                    if (ch === quote) quote = null;
                } else if (ch === '"' || ch === "'") {
                    quote = ch;
                } else if (ch === '>') {
                    break;
                }
                k++;
            }
            if (k >= len) {
                // Incomplete tag fragment in prefix.
                return true;
            }
            let tail = k - 1;
            while (tail >= j && /\s/.test(html[tail])) tail--;
            const selfClosing = !isClosing && tail >= j && html[tail] === '/';
            if (isClosing) {
                for (let s = openStack.length - 1; s >= 0; s--) {
                    if (openStack[s] === tagName) {
                        openStack.length = s;
                        break;
                    }
                }
            } else if (!selfClosing && !FOLLOW_HTML_VOID_ELEMENTS.has(tagName)) {
                openStack.push(tagName);
            }
            i = k + 1;
        }
        return false;
    };

    for (const tok of tokens) {
        if (!tok.map) continue;
        const start = tok.map[0] - sourceLineOffset;
        if (start >= restartLine) continue;
        if (tok.type === 'html_block' && tok.content) {
            if (scanHtml(tok.content)) return true;
        } else if (tok.type === 'inline' && Array.isArray(tok.children)) {
            for (const child of tok.children) {
                if (child.type === 'html_inline' && child.content) {
                    if (scanHtml(child.content)) return true;
                }
            }
        }
    }
    return openStack.length > 0;
}

/**
 * Returns true when `cut` has a following authored top-level sibling that is unaccounted for by
 * `cutSourceLine` (e.g. a foster-parented `<table>` with no `data-source-line` or an out-of-order
 * earlier block), or when an earlier sibling carries a source line strictly after `cutSourceLine`.
 * In those cases DOM order cannot be proven to match the source cut, so Follow falls back to a
 * whole-fragment parse instead of truncating trailing content (R43 F-01).
 */
export function hasUnaccountedFollowDomOrder(cut: Element, cutSourceLine: number): boolean {
    const readOwnSourceLine = (el: Element): number | null => {
        let source: Element | null = el;
        if (el.classList.contains('block-copy-host') || el.classList.contains('error-feedback-region')) {
            source = el.querySelector(':scope > [data-source-line]');
        }
        const raw = source?.getAttribute('data-source-line') ?? null;
        if (raw === null) return null;
        const parsed = Number(raw);
        return Number.isFinite(parsed) ? parsed : null;
    };
    const isRendererTrailingChrome = (el: Element): boolean => {
        if (
            isRendererOwned(el, 'error-node')
            || isRendererOwned(el, 'ui-control')
            || isRendererOwned(el, 'diagnostic-notice')
            || isRendererOwned(el, 'blockquote-placeholder')
            || isRendererOwned(el, 'ui-wrapper')
        ) {
            if (el.classList.contains('error-feedback-region')) {
                const inner = el.querySelector(':scope > [data-source-line]');
                if (inner && !isRendererOwned(inner, 'error-node')) return false;
            }
            return true;
        }
        return false;
    };

    for (let sib = cut.nextElementSibling; sib; sib = sib.nextElementSibling) {
        if (isRendererTrailingChrome(sib)) continue;
        const sibLine = readOwnSourceLine(sib);
        if (sibLine === null || sibLine < cutSourceLine) {
            return true;
        }
    }
    for (let sib = cut.previousElementSibling; sib; sib = sib.previousElementSibling) {
        if (isRendererTrailingChrome(sib)) continue;
        const sibLine = readOwnSourceLine(sib);
        if (sibLine !== null && sibLine > cutSourceLine) {
            return true;
        }
    }
    return false;
}

/**
 * Detects prefix constructs whose interpretation can change retroactively when later text is appended:
 * - Unmatched display math openers (`$$`, `\[`, `\begin{equation|align|gather}`)
 * - Unclosed multiline HTML comments reaching the restart boundary
 * - Lettered typography sequences like `(a)` / `(b)` that protect subsequent `(c)` / `(r)` / `(tm)`
 * When parsed markdown-it `tokens` are supplied, fenced-code and HTML-block ranges are derived
 * directly from real block tokens so example fences inside HTML comments never hide an unfinished
 * display equation beneath the comment (W26-04).
 */
export function detectUnresolvedPrefixContext(
    text: string,
    restartLine: number | undefined,
    tokens?: ReadonlyArray<PrefixContextToken>,
    sourceLineOffset = 0
): boolean {
    if (restartLine === undefined || restartLine <= 0) return false;
    // Match markdown-it / lineStart line splitting across CRLF, bare CR, and LF (W5-11).
    const lines = text.split(/\r\n|\r|\n/);
    const prefixLines = lines.slice(0, restartLine);

    const opaqueTokenRanges: Array<[number, number]> = [];
    if (tokens) {
        for (const tok of tokens) {
            if (!tok.map) continue;
            if (tok.type !== 'fence' && tok.type !== 'code_block' && tok.type !== 'html_block') continue;
            const start = tok.map[0] - sourceLineOffset;
            const end = tok.map[1] - sourceLineOffset;
            if (end <= 0 || start >= restartLine) continue;
            // If an HTML block reaching the restart boundary contains an unclosed HTML comment,
            // reject prefix reuse so subsequent `-->` reparses the full document cleanly.
            if (tok.type === 'html_block' && end >= restartLine && tok.content) {
                const lastOpen = tok.content.lastIndexOf('<!--');
                const lastClose = tok.content.lastIndexOf('-->');
                if (lastOpen >= 0 && lastOpen > lastClose) {
                    return true;
                }
            }
            opaqueTokenRanges.push([Math.max(0, start), Math.min(restartLine, end)]);
        }
    }
    // W32-12: Sort and merge opaque ranges once so prefix scanning advances a monotonic cursor
    // in O(N log N + lines) instead of rescanning all fence intervals on every line.
    const mergedOpaqueRanges: Array<[number, number]> = [];
    if (opaqueTokenRanges.length > 0) {
        opaqueTokenRanges.sort((a, b) => (a[0] - b[0]) || (a[1] - b[1]));
        for (const [start, end] of opaqueTokenRanges) {
            const last = mergedOpaqueRanges[mergedOpaqueRanges.length - 1];
            if (last && start <= last[1]) {
                if (end > last[1]) last[1] = end;
            } else {
                mergedOpaqueRanges.push([start, end]);
            }
        }
    }

    let inFence = false;
    let fenceChar = '';
    let fenceLen = 0;
    let inHtmlComment = false;
    let openDisplayMath: string | null = null;
    let hasLetterSequence = false;
    let opaqueCursor = 0;

    for (let lineIdx = 0; lineIdx < prefixLines.length; lineIdx++) {
        const rawLine = prefixLines[lineIdx];
        if (tokens) {
            while (opaqueCursor < mergedOpaqueRanges.length && mergedOpaqueRanges[opaqueCursor][1] <= lineIdx) {
                opaqueCursor++;
            }
            if (opaqueCursor < mergedOpaqueRanges.length && lineIdx >= mergedOpaqueRanges[opaqueCursor][0]) {
                lineIdx = mergedOpaqueRanges[opaqueCursor][1] - 1;
                continue;
            }
        } else {
            if (inHtmlComment) {
                if (rawLine.includes('-->')) {
                    inHtmlComment = false;
                }
                continue;
            }
            if (!inFence && /^ {0,3}<!--/.test(rawLine)) {
                const openIdx = rawLine.indexOf('<!--');
                const closeIdx = rawLine.indexOf('-->', openIdx + 4);
                if (closeIdx < 0) {
                    inHtmlComment = true;
                }
                continue;
            }
            const fenceMatch = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(rawLine);
            if (fenceMatch) {
                const ch = fenceMatch[1][0];
                const len = fenceMatch[1].length;
                const info = fenceMatch[2];
                if (!inFence) {
                    // CommonMark §4.5: backtick code-fence info strings cannot contain backticks
                    // (so inline code spans like ```` ```sample``` ```` never open a fence — W25-02).
                    if (!(ch === '`' && info.includes('`'))) {
                        inFence = true;
                        fenceChar = ch;
                        fenceLen = len;
                        continue;
                    }
                } else if (ch === fenceChar && len >= fenceLen && info.trim() === '') {
                    inFence = false;
                    continue;
                }
            }
            if (inFence) continue;
        }

        const trimmed = rawLine.trim();
        const wasOpenDisplayMath = openDisplayMath !== null;
        openDisplayMath = advanceDisplayMathLineState(openDisplayMath, trimmed);
        if (wasOpenDisplayMath) {
            continue;
        }
        if (/\([abde-z]\)/i.test(rawLine)) {
            hasLetterSequence = true;
        }
    }
    return inHtmlComment || openDisplayMath !== null || hasLetterSequence;
}

const passiveWheelListeners = new Set<(event: WheelEvent) => void>();
let passiveWheelInstalled = false;
const dispatchPassiveWheel = (event: WheelEvent) => {
    for (const listener of passiveWheelListeners) listener(event);
};

/**
 * Shares the single passive global `wheel` observer across Follow pause detection and Help
 * modifier-hold cancellation so native pinch/scroll stays completely unblocked (W14-20, W22-35, W23-12).
 */
export function subscribePassiveWheel(listener: (event: WheelEvent) => void): () => void {
    passiveWheelListeners.add(listener);
    if (!passiveWheelInstalled) {
        passiveWheelInstalled = true;
        window.addEventListener('wheel', dispatchPassiveWheel, { passive: true });
    }
    return () => {
        passiveWheelListeners.delete(listener);
        if (passiveWheelListeners.size === 0 && passiveWheelInstalled) {
            passiveWheelInstalled = false;
            window.removeEventListener('wheel', dispatchPassiveWheel);
        }
    };
}

function isHelpModalOwningInput(target?: EventTarget | null): boolean {
    if (document.querySelector('body > div#help-overlay[role="dialog"].help-overlay-visible')) {
        return true;
    }
    const el = target instanceof Element ? target : (target instanceof Node ? target.parentElement : null);
    return !!el?.closest('body > div#help-overlay[role="dialog"]');
}

export class FollowFile {
    private unsubscribeWheel?: () => void;
    private active = false;
    private paused = false;
    private observer?: ResizeObserver;
    private restoring = false;
    private commitToken = 0;
    private activeCommitToken: number | null = null;
    private explicitUserInputDuringCommit = false;
    private userMovedDuringCommit = false;
    private get committing(): boolean { return this.activeCommitToken !== null; }
    private anchor?: { node: Element; line: number | null; tag: string; text: string; top: number; scroll: number };
    private pause = () => {
        if (!this.active) return;
        this.paused = true;
        if (this.committing) {
            // Remember explicit reader navigation while a commit is awaiting async diagrams so
            // subsequent scroll movement retires the pre-commit anchor instead of snapping back (W20-04).
            this.explicitUserInputDuringCommit = true;
            this.anchor = undefined;
            return;
        }
        this.captureAnchor();
    };
    private wheel = (event: WheelEvent) => {
        if (isHelpModalOwningInput(event.target)) return;
        this.pause();
    };
    private touchMove = (event: Event) => {
        if (isHelpModalOwningInput(event.target)) return;
        this.pause();
    };
    private key = (event: KeyboardEvent) => {
        if (isHelpModalOwningInput(event.target)) return;
        if (isUnmodifiedKey(event, ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' ', 'Tab']) ||
            (isCommandOrControlOnly(event) && event.key.toLowerCase() === 'f')) this.pause();
    };
    private pointer = (event: Event) => {
        if (isHelpModalOwningInput(event.target)) return;
        const target = event.target;
        if (target === document.documentElement || target === document.body ||
            (target instanceof Element && target.closest('a, button, input, #toc-container, #search-container'))) this.pause();
    };
    private scroll = () => {
        if (this.restoring) return;
        if (this.committing) {
            if (this.explicitUserInputDuringCommit) {
                this.userMovedDuringCommit = true;
                this.anchor = undefined;
            }
            return;
        }
        // Layout, scroll anchoring and our own scrollTo also emit scroll events.
        // Pause on explicit navigation input, not a transient layout coordinate.
        if (this.paused) this.captureAnchor();
    };
    constructor(private root: HTMLElement) {
        this.unsubscribeWheel = subscribePassiveWheel(this.wheel);
        window.addEventListener('touchmove', this.touchMove, { passive: true });
        window.addEventListener('keydown', this.key);
        window.addEventListener('scroll', this.scroll);
        document.addEventListener('pointerdown', this.pointer, true);
        if (typeof ResizeObserver !== 'undefined') {
            this.observer = new ResizeObserver(() => {
                if (this.committing) return;
                if (this.paused) this.restoreAnchor();
                else this.settle();
            });
        }
    }
    owns(root: HTMLElement): boolean { return this.root === root; }
    /** Explicit user-scroll notification from native Ctrl+wheel scrollReadingSurface (S5-12, W20-04). */
    notifyUserScroll(): void {
        if (this.active && this.committing) {
            this.paused = true;
            this.explicitUserInputDuringCommit = true;
            this.userMovedDuringCommit = true;
            this.anchor = undefined;
            return;
        }
        this.pause();
    }
    set(active: boolean): void {
        this.active = active; this.paused = false; this.anchor = undefined;
        this.commitToken++;
        this.activeCommitToken = null;
        this.explicitUserInputDuringCommit = false;
        this.userMovedDuringCommit = false;
        if (active) this.observer?.observe(this.root); else this.observer?.disconnect();
        this.settle();
    }
    status(): { active: boolean; paused: boolean; selected: boolean; copying: boolean } {
        const selected = documentSelection(this.root);
        if (selected && !this.paused) this.pause();
        return { active: this.active, paused: this.paused, selected, copying: copyPending(this.root) };
    }
    /** Freezes the paused anchor before DOM replacement and returns a unique ownership token (W13-01). */
    beginCommit(): number {
        if (this.paused && !this.anchor) {
            this.captureAnchor();
        }
        const token = ++this.commitToken;
        this.activeCommitToken = token;
        this.explicitUserInputDuringCommit = false;
        this.userMovedDuringCommit = false;
        return token;
    }
    endCommit(token?: number): void {
        if (token === undefined || this.activeCommitToken === token) {
            const movedDuringCommit = this.userMovedDuringCommit;
            this.activeCommitToken = null;
            this.explicitUserInputDuringCommit = false;
            this.userMovedDuringCommit = false;
            if (movedDuringCommit && this.paused) {
                this.captureAnchor();
            }
        }
    }
    private visualTop(el: Element): number {
        return readingRect(el).top;
    }
    private visualBottom(el: Element): number {
        return readingRect(el).bottom;
    }
    captureAnchor(): void {
        if (!this.paused || this.restoring || this.committing) return;
        const node = Array.from(this.root.querySelectorAll('[data-source-line]')).find(el => this.visualBottom(el) > 0);
        if (node) {
            const rawLine = Number(node.getAttribute('data-source-line'));
            this.anchor = {
                node,
                line: Number.isFinite(rawLine) ? rawLine : null,
                tag: node.tagName,
                text: this.anchorText(node),
                top: this.visualTop(node),
                scroll: window.scrollY,
            };
        }
    }
    private anchorText(node: Element): string {
        const clone = node.cloneNode(true) as Element;
        clone.querySelectorAll('.block-copy-tools,.selection-copy-tools,.error-feedback-controls').forEach(el => el.remove());
        return clone.textContent || '';
    }
    restoreAnchor(): void {
        if (!this.paused || !this.anchor) return;
        const saved = this.anchor;
        const candidates = Array.from(this.root.querySelectorAll('[data-source-line]'));
        let node: Element | undefined;
        if (this.root.contains(saved.node)) {
            node = saved.node;
        } else {
            const textMatches = candidates.filter(el => el.tagName === saved.tag && this.anchorText(el) === saved.text);
            if (textMatches.length === 1) {
                node = textMatches[0];
            } else if (textMatches.length > 1 && saved.line !== null) {
                // Disambiguate repeated text lines by closest original source line.
                textMatches.sort((a, b) => {
                    const la = Number(a.getAttribute('data-source-line')) || 0;
                    const lb = Number(b.getAttribute('data-source-line')) || 0;
                    return Math.abs(la - saved.line!) - Math.abs(lb - saved.line!);
                });
                node = textMatches[0];
            } else if (saved.line !== null) {
                node = candidates.find(el => Number(el.getAttribute('data-source-line')) === saved.line);
            }
        }
        this.restoring = true;
        window.scrollTo(0, node ? window.scrollY + this.visualTop(node) - saved.top : saved.scroll);
        if (node) {
            const rawLine = Number(node.getAttribute('data-source-line'));
            this.anchor = {
                ...saved,
                node,
                line: Number.isFinite(rawLine) ? rawLine : saved.line,
                top: this.visualTop(node),
                scroll: window.scrollY,
            };
        }
        this.restoring = false;
    }
    settle(): void {
        const status = this.status();
        if (status.active && !status.paused) {
            // Scroll the scrolling element, not the last source node: trailing
            // margins and asynchronously sized content must also be visible.
            const bottom = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
            window.scrollTo(0, bottom);
        }
    }
    dispose(): void {
        this.active = false; this.activeCommitToken = null; this.observer?.disconnect();
        this.unsubscribeWheel?.(); this.unsubscribeWheel = undefined;
        window.removeEventListener('touchmove', this.touchMove);
        window.removeEventListener('keydown', this.key); window.removeEventListener('scroll', this.scroll);
        document.removeEventListener('pointerdown', this.pointer, true);
    }
}
