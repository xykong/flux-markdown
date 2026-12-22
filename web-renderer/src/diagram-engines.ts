import { queryRoots, waitForSafeCommit } from './follow-file';
import { escapeHtml } from './frontmatter';
import { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';
import { rendererLabels } from './renderer-strings';
import { sanitizeDiagramHTML } from './safe-html';
import { markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { originalDiagramSource, rememberDiagramSource } from './diagram-source-store';
import { ensureMermaidLayoutHost, rebindMermaidSVG, relayoutMermaidRoot } from './mermaid-layout';

let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;
let mermaidRenderCounter = 0;
let graphvizRenderCounter = 0;
let graphvizInstance: { dot: (src: string) => string } | null = null;
let defaultVegaTimeoutMs = 15000;
const MERMAID_MAX_TEXT_SIZE = 50000;
const MERMAID_TEXT_LIMIT_SENTINEL = 'Maximum text size in diagram exceeded';

export function setVegaRenderTimeoutForTesting(ms: number): void {
    defaultVegaTimeoutMs = ms;
}

/** Test seam exposing the exact Vega/Vega-Lite dark-mode backdrop & foreground policy (W14-15). */
export function prepareAndApplyVegaThemeForTesting(
    rawSpec: unknown,
    isVegaLite: boolean,
    isDark: boolean,
    compileVL?: (spec: unknown) => { spec: Record<string, unknown> }
): Record<string, unknown> {
    const authorBg = analyzeVegaAuthorBackground(rawSpec, isDark);
    const compiledInput = isVegaLite ? prepareVegaLiteSpecForTheme(rawSpec, isDark, authorBg) : rawSpec;
    const vegaSpec = isVegaLite && compileVL
        ? compileVL(compiledInput).spec
        : { ...(compiledInput as Record<string, unknown>) };
    applyVegaThemeConfig(vegaSpec, isDark, authorBg);
    return vegaSpec;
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
    /** Whether unspecified foreground colors should use light-on-dark defaults for this backdrop (W14-15). */
    needsDarkForegroundDefaults: boolean;
}

interface ParsedRGBA {
    r: number; // 0..255
    g: number; // 0..255
    b: number; // 0..255
    a: number; // 0..1
}

const NAMED_CSS_RGB: Record<string, [number, number, number]> = {
    black: [0, 0, 0],
    white: [255, 255, 255],
    gray: [128, 128, 128],
    grey: [128, 128, 128],
    dimgray: [105, 105, 105],
    dimgrey: [105, 105, 105],
    darkgray: [169, 169, 169],
    darkgrey: [169, 169, 169],
    lightgray: [211, 211, 211],
    lightgrey: [211, 211, 211],
    silver: [192, 192, 192],
    gainsboro: [220, 220, 220],
    whitesmoke: [245, 245, 245],
    snow: [255, 250, 250],
    ivory: [255, 255, 240],
    beige: [245, 245, 220],
    navy: [0, 0, 128],
    midnightblue: [25, 25, 112],
    darkblue: [0, 0, 139],
    darkslategray: [47, 79, 79],
    darkslategrey: [47, 79, 79],
    slategray: [112, 128, 144],
    slategrey: [112, 128, 144],
    charcoal: [54, 69, 79],
    maroon: [128, 0, 0],
    darkred: [139, 0, 0],
    darkgreen: [0, 100, 0],
    indigo: [75, 0, 130],
    purple: [128, 0, 128],
    red: [255, 0, 0],
    green: [0, 128, 0],
    blue: [0, 0, 255],
    yellow: [255, 255, 0],
    cyan: [0, 255, 255],
    magenta: [255, 0, 255],
    orange: [255, 165, 0],
    teal: [0, 128, 128],
};

function parseCSSAlpha(raw: string): number | null {
    const trimmed = raw.trim();
    if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?%?$/i.test(trimmed)) return null;
    const isPct = trimmed.endsWith('%');
    const numeric = Number(isPct ? trimmed.slice(0, -1) : trimmed);
    if (!Number.isFinite(numeric)) return null;
    const val = isPct ? numeric / 100 : numeric;
    return Math.max(0, Math.min(1, val));
}

function parseCSSChannel(raw: string, maxVal: number): number | null {
    const trimmed = raw.trim();
    if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?%?$/i.test(trimmed)) return null;
    const isPct = trimmed.endsWith('%');
    const numeric = Number(isPct ? trimmed.slice(0, -1) : trimmed);
    if (!Number.isFinite(numeric)) return null;
    const scaled = isPct ? (numeric / 100) * maxVal : numeric;
    return Math.max(0, Math.min(maxVal, scaled));
}

