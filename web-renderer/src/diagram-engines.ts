import { queryRoots, waitForSafeCommit } from './follow-file';
import { escapeHtml } from './frontmatter';
import { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';
import { rendererLabels } from './renderer-strings';
import { sanitizeDiagramHTML } from './safe-html';
import { markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { originalDiagramSource, rememberDiagramSource } from './diagram-source-store';
import { ensureMermaidLayoutHost, rebindMermaidSVG } from './mermaid-layout';

let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;
let mermaidRenderCounter = 0;
let graphvizInstance: { dot: (src: string) => string } | null = null;
let defaultVegaTimeoutMs = 15000;

export function setVegaRenderTimeoutForTesting(ms: number): void {
    defaultVegaTimeoutMs = ms;
}

class VegaAbortedError extends Error {
    constructor() {
        super('Vega render cancelled');
        this.name = 'VegaAbortedError';
    }
}

interface VegaBackgroundPolicy {
    /** Whether the author explicitly declared `background` (preserve it, do not paint over it). */
    specified: boolean;
    /** Whether that declared background paints an opaque surface (suppress dark foreground defaults). */
    isOpaque: boolean;
}

function isZeroCSSAlpha(raw: string): boolean {
    const trimmed = raw.trim();
    if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?%?$/i.test(trimmed)) return false;
    const numeric = Number(trimmed.endsWith('%') ? trimmed.slice(0, -1) : trimmed);
    return Number.isFinite(numeric) && numeric <= 0;
}

function isTransparentBackgroundValue(value: unknown): boolean {
    if (value === null) return true;
    if (typeof value !== 'string') return false;
    const v = value.trim().toLowerCase();
    if (!v || v === 'transparent' || v === 'none') return true;
    if (/^#(?:[0-9a-f]{3}0|[0-9a-f]{6}00)$/.test(v)) return true;
    const fnMatch = /^(rgba?|hsla?|hwb|(?:ok)?(?:lab|lch)|color)\(([^()]+)\)$/.exec(v);
    if (!fnMatch) return false;
    const fn = fnMatch[1];
    const args = fnMatch[2].trim();
    const slashIdx = args.indexOf('/');
    if (slashIdx >= 0) {
        if (args.indexOf('/', slashIdx + 1) >= 0) return false;
        return isZeroCSSAlpha(args.slice(slashIdx + 1));
    }
    if ((fn === 'rgb' || fn === 'rgba' || fn === 'hsl' || fn === 'hsla') && args.includes(',')) {
        const parts = args.split(',');
        if (parts.length === 4) {
            return isZeroCSSAlpha(parts[3]);
        }
    }
    return false;
}

function analyzeVegaAuthorBackground(rawSpec: unknown): VegaBackgroundPolicy {
    if (typeof rawSpec !== 'object' || rawSpec === null) return { specified: false, isOpaque: false };
    const obj = rawSpec as Record<string, unknown>;
    if (obj.background !== undefined) {
        return { specified: true, isOpaque: !isTransparentBackgroundValue(obj.background) };
    }
    const cfg = obj.config;
    if (typeof cfg === 'object' && cfg !== null && (cfg as Record<string, unknown>).background !== undefined) {
        const bg = (cfg as Record<string, unknown>).background;
        return { specified: true, isOpaque: !isTransparentBackgroundValue(bg) };
    }
    return { specified: false, isOpaque: false };
}

/**
 * Prepares a Vega-Lite spec BEFORE compilation so Vega-Lite's compiler does not bake
 * default `"black"` into `marks[i].encode.update.fill.value` for text marks in dark mode (W5-01, W8-14),
 * while preserving explicit author `mark`, `encoding`, `config.text`, `config.style.text`, and `background`.
 * Transparent backgrounds (`background: "transparent"` / `null`) still receive dark-mode readable text defaults.
 */
function prepareVegaLiteSpecForTheme(
    rawSpec: unknown,
    isDark: boolean,
    authorBg: VegaBackgroundPolicy
): unknown {
    if (!isDark || authorBg.isOpaque || typeof rawSpec !== 'object' || rawSpec === null) {
        return rawSpec;
    }
    const spec = { ...(rawSpec as Record<string, unknown>) };
    const config = (typeof spec.config === 'object' && spec.config !== null
        ? { ...(spec.config as Record<string, unknown>) }
        : {}) as Record<string, unknown>;
    const style = (typeof config.style === 'object' && config.style !== null
        ? (config.style as Record<string, unknown>)
        : {}) as Record<string, unknown>;
    const styleText = style.text;
    const styleTextHasColor = typeof styleText === 'object' && styleText !== null
        && ((styleText as Record<string, unknown>).fill !== undefined || (styleText as Record<string, unknown>).color !== undefined);
    const existingText = (typeof config.text === 'object' && config.text !== null
        ? { ...(config.text as Record<string, unknown>) }
        : {}) as Record<string, unknown>;
    if (!styleTextHasColor && existingText.fill === undefined && existingText.color === undefined) {
        existingText.color = '#e6edf3';
        config.text = existingText;
    }
    spec.config = config;
    return spec;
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
    authorBg?: VegaBackgroundPolicy
): void {
    const config = (typeof vegaSpec.config === 'object' && vegaSpec.config !== null
        ? { ...(vegaSpec.config as Record<string, unknown>) }
        : {}) as Record<string, unknown>;
    const bgPolicy: VegaBackgroundPolicy = authorBg ?? analyzeVegaAuthorBackground(vegaSpec);
    if (!bgPolicy.specified) {
        const bg = isDark ? '#0d1117' : '#ffffff';
        config.background = bg;
        // Replace compiler-generated top-level default background (e.g. Vega-Lite's `"white"`).
        if (vegaSpec.background !== undefined) {
            vegaSpec.background = bg;
        }
    }
    if (isDark && !bgPolicy.isOpaque) {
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

        let katexCssFailed = false;
        const needsKatex = mermaidDivs.some(div => (div.textContent || '').includes('$$'));
        if (needsKatex) {
            try {
                await import('katex/dist/katex.min.css');
                if (!isCurrent()) return;
            } catch {
                logToSwift('JS Error loading katex stylesheet for mermaid');
                if (!isCurrent()) return;
                katexCssFailed = true;
            }
        }

        for (const div of mermaidDivs) {
            if (!isCurrent()) return;
            const stored = originalDiagramSource(div);
            const code = stored?.source ?? (div.textContent || '');
            rememberDiagramSource(div, 'mermaid', code);
            if (katexCssFailed && code.includes('$$')) {
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent() || !div.isConnected) continue;
                div.classList.add('mermaid-error', 'module-load-error');
                markRendererOwned(div, 'error-node');
                continue;
            }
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
                div.querySelectorAll('.katex-error').forEach(el => markRendererOwned(el, 'error-node'));
                onDiagramMounted?.(div);
            } catch (renderErr: unknown) {
                if (!isCurrent()) return;
                // Preserve live Quick Look selection/copy even on Mermaid error replacement (W8-12).
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent() || !div.isConnected) return;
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
        if (!isCurrent()) return;
        if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
        if (isCurrent()) {
            // Only mark pending Mermaid blocks from THIS batch (never already-rendered diagrams in Follow, W10-04).
            mermaidDivs.forEach(block => {
                if (!block.isConnected || block.querySelector('svg')) return;
                block.classList.add('mermaid-error', 'module-load-error');
                markRendererOwned(block, 'error-node');
            });
        }
    }
}

function createMonitoredVegaView(
    vegaModule: typeof import('vega'),
    runtime: ReturnType<(typeof import('vega'))['parse']>,
    abortSignal?: AbortSignal
): { view: InstanceType<(typeof import('vega'))['View']>; getLoadFailure: () => string | null } {
    let loadFailure: string | null = null;
    const recordFailure = (reason: string) => {
        if (!loadFailure) loadFailure = reason;
    };
    const logger = {
        level: () => 2,
        error: (...args: unknown[]) => {
            recordFailure(args.map(a => (a instanceof Error ? a.message : String(a))).join(' ').trim() || 'Vega runtime error');
        },
        warn: (...args: unknown[]) => {
            const first = typeof args[0] === 'string' ? args[0] : '';
            if (/loading failed|data ingestion failed/i.test(first)) {
                recordFailure(args.map(a => (a instanceof Error ? a.message : String(a))).join(' ').trim());
            }
        },
        info: () => {},
        debug: () => {},
    };
    const vegaLoaderFactory = (vegaModule as unknown as {
        loader?: (opts?: { http?: { signal?: AbortSignal } }) => unknown;
    }).loader;
    const loader = typeof vegaLoaderFactory === 'function' && abortSignal
        ? vegaLoaderFactory({ http: { signal: abortSignal } })
        : undefined;
    const viewOptions: Record<string, unknown> = { renderer: 'svg', logger };
    if (loader) viewOptions.loader = loader;
    const view = new vegaModule.View(runtime, viewOptions as never);
    const dfView = view as unknown as {
        request?: (url: string, format?: unknown) => Promise<{ data?: unknown; status?: number }>;
    };
    if (typeof dfView.request === 'function') {
        const originalRequest = dfView.request.bind(dfView);
        dfView.request = async (url: string, format?: unknown) => {
            try {
                const res = await originalRequest(url, format);
                if (res && typeof res.status === 'number' && res.status < 0) {
                    recordFailure(res.status === -2 ? 'Vega dataset parse failed' : 'Vega dataset load failed');
                }
                return res;
            } catch (err) {
                recordFailure(err instanceof Error ? err.message : 'Vega dataset load failed');
                throw err;
            }
        };
    }
    return { view, getLoadFailure: () => loadFailure };
}

/**
 * Runs a Vega `view.toSVG()` inside a bounded timeout and cancellation scope so a stalled
 * dataset or SVG conversion never outlives its document or postpones `view.finalize()` (W11-07).
 */
async function renderMonitoredVegaSVG(
    vegaModule: typeof import('vega'),
    runtime: ReturnType<(typeof import('vega'))['parse']>,
    signal?: AbortSignal,
    timeoutMs = defaultVegaTimeoutMs
): Promise<string> {
    if (signal?.aborted) throw new VegaAbortedError();
    const localController = typeof AbortController === 'function' ? new AbortController() : null;
    const monitored = createMonitoredVegaView(vegaModule, runtime, localController?.signal);
    const view = monitored.view;
    let finalized = false;
    const finalizeOnce = () => {
        if (finalized) return;
        finalized = true;
        try { localController?.abort(); } catch { /* ignore */ }
        try { view.finalize(); } catch { /* ignore */ }
    };

    let timer: ReturnType<typeof setTimeout> | undefined;
    let onAbort: (() => void) | undefined;
    try {
        const svgPromise = Promise.resolve().then(() => view.toSVG());
        // Silence late rejections if cancellation or timeout wins the race.
        svgPromise.catch(() => {});

        const racers: Array<Promise<string>> = [svgPromise];
        if (signal) {
            racers.push(new Promise<never>((_, reject) => {
                if (signal.aborted) {
                    finalizeOnce();
                    reject(new VegaAbortedError());
                    return;
                }
                onAbort = () => {
                    finalizeOnce();
                    reject(new VegaAbortedError());
                };
                signal.addEventListener('abort', onAbort, { once: true });
            }));
        }
        if (Number.isFinite(timeoutMs) && timeoutMs > 0) {
            racers.push(new Promise<never>((_, reject) => {
                timer = setTimeout(() => {
                    finalizeOnce();
                    reject(new Error('Vega rendering timed out'));
                }, timeoutMs);
            }));
        }

        const svgStr = await Promise.race(racers);
        if (signal?.aborted) throw new VegaAbortedError();
        const dataFailure = monitored.getLoadFailure();
        if (dataFailure) {
            throw new Error(dataFailure);
        }
        return svgStr;
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        if (onAbort && signal) signal.removeEventListener('abort', onAbort);
        finalizeOnce();
    }
}

export async function renderVegaDiagrams(
    roots: readonly Element[],
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    outputDiv?: HTMLElement,
    protectSelection = false,
    onDiagramMounted?: (el: Element) => void,
    options?: { signal?: AbortSignal; timeoutMs?: number }
): Promise<void> {
    const vegaBlocks = queryRoots(roots, 'pre.hljs code.language-vega, pre.hljs code.language-vega-lite');
    if (vegaBlocks.length === 0) return;
    const signal = options?.signal;
    const timeoutMs = options?.timeoutMs ?? defaultVegaTimeoutMs;

    const needsVegaLite = vegaBlocks.some(block => block.classList.contains('language-vega-lite'));
    let vegaModule: typeof import('vega') | null = null;
    let vegaLiteModule: typeof import('vega-lite') | null = null;

    // Load plain Vega independently from Vega-Lite so a Vega-Lite failure never blocks plain Vega charts.
    try {
        vegaModule = await import('vega');
        if (!isCurrent() || signal?.aborted) return;
    } catch {
        logToSwift('[Vega] Failed to load vega module');
        if (isCurrent() && !signal?.aborted) {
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
            if (!isCurrent() || signal?.aborted) return;
        } catch {
            logToSwift('[Vega] Failed to load vega-lite module');
            if (!isCurrent() || signal?.aborted) return;
            vegaBlocks.forEach(block => {
                if (block.classList.contains('language-vega-lite') && block.parentElement) {
                    block.parentElement.classList.add('vega-error', 'module-load-error');
                    markRendererOwned(block.parentElement, 'error-node');
                }
            });
        }
    }

    for (const block of vegaBlocks) {
        if (!isCurrent() || signal?.aborted) return;
        const pre = block.parentElement;
        if (!pre || !pre.isConnected) continue;
        const isVegaLite = block.classList.contains('language-vega-lite');
        if (isVegaLite && !vegaLiteModule) continue;
        const src = block.textContent || '';
        try {
            const rawSpec = JSON.parse(src);
            const authorBg = analyzeVegaAuthorBackground(rawSpec);
            const isDark = theme === 'dark';
            const compiledInput = isVegaLite ? prepareVegaLiteSpecForTheme(rawSpec, isDark, authorBg) : rawSpec;
            const vegaSpec = isVegaLite ? vegaLiteModule!.compile(compiledInput as never).spec : rawSpec;
            applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
            const runtime = vegaModule!.parse(vegaSpec);
            const svgStr = await renderMonitoredVegaSVG(vegaModule!, runtime, signal, timeoutMs);
            if (!isCurrent() || signal?.aborted) return;
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, () => isCurrent() && !signal?.aborted)) return;
            if (!isCurrent() || signal?.aborted) return;
            if (!pre.isConnected) continue;
            const wrapper = document.createElement('div');
            wrapper.className = 'vega-diagram';
            wrapper.setAttribute('data-vega-kind', isVegaLite ? 'vega-lite' : 'vega');
            rememberDiagramSource(wrapper, isVegaLite ? 'vega-lite' : 'vega', src);
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            if (!wrapper.querySelector('svg')) {
                throw new Error('Vega returned no SVG');
            }
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (err instanceof VegaAbortedError || !isCurrent() || signal?.aborted) return;
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, () => isCurrent() && !signal?.aborted)) return;
            if (!isCurrent() || signal?.aborted || !pre.isConnected) continue;
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift('[Vega] Render error');
            const errDiv = document.createElement('div');
            errDiv.className = 'vega-error';
            errDiv.textContent = `${rendererLabels().vegaError}: ${msg}`;
            copySourceRange(pre, errDiv);
            markRendererOwned(errDiv, 'error-node');
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