function hslToRgb(hDeg: number, sPct: number, lPct: number): [number, number, number] {
    const h = (((hDeg % 360) + 360) % 360) / 360;
    const s = Math.max(0, Math.min(100, sPct)) / 100;
    const l = Math.max(0, Math.min(100, lPct)) / 100;
    if (s === 0) {
        const v = Math.round(l * 255);
        return [v, v, v];
    }
    const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
    const p = 2 * l - q;
    const hue2rgb = (t: number) => {
        let u = t;
        if (u < 0) u += 1;
        if (u > 1) u -= 1;
        if (u < 1 / 6) return p + (q - p) * 6 * u;
        if (u < 1 / 2) return q;
        if (u < 2 / 3) return p + (q - p) * (2 / 3 - u) * 6;
        return p;
    };
    return [
        Math.round(hue2rgb(h + 1 / 3) * 255),
        Math.round(hue2rgb(h) * 255),
        Math.round(hue2rgb(h - 1 / 3) * 255),
    ];
}

function parseCSSColor(value: unknown): ParsedRGBA | null {
    if (value === null) return { r: 0, g: 0, b: 0, a: 0 };
    if (typeof value !== 'string') return null;
    const v = value.trim().toLowerCase();
    if (!v || v === 'transparent' || v === 'none') return { r: 0, g: 0, b: 0, a: 0 };
    if (NAMED_CSS_RGB[v]) {
        const [r, g, b] = NAMED_CSS_RGB[v];
        return { r, g, b, a: 1 };
    }
    const hex3 = /^#([0-9a-f])([0-9a-f])([0-9a-f])([0-9a-f])?$/.exec(v);
    if (hex3) {
        const r = parseInt(hex3[1] + hex3[1], 16);
        const g = parseInt(hex3[2] + hex3[2], 16);
        const b = parseInt(hex3[3] + hex3[3], 16);
        const a = hex3[4] ? parseInt(hex3[4] + hex3[4], 16) / 255 : 1;
        return { r, g, b, a };
    }
    const hex6 = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})?$/.exec(v);
    if (hex6) {
        const r = parseInt(hex6[1], 16);
        const g = parseInt(hex6[2], 16);
        const b = parseInt(hex6[3], 16);
        const a = hex6[4] ? parseInt(hex6[4], 16) / 255 : 1;
        return { r, g, b, a };
    }
    const fnMatch = /^(rgba?|hsla?|hwb|(?:ok)?(?:lab|lch)|color)\(([^()]+)\)$/.exec(v);
    if (!fnMatch) return null;
    const fn = fnMatch[1];
    const args = fnMatch[2].trim();
    const slashIdx = args.indexOf('/');
    let alpha = 1;
    let colorPart = args;
    if (slashIdx >= 0) {
        if (args.indexOf('/', slashIdx + 1) >= 0) return null;
        const parsedA = parseCSSAlpha(args.slice(slashIdx + 1));
        if (parsedA === null) return null;
        alpha = parsedA;
        colorPart = args.slice(0, slashIdx).trim();
    }
    if (fn === 'rgb' || fn === 'rgba') {
        const parts = colorPart.includes(',') ? colorPart.split(',') : colorPart.split(/\s+/);
        if (parts.length !== 3 && !(slashIdx < 0 && parts.length === 4)) return null;
        const r = parseCSSChannel(parts[0], 255);
        const g = parseCSSChannel(parts[1], 255);
        const b = parseCSSChannel(parts[2], 255);
        if (r === null || g === null || b === null) return null;
        if (parts.length === 4) {
            const parsedA = parseCSSAlpha(parts[3]);
            if (parsedA === null) return null;
            alpha = parsedA;
        }
        return { r, g, b, a: alpha };
    }
    if (fn === 'hsl' || fn === 'hsla') {
        const parts = colorPart.includes(',') ? colorPart.split(',') : colorPart.split(/\s+/);
        if (parts.length !== 3 && !(slashIdx < 0 && parts.length === 4)) return null;
        const hRaw = parts[0].trim();
        const hMatch = /^([+-]?(?:\d+\.?\d*|\.\d+))(deg|rad|grad|turn)?$/i.exec(hRaw);
        if (!hMatch) return null;
        let hDeg = Number(hMatch[1]);
        const unit = (hMatch[2] || 'deg').toLowerCase();
        if (unit === 'rad') hDeg = (hDeg * 180) / Math.PI;
        else if (unit === 'grad') hDeg = hDeg * 0.9;
        else if (unit === 'turn') hDeg = hDeg * 360;
        const s = parseCSSChannel(parts[1], 100);
        const l = parseCSSChannel(parts[2], 100);
        if (s === null || l === null) return null;
        if (parts.length === 4) {
            const parsedA = parseCSSAlpha(parts[3]);
            if (parsedA === null) return null;
            alpha = parsedA;
        }
        const [r, g, b] = hslToRgb(hDeg, s, l);
        return { r, g, b, a: alpha };
    }
    // For modern color spaces (oklch/lab/hwb/color) with zero alpha, treat as transparent.
    if (alpha <= 0) return { r: 0, g: 0, b: 0, a: 0 };
    return null;
}

function relativeLuminance(r: number, g: number, b: number): number {
    const lin = (c: number) => {
        const s = Math.max(0, Math.min(255, c)) / 255;
        return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    };
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
}

/**
 * Evaluates effective backdrop brightness after alpha compositing over the dark/light reading
 * surface so nearly-transparent backgrounds (`rgba(255,255,255,0.02)`) and explicit dark surfaces
 * (`#000`, `black`) still receive readable light defaults for unspecified foreground colors (W14-15).
 */
function analyzeVegaAuthorBackground(rawSpec: unknown, isDark: boolean): VegaBackgroundPolicy {
    if (typeof rawSpec !== 'object' || rawSpec === null) {
        return { specified: false, needsDarkForegroundDefaults: isDark };
    }
    const obj = rawSpec as Record<string, unknown>;
    let declared: unknown = undefined;
    let hasDeclared = false;
    if (obj.background !== undefined) {
        declared = obj.background;
        hasDeclared = true;
    } else if (typeof obj.config === 'object' && obj.config !== null && (obj.config as Record<string, unknown>).background !== undefined) {
        declared = (obj.config as Record<string, unknown>).background;
        hasDeclared = true;
    }
    if (!hasDeclared) {
        return { specified: false, needsDarkForegroundDefaults: isDark };
    }
    const parsed = parseCSSColor(declared);
    if (!parsed) {
        // Unrecognized color format (e.g. CSS variable or custom color space): keep author colors conservatively.
        return { specified: true, needsDarkForegroundDefaults: false };
    }
    const baseR = isDark ? 13 : 255;
    const baseG = isDark ? 17 : 255;
    const baseB = isDark ? 23 : 255;
    const compR = parsed.a * parsed.r + (1 - parsed.a) * baseR;
    const compG = parsed.a * parsed.g + (1 - parsed.a) * baseG;
    const compB = parsed.a * parsed.b + (1 - parsed.a) * baseB;
    const lum = relativeLuminance(compR, compG, compB);
    return { specified: true, needsDarkForegroundDefaults: lum < 0.25 };
}