export type ThemeRefreshOutcome = 'committed' | 'stale' | 'failed';

const themeRefreshErrorNodes = new WeakMap<HTMLElement, HTMLElement>();

function clearThemeRefreshFailureNotice(host: HTMLElement): void {
    const tracked = themeRefreshErrorNodes.get(host);
    const notices = new Set<HTMLElement>();
    if (tracked) notices.add(tracked);
    host.querySelectorAll<HTMLElement>('.diagram-theme-error').forEach(el => notices.add(el));
    for (const notice of notices) {
        const parent = notice.parentElement;
        if (parent && parent !== host && parent.classList.contains('error-feedback-region')) {
            parent.remove();
        } else {
            notice.remove();
        }
    }
    themeRefreshErrorNodes.delete(host);
}

function attachThemeRefreshFailureNotice(host: HTMLElement, kind: 'mermaid' | 'vega'): void {
    const cls = kind === 'mermaid' ? 'mermaid-error' : 'vega-error';
    const tracked = themeRefreshErrorNodes.get(host);
    let notice = (tracked && host.contains(tracked)) ? tracked : host.querySelector<HTMLElement>('.diagram-theme-error');
    if (!notice) {
        notice = document.createElement('div');
        notice.className = `${cls} diagram-theme-error`;
        notice.setAttribute('role', 'status');
        copySourceRange(host, notice);
        markRendererOwned(notice, 'error-node');
        host.appendChild(notice);
    }
    themeRefreshErrorNodes.set(host, notice);
    notice.textContent = rendererLabels().diagramThemeRefreshError;
}