/**
 * Prepares a Vega-Lite spec BEFORE compilation so Vega-Lite's compiler does not bake
 * default `"black"` into `marks[i].encode.update.fill.value` for text marks on a dark effective surface (W5-01, W8-14, W14-15),
 * while preserving explicit author `mark`, `encoding`, `config.text`, `config.style.text`, and `background`.
 */
function prepareVegaLiteSpecForTheme(
    rawSpec: unknown,
    isDark: boolean,
    authorBg: VegaBackgroundPolicy
): unknown {
    if (!authorBg.needsDarkForegroundDefaults || typeof rawSpec !== 'object' || rawSpec === null) {
        return rawSpec;
    }
    void isDark;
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
    const bgPolicy: VegaBackgroundPolicy = authorBg ?? analyzeVegaAuthorBackground(vegaSpec, isDark);
    if (!bgPolicy.specified) {
        const bg = isDark ? '#0d1117' : '#ffffff';
        config.background = bg;
        // Replace compiler-generated top-level default background (e.g. Vega-Lite's `"white"`).
        if (vegaSpec.background !== undefined) {
            vegaSpec.background = bg;
        }
    }
    if (bgPolicy.needsDarkForegroundDefaults) {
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

/**
 * Detects Mermaid's synthetic maxTextSize fallback SVG (`graph TB;a[Maximum text size in diagram exceeded];style a fill:#faa`)
 * without falsely flagging user-authored diagrams that intentionally contain that text (W14-01).
 */
function isMermaidTextLimitFallbackSVG(root: ParentNode, processedCode: string): boolean {
    if (processedCode.includes(MERMAID_TEXT_LIMIT_SENTINEL)) return false;
    const svg = root.querySelector('svg');
    if (!svg) return false;
    const nodes = svg.querySelectorAll('.node');
    if (nodes.length !== 1) return false;
    if (svg.querySelector('.edgePath, .flowchart-link')) return false;
    const soleNode = nodes[0];
    const nodeId = soleNode.getAttribute('id') || '';
    if (!/^flowchart-a-\d+$/.test(nodeId)) return false;
    const nodeText = (soleNode.textContent || '').replace(/\s+/g, ' ').trim();
    if (nodeText !== MERMAID_TEXT_LIMIT_SENTINEL) return false;
    const html = svg.innerHTML.toLowerCase();
    return html.includes('#faa') || html.includes('rgb(255, 170, 170)') || html.includes('rgb(255,170,170)');
}

/**
 * Namespaces every `id` inside a mounted Graphviz SVG and rewrites local SVG references atomically
 * so Graphviz node IDs (e.g. `node1`) never collide with document heading IDs (`#node1`) (W14-04).
 */
function namespaceGraphvizSVGIds(svg: SVGSVGElement): void {
    const elementsWithId = Array.from(svg.querySelectorAll('[id]'));
    if (elementsWithId.length === 0 && !svg.hasAttribute('id')) return;
    const prefix = `flux-gv-${++graphvizRenderCounter}-`;
    const idMap = new Map<string, string>();
    const allNodes: Element[] = svg.hasAttribute('id') ? [svg, ...elementsWithId] : elementsWithId;
    for (const el of allNodes) {
        const oldId = el.getAttribute('id');
        if (!oldId) continue;
        const newId = `${prefix}${oldId}`;
        idMap.set(oldId, newId);
        el.setAttribute('id', newId);
    }
    if (idMap.size === 0) return;
    const rewriteUrlRefs = (val: string): string =>
        val.replace(/url\(\s*(['"]?)#([^)'"]+)\1\s*\)/g, (match, quote: string, refId: string) => {
            const mapped = idMap.get(refId);
            return mapped ? `url(${quote}#${mapped}${quote})` : match;
        });
    const rewriteIdList = (val: string): string =>
        val.split(/\s+/).map(tok => idMap.get(tok) ?? tok).join(' ');
    const XLINK_NS = 'http://www.w3.org/1999/xlink';
    const allDescendants: Element[] = [svg, ...Array.from(svg.querySelectorAll('*'))];
    for (const el of allDescendants) {
        for (const attr of Array.from(el.attributes)) {
            const name = attr.name;
            const val = attr.value;
            if (!val) continue;
            if (name === 'href' || name === 'xlink:href') {
                if (val.startsWith('#')) {
                    const mapped = idMap.get(val.slice(1));
                    if (mapped) {
                        if (attr.namespaceURI === XLINK_NS) {
                            el.setAttributeNS(XLINK_NS, 'xlink:href', `#${mapped}`);
                        } else {
                            el.setAttribute(name, `#${mapped}`);
                        }
                    }
                }
            } else if (name === 'aria-labelledby' || name === 'aria-describedby') {
                const updated = rewriteIdList(val);
                if (updated !== val) el.setAttribute(name, updated);
            } else if (val.includes('url(')) {
                const updated = rewriteUrlRefs(val);
                if (updated !== val) el.setAttribute(name, updated);
            }
        }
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
            mermaid.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true, maxTextSize: MERMAID_MAX_TEXT_SIZE });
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
                const sanitized = sanitizeDiagramHTML(svg);
                const verifyTemplate = document.createElement('template');
                verifyTemplate.innerHTML = sanitized;
                if (!verifyTemplate.content.querySelector('svg')) {
                    throw new Error('Mermaid returned no SVG');
                }
                if (isMermaidTextLimitFallbackSVG(verifyTemplate.content, processedCode)) {
                    if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                    if (!isCurrent() || !div.isConnected) return;
                    logToSwift('JS Mermaid text size limit exceeded');
                    const lbl = rendererLabels();
                    div.innerHTML = `<div class="mermaid-error mermaid-size-limit-error">
                        <div class="mermaid-error-title">${lbl.mermaidSizeLimitError}</div>
                        <p class="mermaid-error-guidance">${escapeHtml(lbl.mermaidSizeLimitGuidance)}</p>
                        <details class="mermaid-error-details"><summary>${lbl.showSourceCode}</summary>
                        <pre class="mermaid-error-source">${escapeHtml(code)}</pre></details>
                    </div>`;
                    const errNode = div.querySelector('.mermaid-error');
                    if (errNode) {
                        copySourceRange(div, errNode);
                        markRendererOwned(errNode, 'error-node');
                    }
                    continue;
                }
                if (protectSelection && !await waitForSafeCommit(outputDiv, isCurrent)) return;
                if (!isCurrent()) return;
                div.innerHTML = sanitized;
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
                if (errNode) {
                    copySourceRange(div, errNode);
                    markRendererOwned(errNode, 'error-node');
                }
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
            const isDark = theme === 'dark';
            const authorBg = analyzeVegaAuthorBackground(rawSpec, isDark);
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
                mermaidInstance.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true, maxTextSize: MERMAID_MAX_TEXT_SIZE });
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
                    if (isMermaidTextLimitFallbackSVG(verifyTemplate.content, processedCode)) {
                        throw new Error(MERMAID_TEXT_LIMIT_SENTINEL);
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
                    const authorBg = analyzeVegaAuthorBackground(rawSpec, isDark);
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
            if (newSvg) rebindMermaidSVG(div, newSvg, { deferLayout: true });
        } else {
            div.innerHTML = sanitized;
            div.querySelectorAll('.katex-error').forEach(el => markRendererOwned(el, 'error-node'));
            ensureMermaidLayoutHost(outputDiv, div, { deferLayout: true });
        }
        onDiagramMounted?.(div);
    }
    if (stagedMermaid.length > 0) {
        relayoutMermaidRoot(outputDiv);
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
            const gvSvg = wrapper.querySelector('svg');
            if (!gvSvg) {
                const errDiv = document.createElement('div');
                errDiv.className = 'graphviz-error';
                errDiv.textContent = `${rendererLabels().graphvizError}: ${rendererLabels().emptyGraphvizSource}`;
                copySourceRange(pre, errDiv);
                markRendererOwned(errDiv, 'error-node');
                pre.insertAdjacentElement('afterend', errDiv);
                continue;
            }
            namespaceGraphvizSVGIds(gvSvg);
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