/**
 * Re-renders already-mounted Mermaid and Vega diagrams when switching themes via the fast path.
 * Stages ALL rendered SVGs off-DOM and publishes them atomically ONLY if every diagram in the
 * batch succeeds and this theme revision is still current; on any failure, keeps the entire
 * previous batch intact, marks the failure visibly (blocking export), and returns `'failed'` (W5-03).
 */
export async function refreshThemeDependentDiagrams(
    outputDiv: HTMLElement,
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    onDiagramMounted?: (el: Element) => void,
    options?: { protectSelection?: boolean; signal?: AbortSignal; vegaTimeoutMs?: number }
): Promise<ThemeRefreshOutcome> {
    const mermaidTheme: 'dark' | 'default' = theme === 'dark' ? 'dark' : 'default';
    const signal = options?.signal;
    const protectSelection = options?.protectSelection === true;
    const vegaTimeoutMs = options?.vegaTimeoutMs ?? defaultVegaTimeoutMs;
    const stillActive = () => isCurrent() && !signal?.aborted;
    // Also check a focused diagram host moved out of `#markdown-preview` into the real focus dialog.
    const scopeRoots: Element[] = [outputDiv];
    const focusDialog = document.querySelector('body > section#diagram-focus[role="dialog"]');
    if (focusDialog) scopeRoots.push(focusDialog);

    const stagedMermaid: Array<{ div: HTMLElement; sanitized: string }> = [];
    const stagedVega: Array<{ div: HTMLElement; sanitized: string }> = [];
    const failedTargets: Array<{ div: HTMLElement; kind: 'mermaid' | 'vega' }> = [];

    const mermaidDivs = queryRoots(scopeRoots, '.mermaid')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !div.querySelector('.mermaid-error:not(.diagram-theme-error)') && !!originalDiagramSource(div));
    if (mermaidDivs.length > 0) {
        try {
            if (!mermaidInstance) {
                const mermaidModule = await import('mermaid');
                if (!stillActive()) return 'stale';
                mermaidInstance = mermaidModule.default;
            }
            if (mermaidCurrentTheme !== mermaidTheme) {
                mermaidInstance.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true });
                mermaidCurrentTheme = mermaidTheme;
            }
            // Retry KaTeX CSS if any Mermaid diagram in this batch needs `$$` math labels (W11-05).
            let katexCssFailed = false;
            const needsKatex = mermaidDivs.some(div => (originalDiagramSource(div)?.source || '').includes('$$'));
            if (needsKatex) {
                try {
                    await import('katex/dist/katex.min.css');
                    if (!stillActive()) return 'stale';
                } catch {
                    logToSwift('JS Error loading katex stylesheet for mermaid');
                    if (!stillActive()) return 'stale';
                    katexCssFailed = true;
                }
            }
            for (const div of mermaidDivs) {
                if (!stillActive() || !div.isConnected) return 'stale';
                const code = originalDiagramSource(div)?.source || '';
                if (!code) continue;
                if (katexCssFailed && code.includes('$$')) {
                    failedTargets.push({ div, kind: 'mermaid' });
                    break;
                }
                const processedCode = preprocessMermaidNewlines(preprocessMermaidGanttTaskColons(code));
                // Use a fresh unique render ID so Mermaid never removes the live SVG before parsing succeeds.
                const freshRenderId = `mermaid-theme-${++mermaidRenderCounter}`;
                try {
                    const { svg } = await mermaidInstance.render(freshRenderId, processedCode);
                    if (!stillActive() || !div.isConnected) return 'stale';
                    const sanitized = sanitizeDiagramHTML(svg);
                    const verifyTemplate = document.createElement('template');
                    verifyTemplate.innerHTML = sanitized;
                    if (!verifyTemplate.content.querySelector('svg')) {
                        throw new Error('Mermaid returned no SVG');
                    }
                    stagedMermaid.push({ div, sanitized });
                } catch {
                    if (!stillActive()) return 'stale';
                    logToSwift('[Mermaid] Theme refresh failed; preserving previous batch');
                    failedTargets.push({ div, kind: 'mermaid' });
                    break;
                }
            }
        } catch {
            if (!stillActive()) return 'stale';
            logToSwift('[Mermaid] Theme refresh module unavailable; preserving previous batch');
            failedTargets.push({ div: mermaidDivs[0], kind: 'mermaid' });
        }
    }

    const vegaDivs = queryRoots(scopeRoots, '.vega-diagram')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !!originalDiagramSource(div));
    if (failedTargets.length === 0 && vegaDivs.length > 0) {
        try {
            const vegaModule = await import('vega');
            if (!stillActive()) return 'stale';
            const needsVL = vegaDivs.some(d => (originalDiagramSource(d)?.language ?? d.getAttribute('data-vega-kind')) === 'vega-lite');
            const vegaLiteModule = needsVL ? await import('vega-lite') : null;
            if (!stillActive()) return 'stale';
            const isDark = theme === 'dark';
            for (const div of vegaDivs) {
                if (!stillActive() || !div.isConnected) return 'stale';
                const stored = originalDiagramSource(div);
                const src = stored?.source || '';
                if (!src) continue;
                const isVL = (stored?.language ?? div.getAttribute('data-vega-kind')) === 'vega-lite';
                try {
                    const rawSpec = JSON.parse(src);
                    const authorBg = analyzeVegaAuthorBackground(rawSpec);
                    const compiledInput = isVL ? prepareVegaLiteSpecForTheme(rawSpec, isDark, authorBg) : rawSpec;
                    const vegaSpec = isVL && vegaLiteModule ? vegaLiteModule.compile(compiledInput as never).spec : rawSpec;
                    applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
                    const runtime = vegaModule.parse(vegaSpec);
                    const svgStr = await renderMonitoredVegaSVG(vegaModule, runtime, signal, vegaTimeoutMs);
                    if (!stillActive() || !div.isConnected) return 'stale';
                    const sanitized = sanitizeDiagramHTML(svgStr);
                    const verifyTemplate = document.createElement('template');
                    verifyTemplate.innerHTML = sanitized;
                    if (!verifyTemplate.content.querySelector('svg')) {
                        throw new Error('Vega returned no SVG');
                    }
                    stagedVega.push({ div, sanitized });
                } catch (err) {
                    if (err instanceof VegaAbortedError || !stillActive()) return 'stale';
                    logToSwift('[Vega] Theme refresh failed; preserving previous batch');
                    failedTargets.push({ div, kind: 'vega' });
                    break;
                }
            }
        } catch {
            if (!stillActive()) return 'stale';
            logToSwift('[Vega] Theme refresh module unavailable; preserving previous batch');
            failedTargets.push({ div: vegaDivs[0], kind: 'vega' });
        }
    }

    if (!stillActive()) return 'stale';

    if (failedTargets.length > 0) {
        for (const { div, kind } of failedTargets) {
            if (div.isConnected) attachThemeRefreshFailureNotice(div, kind);
        }
        return 'failed';
    }

    // Protect live Quick Look selections and pending copy receipts before replacing diagram subtrees (W11-08).
    if (protectSelection && (stagedMermaid.length > 0 || stagedVega.length > 0)) {
        if (!await waitForSafeCommit(outputDiv, stillActive)) return 'stale';
        const activeFocusDialog = document.querySelector<HTMLElement>('body > section#diagram-focus[role="dialog"]');
        if (activeFocusDialog && !await waitForSafeCommit(activeFocusDialog, stillActive)) return 'stale';
        if (!stillActive()) return 'stale';
    }

    // Publish all staged Mermaid and Vega SVGs synchronously in one atomic commit.
    for (const { div, sanitized } of stagedMermaid) {
        if (!div.isConnected) continue;
        clearThemeRefreshFailureNotice(div);
        // Clear any initial host-level module-load failure & ownership on verified retry (W11-05).
        div.classList.remove('mermaid-error', 'module-load-error');
        unmarkRendererOwned(div, 'error-node');
        const viewport = div.querySelector<HTMLElement>('.mermaid-viewport');
        if (viewport) {
            viewport.innerHTML = sanitized;
            viewport.querySelectorAll('.katex-error').forEach(el => markRendererOwned(el, 'error-node'));
            const newSvg = viewport.querySelector('svg');
            if (newSvg) rebindMermaidSVG(div, newSvg);
        } else {
            div.innerHTML = sanitized;
            div.querySelectorAll('.katex-error').forEach(el => markRendererOwned(el, 'error-node'));
            ensureMermaidLayoutHost(outputDiv, div);
        }
        onDiagramMounted?.(div);
    }
    for (const { div, sanitized } of stagedVega) {
        if (!div.isConnected) continue;
        clearThemeRefreshFailureNotice(div);
        div.innerHTML = sanitized;
        onDiagramMounted?.(div);
    }
    return 'committed';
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
        const rawSrc = block.textContent || '';
        const src = rawSrc.trim();
        const lang = block.classList.contains('language-graphviz') ? 'graphviz' : 'dot';
        if (!src) {
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, isCurrent)) return;
            if (!isCurrent() || !pre.isConnected) continue;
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
            rememberDiagramSource(wrapper, lang, rawSrc);
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            if (!wrapper.querySelector('svg')) {
                const errDiv = document.createElement('div');
                errDiv.className = 'graphviz-error';
                errDiv.textContent = `${rendererLabels().graphvizError}: ${rendererLabels().emptyGraphvizSource}`;
                copySourceRange(pre, errDiv);
                markRendererOwned(errDiv, 'error-node');
                pre.insertAdjacentElement('afterend', errDiv);
                continue;
            }
            copySourceRange(pre, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (!isCurrent()) return;
            if (protectSelection && outputDiv && !await waitForSafeCommit(outputDiv, isCurrent)) return;
            if (!isCurrent() || !pre.isConnected) continue;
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
    onDiagramMounted?: (el: Element) => void,
    options?: { signal?: AbortSignal }
): Promise<void> {
    const typstPlaceholders = queryRoots(roots, '.typst-placeholder');
    if (typstPlaceholders.length === 0) return;

    try {
        const { renderTypstBlock } = await import('./typst-renderer');
        if (!isCurrent()) return;
        for (const placeholder of typstPlaceholders) {
            if (!isCurrent()) return;
            const source = placeholder.getAttribute('data-typst-source') || '';
            const lang = placeholder.getAttribute('data-typst-lang') || 'typst';
            try {
                const rendered = await renderTypstBlock(source, context, outputDiv, isCurrent, options?.signal);
                if (!isCurrent()) return;
                const block = document.createElement('div');
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent()) return;
                block.innerHTML = rendered;
                block.querySelectorAll('.typst-error').forEach(el => markRendererOwned(el, 'error-node'));
                rememberDiagramSource(block, lang, source);
                const fence = placeholder.closest('pre');
                if (fence) {
                    copySourceRange(fence, block);
                    fence.replaceWith(block);
                } else {
                    copySourceRange(placeholder, block);
                    placeholder.replaceWith(block);
                }
                onDiagramMounted?.(block);
            } catch {
                if (!isCurrent()) return;
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent() || !placeholder.isConnected) return;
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
        if (!isCurrent()) return;
        if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
        if (isCurrent()) {
            const labels = rendererLabels();
            const remaining = new Set<Element>([
                ...typstPlaceholders,
                ...Array.from(outputDiv.querySelectorAll('.typst-placeholder')),
            ]);
            remaining.forEach(block => {
                if (!block.isConnected) return;
                const source = block.getAttribute('data-typst-source') || '';
                const errWrap = document.createElement('div');
                errWrap.className = 'typst-math-block typst-error module-load-error';
                errWrap.innerHTML = `<div class="typst-error-title">${escapeHtml(labels.typstModuleUnavailable)}</div>` +
                    `<details class="typst-error-details"><summary>${escapeHtml(labels.showSourceCode)}</summary>` +
                    `<pre class="typst-error-source">${escapeHtml(source)}</pre></details>`;
                const fence = block.closest('pre');
                copySourceRange(fence ?? block, errWrap);
                markRendererOwned(errWrap, 'error-node');
                if (fence && fence.isConnected) {
                    fence.replaceWith(errWrap);
                } else {
                    block.replaceWith(errWrap);
                }
            });
        }
    }
}
