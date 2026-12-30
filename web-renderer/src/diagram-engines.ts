import {
    createDefaultGraphvizWorkerWithResult,
    type GraphvizWorkerCreateResult,
    type GraphvizWorkerLike,
} from './graphviz-worker-factory';
import { queryRoots, waitForSafeTargetsCommit } from './follow-file';
import { escapeHtml } from './frontmatter';
import { preloadBundledWebFonts } from './html-export';
import { preprocessMermaidGanttTaskColons, preprocessMermaidNewlines } from './mermaid-preprocess';
import { rendererLabels } from './renderer-strings';
import {
    SVG_ARIA_IDREF_ATTRS,
    decodeLocalSVGFragmentId,
    rewriteSvgStylesheetIds,
    sanitizeDiagramHTML,
} from './safe-html';
import { isRendererOwned, markRendererOwned, unmarkRendererOwned } from './renderer-owned';
import { originalDiagramSource, rememberDiagramSource } from './diagram-source-store';
import { soleCodeChild } from './block-copy';
import { ensureMermaidLayoutHost, rebindMermaidSVG, relayoutMermaidRoot, syncMermaidExportAvailability } from './mermaid-layout';
import { captureContainerSelectionRestore, captureRootSelectionRestore } from './selection-preserve';
import { isAuthorHiddenElement } from './authored-visibility';
import { parseSVGLengthPx } from './svg-image-layout';

let mermaidInstance: typeof import('mermaid')['default'] | null = null;
let mermaidCurrentTheme: string | null = null;
let mermaidRenderCounter = 0;
let graphvizRenderCounter = 0;
let typstSvgIdCounter = 0;
let vegaRenderCounter = 0;
type GraphvizDotOptions = { images?: Array<{ path: string; width: string; height: string }> };
let defaultVegaTimeoutMs = 15000;
let defaultMermaidTimeoutMs = 15000;
let defaultTypstTimeoutMs = 15000;
let mermaidKatexLoaderForTesting: (() => Promise<unknown>) | null = null;
let mermaidFontPreloaderForTesting: ((timeoutMs?: number) => Promise<boolean>) | null = null;
let typstRendererLoaderForTesting: (() => Promise<typeof import('./typst-renderer')>) | null = null;
const MERMAID_MAX_TEXT_SIZE = 50000;
const MERMAID_TEXT_LIMIT_SENTINEL = 'Maximum text size in diagram exceeded';

export function setVegaRenderTimeoutForTesting(ms: number): void {
    defaultVegaTimeoutMs = ms;
}

/** Test-only override for Mermaid render timeout so regression tests don't wait 15s (R54 W-01). */
export function setMermaidRenderTimeoutForTesting(ms: number): void {
    defaultMermaidTimeoutMs = Math.max(1, ms);
}

/** Test-only override for Typst stage timeout so regression tests don't wait 15s (R56 F-01). */
export function setTypstStageTimeoutForTesting(ms: number | null): void {
    defaultTypstTimeoutMs = (ms !== null && Number.isFinite(ms) && ms > 0) ? ms : 15000;
}

export function setMermaidKatexLoaderForTesting(loader: (() => Promise<unknown>) | null): void {
    mermaidKatexLoaderForTesting = loader;
}

export function setMermaidFontPreloaderForTesting(
    preloader: ((timeoutMs?: number) => Promise<boolean>) | null
): void {
    mermaidFontPreloaderForTesting = preloader;
}

export function setTypstRendererLoaderForTesting(
    loader: (() => Promise<typeof import('./typst-renderer')>) | null
): void {
    typstRendererLoaderForTesting = loader;
}

class MermaidCancelledError extends Error {
    constructor() {
        super('Mermaid render cancelled');
        this.name = 'MermaidCancelledError';
    }
}

class MermaidTimeoutError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'MermaidTimeoutError';
    }
}

function isMermaidSyntaxFailureMessage(message: string): boolean {
    return /parse\s*error|syntax\s*error|lexical\s*error|unexpected\s+token|no\s+diagram\s+type|unknown\s+diagram|expecting\s+'/i.test(message);
}

/**
 * R59 W-F05: Excludes time spent paused waiting for a Quick Look text selection/copy to end
 * from a diagram engine's shared render budget while keeping one cumulative engine work limit.
 */
async function waitForSafeTargetsCommitExcludingBudget(
    getTargets: () => HTMLElement[],
    isStillActive: () => boolean,
    extendDeadline: (pausedMs: number) => void
): Promise<boolean> {
    const waitStarted = Date.now();
    const ok = await waitForSafeTargetsCommit(getTargets, isStillActive);
    const pausedMs = Date.now() - waitStarted;
    if (pausedMs > 0) extendDeadline(pausedMs);
    return ok;
}

function raceWithMermaidDeadline<T>(
    operation: () => Promise<T>,
    isStillActive: () => boolean,
    signal?: AbortSignal,
    timeoutMs: number = defaultMermaidTimeoutMs
): Promise<T> {
    if (!isStillActive() || signal?.aborted) {
        return Promise.reject(new MermaidCancelledError());
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return Promise.reject(new MermaidTimeoutError('Mermaid render timed out'));
    }
    let opPromise: Promise<T>;
    try {
        opPromise = Promise.resolve(operation());
    } catch (syncErr) {
        return Promise.reject(syncErr);
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    let livenessPoll: ReturnType<typeof setInterval> | undefined;
    let onAbort: (() => void) | undefined;
    const cleanup = () => {
        if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
        }
        if (livenessPoll !== undefined) {
            clearInterval(livenessPoll);
            livenessPoll = undefined;
        }
        if (onAbort) {
            signal?.removeEventListener('abort', onAbort);
            onAbort = undefined;
        }
    };
    const guardPromise = new Promise<never>((_, reject) => {
        let settled = false;
        const fail = (err: Error) => {
            if (settled) return;
            settled = true;
            cleanup();
            void opPromise.catch(() => {});
            reject(err);
        };
        onAbort = () => fail(new MermaidCancelledError());
        if (signal) {
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(() => {
            fail(new MermaidTimeoutError(`Mermaid render timed out after ${Math.round(timeoutMs)}ms`));
        }, timeoutMs);
        livenessPoll = setInterval(() => {
            if (!settled && (!isStillActive() || signal?.aborted)) {
                fail(new MermaidCancelledError());
            }
        }, 25);
    });
    const raced = Promise.race([opPromise, guardPromise]);
    raced.then(cleanup, cleanup);
    return raced;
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

class VegaTimeoutError extends Error {
    constructor(message = 'Vega rendering timed out') {
        super(message);
        this.name = 'VegaTimeoutError';
    }
}

class GraphvizTimeoutError extends Error {
    constructor(message = 'Graphviz layout timed out') {
        super(message);
        this.name = 'GraphvizTimeoutError';
    }
}

interface VegaBackgroundPolicy {
    /** Whether the author explicitly declared `background` (preserve it, do not paint over it). */
    specified: boolean;
    /** Whether unspecified foreground colors should use light-on-dark defaults for this backdrop (W14-15). */
    needsDarkForegroundDefaults: boolean;
    /** Whether a dark transparent/translucent chart relies on the dark reading surface and needs a dark print backdrop (W22-17). */
    needsDarkPrintBackdrop: boolean;
    /** True when `background` is a dynamic signal/expr requiring Vega runtime evaluation (R45 F-02). */
    unresolvedDynamic?: boolean;
}

interface ParsedRGBA {
    r: number; // 0..255
    g: number; // 0..255
    b: number; // 0..255
    a: number; // 0..1
}

const NAMED_CSS_RGB: Record<string, [number, number, number]> = {
    aliceblue: [240, 248, 255], antiquewhite: [250, 235, 215], aqua: [0, 255, 255],
    aquamarine: [127, 255, 212], azure: [240, 255, 255], beige: [245, 245, 220],
    bisque: [255, 228, 196], black: [0, 0, 0], blanchedalmond: [255, 235, 205],
    blue: [0, 0, 255], blueviolet: [138, 43, 226], brown: [165, 42, 42],
    burlywood: [222, 184, 135], cadetblue: [95, 158, 160], chartreuse: [127, 255, 0],
    chocolate: [210, 105, 30], coral: [255, 127, 80], cornflowerblue: [100, 149, 237],
    cornsilk: [255, 248, 220], crimson: [220, 20, 60], cyan: [0, 255, 255],
    darkblue: [0, 0, 139], darkcyan: [0, 139, 139], darkgoldenrod: [184, 134, 11],
    darkgray: [169, 169, 169], darkgreen: [0, 100, 0], darkgrey: [169, 169, 169],
    darkkhaki: [189, 183, 107], darkmagenta: [139, 0, 139], darkolivegreen: [85, 107, 47],
    darkorange: [255, 140, 0], darkorchid: [153, 50, 204], darkred: [139, 0, 0],
    darksalmon: [233, 150, 122], darkseagreen: [143, 188, 143], darkslateblue: [72, 61, 139],
    darkslategray: [47, 79, 79], darkslategrey: [47, 79, 79], darkturquoise: [0, 206, 209],
    darkviolet: [148, 0, 211], deeppink: [255, 20, 147], deepskyblue: [0, 191, 255],
    dimgray: [105, 105, 105], dimgrey: [105, 105, 105], dodgerblue: [30, 144, 255],
    firebrick: [178, 34, 34], floralwhite: [255, 250, 240], forestgreen: [34, 139, 34],
    fuchsia: [255, 0, 255], gainsboro: [220, 220, 220], ghostwhite: [248, 248, 255],
    gold: [255, 215, 0], goldenrod: [218, 165, 32], gray: [128, 128, 128],
    green: [0, 128, 0], greenyellow: [173, 255, 47], grey: [128, 128, 128],
    honeydew: [240, 255, 240], hotpink: [255, 105, 180], indianred: [205, 92, 92],
    indigo: [75, 0, 130], ivory: [255, 255, 240], khaki: [240, 230, 140],
    lavender: [230, 230, 250], lavenderblush: [255, 240, 245], lawngreen: [124, 252, 0],
    lemonchiffon: [255, 250, 205], lightblue: [173, 216, 230], lightcoral: [240, 128, 128],
    lightcyan: [224, 255, 255], lightgoldenrodyellow: [250, 250, 210], lightgray: [211, 211, 211],
    lightgreen: [144, 238, 144], lightgrey: [211, 211, 211], lightpink: [255, 182, 193],
    lightsalmon: [255, 160, 122], lightseagreen: [32, 178, 170], lightskyblue: [135, 206, 250],
    lightslategray: [119, 136, 153], lightslategrey: [119, 136, 153], lightsteelblue: [176, 196, 222],
    lightyellow: [255, 255, 224], lime: [0, 255, 0], limegreen: [50, 205, 50],
    linen: [250, 240, 230], magenta: [255, 0, 255], maroon: [128, 0, 0],
    mediumaquamarine: [102, 205, 170], mediumblue: [0, 0, 205], mediumorchid: [186, 85, 211],
    mediumpurple: [147, 112, 219], mediumseagreen: [60, 179, 113], mediumslateblue: [123, 104, 238],
    mediumspringgreen: [0, 250, 154], mediumturquoise: [72, 209, 204], mediumvioletred: [199, 21, 133],
    midnightblue: [25, 25, 112], mintcream: [245, 255, 250], mistyrose: [255, 228, 225],
    moccasin: [255, 228, 181], navajowhite: [255, 222, 173], navy: [0, 0, 128],
    oldlace: [253, 245, 230], olive: [128, 128, 0], olivedrab: [107, 142, 35],
    orange: [255, 165, 0], orangered: [255, 69, 0], orchid: [218, 112, 214],
    palegoldenrod: [238, 232, 170], palegreen: [152, 251, 152], paleturquoise: [175, 238, 238],
    palevioletred: [219, 112, 147], papayawhip: [255, 239, 213], peachpuff: [255, 218, 185],
    peru: [205, 133, 63], pink: [255, 192, 203], plum: [221, 160, 221],
    powderblue: [176, 224, 230], purple: [128, 0, 128], rebeccapurple: [102, 51, 153],
    red: [255, 0, 0], rosybrown: [188, 143, 143], royalblue: [65, 105, 225],
    saddlebrown: [139, 69, 19], salmon: [250, 128, 114], sandybrown: [244, 164, 96],
    seagreen: [46, 139, 87], seashell: [255, 245, 238], sienna: [160, 82, 45],
    silver: [192, 192, 192], skyblue: [135, 206, 235], slateblue: [106, 90, 205],
    slategray: [112, 128, 144], slategrey: [112, 128, 144], snow: [255, 250, 250],
    springgreen: [0, 255, 127], steelblue: [70, 130, 180], tan: [210, 180, 140],
    teal: [0, 128, 128], thistle: [216, 191, 216], tomato: [255, 99, 71],
    turquoise: [64, 224, 208], violet: [238, 130, 238], wheat: [245, 222, 179],
    white: [255, 255, 255], whitesmoke: [245, 245, 245], yellow: [255, 255, 0],
    yellowgreen: [154, 205, 50],
};

function parseCSSNumber(raw: string, pctBase: number, allowNone = false): number | null {
    const trimmed = raw.trim().toLowerCase();
    if (allowNone && trimmed === 'none') return 0;
    if (!/^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?%?$/i.test(trimmed)) return null;
    const isPct = trimmed.endsWith('%');
    const numeric = Number(isPct ? trimmed.slice(0, -1) : trimmed);
    if (!Number.isFinite(numeric)) return null;
    return isPct ? (numeric / 100) * pctBase : numeric;
}

function parseCSSAngleDeg(raw: string, allowNone = false): number | null {
    const trimmed = raw.trim().toLowerCase();
    if (allowNone && trimmed === 'none') return 0;
    const m = /^([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(deg|rad|grad|turn)?$/i.exec(trimmed);
    if (!m) return null;
    const num = Number(m[1]);
    if (!Number.isFinite(num)) return null;
    const unit = (m[2] || 'deg').toLowerCase();
    if (unit === 'rad') return (num * 180) / Math.PI;
    if (unit === 'grad') return num * 0.9;
    if (unit === 'turn') return num * 360;
    return num;
}

function parseCSSAlpha(raw: string): number | null {
    const val = parseCSSNumber(raw, 1, true);
    if (val === null) return null;
    return Math.max(0, Math.min(1, val));
}

function parseCSSChannel(raw: string, maxVal: number): number | null {
    const scaled = parseCSSNumber(raw, maxVal, true);
    if (scaled === null) return null;
    return Math.max(0, Math.min(maxVal, scaled));
}

function linearToSRGBByte(c: number): number {
    const clamped = Math.max(0, Math.min(1, c));
    const srgb = clamped <= 0.0031308
        ? 12.92 * clamped
        : 1.055 * Math.pow(clamped, 1 / 2.4) - 0.055;
    return Math.round(Math.max(0, Math.min(1, srgb)) * 255);
}

function srgbToLinear(c: number): number {
    const sign = c < 0 ? -1 : 1;
    const abs = Math.abs(c);
    return abs <= 0.04045 ? c / 12.92 : sign * Math.pow((abs + 0.055) / 1.055, 2.4);
}

function xyzD65ToLinearSRGB(x: number, y: number, z: number): [number, number, number] {
    return [
        3.2409699419045213 * x - 1.5373831775700935 * y - 0.4986107602930033 * z,
        -0.9692436362808798 * x + 1.8759675015077206 * y + 0.04155505740717561 * z,
        0.05563007969699361 * x - 0.20397695888897657 * y + 1.0569715142428786 * z,
    ];
}

function xyzD50ToD65(x: number, y: number, z: number): [number, number, number] {
    return [
        0.9554734527042182 * x - 0.023098536874261423 * y + 0.0632593086610217 * z,
        -0.028369706963208136 * x + 1.0099954580058226 * y + 0.021041398966943008 * z,
        0.012314001688319899 * x - 0.020507696433477912 * y + 1.3303659366080753 * z,
    ];
}

function labToSRGB(L: number, a: number, b: number): [number, number, number] {
    const kappa = 24389 / 27;
    const epsilon = 216 / 24389;
    const f1 = (L + 16) / 116;
    const f0 = a / 500 + f1;
    const f2 = f1 - b / 200;
    const x = Math.pow(f0, 3) > epsilon ? Math.pow(f0, 3) : (116 * f0 - 16) / kappa;
    const y = L > kappa * epsilon ? Math.pow((L + 16) / 116, 3) : L / kappa;
    const z = Math.pow(f2, 3) > epsilon ? Math.pow(f2, 3) : (116 * f2 - 16) / kappa;
    // D50 reference white: [0.3457/0.3585, 1.0, (1 - 0.3457 - 0.3585)/0.3585]
    const [xd, yd, zd] = xyzD50ToD65(x * 0.9642956764295677, y, z * 0.8251046025104602);
    const [lr, lg, lb] = xyzD65ToLinearSRGB(xd, yd, zd);
    return [linearToSRGBByte(lr), linearToSRGBByte(lg), linearToSRGBByte(lb)];
}

function oklabToSRGB(L: number, a: number, b: number): [number, number, number] {
    const l_ = L + 0.3963377774 * a + 0.2158037573 * b;
    const m_ = L - 0.1055613458 * a - 0.0638541728 * b;
    const s_ = L - 0.0894841775 * a - 1.2914855480 * b;
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    const lr = +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    const lg = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    const lb = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;
    return [linearToSRGBByte(lr), linearToSRGBByte(lg), linearToSRGBByte(lb)];
}

function hwbToRgb(hDeg: number, wPct: number, bPct: number): [number, number, number] {
    const w = Math.max(0, Math.min(100, wPct)) / 100;
    const b = Math.max(0, Math.min(100, bPct)) / 100;
    if (w + b >= 1) {
        const gray = Math.round((w / (w + b)) * 255);
        return [gray, gray, gray];
    }
    const [r0, g0, b0] = hslToRgb(hDeg, 100, 50);
    const factor = 1 - w - b;
    return [
        Math.round((r0 / 255 * factor + w) * 255),
        Math.round((g0 / 255 * factor + w) * 255),
        Math.round((b0 / 255 * factor + w) * 255),
    ];
}

function parseColorFunctionSpace(space: string, c1: number, c2: number, c3: number): [number, number, number] | null {
    switch (space) {
        case 'srgb':
            return [
                Math.round(Math.max(0, Math.min(1, c1)) * 255),
                Math.round(Math.max(0, Math.min(1, c2)) * 255),
                Math.round(Math.max(0, Math.min(1, c3)) * 255),
            ];
        case 'srgb-linear':
            return [linearToSRGBByte(c1), linearToSRGBByte(c2), linearToSRGBByte(c3)];
        case 'display-p3': {
            const lr = srgbToLinear(c1);
            const lg = srgbToLinear(c2);
            const lb = srgbToLinear(c3);
            const x = 0.4865709486482162 * lr + 0.26566769316909306 * lg + 0.1982172852343625 * lb;
            const y = 0.2289745640697488 * lr + 0.6917385218365064 * lg + 0.079286914093745 * lb;
            const z = 0.0 * lr + 0.04511338185890264 * lg + 1.043944368900976 * lb;
            const [sr, sg, sb] = xyzD65ToLinearSRGB(x, y, z);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        case 'a98-rgb': {
            const lin = (c: number) => (c < 0 ? -1 : 1) * Math.pow(Math.abs(c), 563 / 256);
            const lr = lin(c1), lg = lin(c2), lb = lin(c3);
            const x = 0.5766690429101305 * lr + 0.1855582379065463 * lg + 0.1882286462349947 * lb;
            const y = 0.29734497525053605 * lr + 0.6273635662554661 * lg + 0.07529145849399788 * lb;
            const z = 0.02703136138641234 * lr + 0.07068885253582723 * lg + 0.9913375368376388 * lb;
            const [sr, sg, sb] = xyzD65ToLinearSRGB(x, y, z);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        case 'prophoto-rgb': {
            const lin = (c: number) => {
                const s = c < 0 ? -1 : 1;
                const a = Math.abs(c);
                return a <= 16 / 512 ? c / 16 : s * Math.pow(a, 1.8);
            };
            const lr = lin(c1), lg = lin(c2), lb = lin(c3);
            const x50 = 0.7977604896723027 * lr + 0.13518583717574031 * lg + 0.0313493495815248 * lb;
            const y50 = 0.2880711282292934 * lr + 0.7118432178101014 * lg + 0.00008565396060525902 * lb;
            const z50 = 0.0 * lr + 0.0 * lg + 0.8251046025104601 * lb;
            const [xd, yd, zd] = xyzD50ToD65(x50, y50, z50);
            const [sr, sg, sb] = xyzD65ToLinearSRGB(xd, yd, zd);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        case 'rec2020': {
            const alpha = 1.09929682680944;
            const beta = 0.018053968510807;
            const lin = (c: number) => {
                const s = c < 0 ? -1 : 1;
                const a = Math.abs(c);
                return a < beta * 4.5 ? c / 4.5 : s * Math.pow((a + alpha - 1) / alpha, 1 / 0.45);
            };
            const lr = lin(c1), lg = lin(c2), lb = lin(c3);
            const x = 0.6369580483012914 * lr + 0.14461690358620832 * lg + 0.1688809751641721 * lb;
            const y = 0.2627002120112671 * lr + 0.6779980715188708 * lg + 0.05930171646986196 * lb;
            const z = 0.0 * lr + 0.028072693049087428 * lg + 1.060985057710791 * lb;
            const [sr, sg, sb] = xyzD65ToLinearSRGB(x, y, z);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        case 'xyz':
        case 'xyz-d65': {
            const [sr, sg, sb] = xyzD65ToLinearSRGB(c1, c2, c3);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        case 'xyz-d50': {
            const [xd, yd, zd] = xyzD50ToD65(c1, c2, c3);
            const [sr, sg, sb] = xyzD65ToLinearSRGB(xd, yd, zd);
            return [linearToSRGBByte(sr), linearToSRGBByte(sg), linearToSRGBByte(sb)];
        }
        default:
            return null;
    }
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
        const hDeg = parseCSSAngleDeg(parts[0], true);
        if (hDeg === null) return null;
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
    if (fn === 'hwb') {
        const parts = colorPart.split(/\s+/);
        if (parts.length !== 3) return null;
        const hDeg = parseCSSAngleDeg(parts[0], true);
        const w = parseCSSChannel(parts[1], 100);
        const b = parseCSSChannel(parts[2], 100);
        if (hDeg === null || w === null || b === null) return null;
        const [r, g, bl] = hwbToRgb(hDeg, w, b);
        return { r, g, b: bl, a: alpha };
    }
    if (fn === 'color') {
        const parts = colorPart.split(/\s+/);
        if (parts.length !== 4) return null;
        const space = parts[0].toLowerCase();
        const c1 = parseCSSNumber(parts[1], 1, true);
        const c2 = parseCSSNumber(parts[2], 1, true);
        const c3 = parseCSSNumber(parts[3], 1, true);
        if (c1 === null || c2 === null || c3 === null) return null;
        const rgb = parseColorFunctionSpace(space, c1, c2, c3);
        if (rgb) return { r: rgb[0], g: rgb[1], b: rgb[2], a: alpha };
    }
    if (fn === 'lab' || fn === 'lch') {
        const parts = colorPart.split(/\s+/);
        if (parts.length !== 3) return null;
        const L = parseCSSNumber(parts[0], 100, true);
        if (L === null) return null;
        if (fn === 'lab') {
            const a = parseCSSNumber(parts[1], 125, true);
            const b = parseCSSNumber(parts[2], 125, true);
            if (a === null || b === null) return null;
            const [r, g, bl] = labToSRGB(Math.max(0, Math.min(100, L)), a, b);
            return { r, g, b: bl, a: alpha };
        }
        const C = parseCSSNumber(parts[1], 150, true);
        const H = parseCSSAngleDeg(parts[2], true);
        if (C === null || H === null) return null;
        const rad = (H * Math.PI) / 180;
        const [r, g, bl] = labToSRGB(Math.max(0, Math.min(100, L)), Math.max(0, C) * Math.cos(rad), Math.max(0, C) * Math.sin(rad));
        return { r, g, b: bl, a: alpha };
    }
    if (fn === 'oklab' || fn === 'oklch') {
        const parts = colorPart.split(/\s+/);
        if (parts.length !== 3) return null;
        const L = parseCSSNumber(parts[0], 1, true);
        if (L === null) return null;
        if (fn === 'oklab') {
            const a = parseCSSNumber(parts[1], 0.4, true);
            const b = parseCSSNumber(parts[2], 0.4, true);
            if (a === null || b === null) return null;
            const [r, g, bl] = oklabToSRGB(Math.max(0, Math.min(1, L)), a, b);
            return { r, g, b: bl, a: alpha };
        }
        const C = parseCSSNumber(parts[1], 0.4, true);
        const H = parseCSSAngleDeg(parts[2], true);
        if (C === null || H === null) return null;
        const rad = (H * Math.PI) / 180;
        const [r, g, bl] = oklabToSRGB(Math.max(0, Math.min(1, L)), Math.max(0, C) * Math.cos(rad), Math.max(0, C) * Math.sin(rad));
        return { r, g, b: bl, a: alpha };
    }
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
 * Resolves static/constant Vega background declarations (`"#000"`, `{ value: "#000" }`,
 * `{ signal: "pageBg" }`, or Vega-Lite `{ expr: "panel" }` backed by constant entries in
 * `rawSpec.signals` / `rawSpec.params`) so signal-driven dark backdrops receive readable default
 * foreground colors (R44 F-13, R45 F-02).
 */
function resolveVegaDeclaredBackground(declared: unknown, rawSpec: Record<string, unknown>): unknown {
    if (typeof declared === 'string') return declared;
    if (typeof declared !== 'object' || declared === null) return declared;
    const declObj = declared as Record<string, unknown>;
    if (typeof declObj.value === 'string') return declObj.value;
    const rawExpr = typeof declObj.signal === 'string'
        ? declObj.signal
        : (typeof declObj.expr === 'string' ? declObj.expr : null);
    if (rawExpr === null) return declared;

    const signalMap = new Map<string, Record<string, unknown>>();
    const registerEntries = (list: unknown) => {
        if (!Array.isArray(list)) return;
        for (const item of list) {
            if (typeof item === 'object' && item !== null) {
                const rec = item as Record<string, unknown>;
                if (typeof rec.name === 'string' && rec.name.trim()) {
                    signalMap.set(rec.name.trim(), rec);
                }
            }
        }
    };
    registerEntries(rawSpec.signals);
    registerEntries(rawSpec.params);

    const parseStaticStringExpr = (expr: string): string | undefined => {
        const trimmed = expr.trim();
        const m = /^(['"])([^'"\\]*)\1$/.exec(trimmed);
        return m ? m[2] : undefined;
    };

    const visited = new Set<string>();
    let currentExpr = rawExpr.trim();
    for (let depth = 0; depth < 8; depth++) {
        const lit = parseStaticStringExpr(currentExpr);
        if (lit !== undefined) return lit;
        if (!/^[A-Za-z_$][A-Za-z0-9_$]*$/.test(currentExpr) || visited.has(currentExpr)) {
            break;
        }
        visited.add(currentExpr);
        const entry = signalMap.get(currentExpr);
        if (!entry) break;
        // R46 F-02: A signal with `update` or `on` handlers computes its live value at runtime
        // even when an initial `value` is also declared; never trust the stale initial `value`.
        if (typeof entry.update === 'string' || Array.isArray(entry.on)) {
            if (typeof entry.update === 'string' && !Array.isArray(entry.on)) {
                const staticUpdate = parseStaticStringExpr(entry.update);
                if (staticUpdate !== undefined) return staticUpdate;
            }
            break;
        }
        if (typeof entry.value === 'string') return entry.value;
        if (typeof entry.expr === 'string') {
            currentExpr = entry.expr.trim();
            continue;
        }
        if (typeof entry.init === 'string') {
            currentExpr = entry.init.trim();
            continue;
        }
        break;
    }
    return declared;
}

function computeVegaBackgroundPolicyFromColor(colorValue: unknown, isDark: boolean): VegaBackgroundPolicy | null {
    const parsed = parseCSSColor(colorValue);
    if (!parsed) return null;
    const baseR = isDark ? 13 : 255;
    const baseG = isDark ? 17 : 255;
    const baseB = isDark ? 23 : 255;
    const compR = parsed.a * parsed.r + (1 - parsed.a) * baseR;
    const compG = parsed.a * parsed.g + (1 - parsed.a) * baseG;
    const compB = parsed.a * parsed.b + (1 - parsed.a) * baseB;
    const lum = relativeLuminance(compR, compG, compB);
    // Choose light foreground (#e6edf3) over default black (#000) strictly when light text
    // provides higher WCAG contrast against the composited backdrop (W14-15, W15-05).
    const lightFgLum = relativeLuminance(0xe6, 0xed, 0xf3);
    const contrastWithLight = (Math.max(lightFgLum, lum) + 0.05) / (Math.min(lightFgLum, lum) + 0.05);
    const contrastWithBlack = (lum + 0.05) / 0.05;
    const needsDarkForegroundDefaults = contrastWithLight > contrastWithBlack;
    return {
        specified: true,
        needsDarkForegroundDefaults,
        needsDarkPrintBackdrop: isDark && needsDarkForegroundDefaults && parsed.a < 0.99,
    };
}

/**
 * Evaluates effective backdrop brightness after alpha compositing over the dark/light reading
 * surface so nearly-transparent backgrounds (`rgba(255,255,255,0.02)`) and explicit dark surfaces
 * (`#000`, `black`, or constant signal/expr-driven backgrounds) still receive readable light defaults
 * for unspecified foreground colors (W14-15, R44 F-13, R45 F-02).
 */
function analyzeVegaAuthorBackground(rawSpec: unknown, isDark: boolean): VegaBackgroundPolicy {
    if (typeof rawSpec !== 'object' || rawSpec === null) {
        return { specified: false, needsDarkForegroundDefaults: isDark, needsDarkPrintBackdrop: false };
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
        return { specified: false, needsDarkForegroundDefaults: isDark, needsDarkPrintBackdrop: false };
    }
    const resolvedDeclared = resolveVegaDeclaredBackground(declared, obj);
    const fromColor = computeVegaBackgroundPolicyFromColor(resolvedDeclared, isDark);
    if (fromColor) {
        return fromColor;
    }
    const isDynamicExpr = typeof declared === 'object'
        && declared !== null
        && (
            typeof (declared as Record<string, unknown>).signal === 'string'
            || typeof (declared as Record<string, unknown>).expr === 'string'
        );
    // Unrecognized color format (e.g. CSS variable or dynamic signal expression).
    return {
        specified: true,
        needsDarkForegroundDefaults: false,
        needsDarkPrintBackdrop: false,
        unresolvedDynamic: isDynamicExpr,
    };
}

/**
 * Per-render Vega dataset loader cache shared between dynamic background probing and final SVG
 * rendering so external datasets are fetched at most once and both stages observe the exact same
 * snapshot (R46 F-05).
 */
interface VegaRenderLoaderSession {
    loader: unknown;
    abort: () => void;
    isAborted: () => boolean;
    hasPendingLoads: () => boolean;
}

function createSharedVegaLoaderSession(
    vegaModule: typeof import('vega'),
    externalSignal?: AbortSignal
): VegaRenderLoaderSession | undefined {
    const vegaLoaderFactory = (vegaModule as unknown as {
        loader?: (opts?: Record<string, unknown>) => unknown;
    }).loader;
    if (typeof vegaLoaderFactory !== 'function') return undefined;
    const localController = typeof AbortController === 'function' ? new AbortController() : null;
    let aborted = false;
    const cache = new Map<string, Promise<unknown>>();
    const pendingKeys = new Set<string>();
    const abort = () => {
        if (aborted) return;
        aborted = true;
        cache.clear();
        pendingKeys.clear();
        if (externalSignal) {
            externalSignal.removeEventListener('abort', abort);
        }
        try { localController?.abort(); } catch { /* ignore */ }
    };
    if (externalSignal) {
        if (externalSignal.aborted) {
            abort();
        } else {
            externalSignal.addEventListener('abort', abort, { once: true });
        }
    }
    const baseLoader = vegaLoaderFactory(
        localController?.signal ? { http: { signal: localController.signal } } : undefined
    ) as Record<string, unknown> & {
        load?: (uri: string, options?: unknown) => Promise<unknown>;
    };
    if (!baseLoader || typeof baseLoader.load !== 'function') {
        return {
            loader: baseLoader,
            abort,
            isAborted: () => aborted,
            hasPendingLoads: () => false,
        };
    }
    const originalLoad = baseLoader.load.bind(baseLoader);
    const wrappedLoader = Object.create(baseLoader) as typeof baseLoader;
    wrappedLoader.load = (uri: string, options?: unknown): Promise<unknown> => {
        let optKey = '';
        if (options !== undefined) {
            try { optKey = JSON.stringify(options); } catch { optKey = String(options); }
        }
        const key = `${uri}\u0000${optKey}`;
        const cached = cache.get(key);
        if (cached) return cached;
        pendingKeys.add(key);
        const pending = Promise.resolve()
            .then(() => originalLoad(uri, options))
            .finally(() => {
                pendingKeys.delete(key);
            });
        // Evict rejected entries so a recoverable probe failure never poisons the final render,
        // and prevent unhandled rejections if a timed-out probe aborts while this fetch is still pending.
        pending.catch(() => {
            if (cache.get(key) === pending) {
                cache.delete(key);
            }
        });
        if (!aborted) {
            cache.set(key, pending);
        }
        return pending;
    };
    return {
        loader: wrappedLoader,
        abort,
        isAborted: () => aborted,
        hasPendingLoads: () => pendingKeys.size > 0,
    };
}

/**
 * Evaluates non-trivial expression-backed Vega/Vega-Lite backgrounds (such as
 * `{ signal: "dark ? 'black' : 'white'" }`) using a bounded headless View before applying theme
 * foreground defaults so dark dynamic backdrops never emit invisible black text (R45 F-02, R46 F-05).
 */
async function resolveEffectiveVegaBackgroundPolicy(
    rawSpec: unknown,
    isVegaLite: boolean,
    vegaModule: typeof import('vega'),
    vegaLiteModule: typeof import('vega-lite') | null,
    isDark: boolean,
    signal?: AbortSignal,
    timeoutMs = defaultVegaTimeoutMs,
    sharedLoader?: VegaRenderLoaderSession
): Promise<VegaBackgroundPolicy> {
    const basePolicy = analyzeVegaAuthorBackground(rawSpec, isDark);
    if (!basePolicy.unresolvedDynamic) return basePolicy;
    if (signal?.aborted) throw new VegaAbortedError();

    const probeSpec = isVegaLite && vegaLiteModule
        ? vegaLiteModule.compile(rawSpec as never).spec
        : rawSpec;
    const probeRuntime = vegaModule.parse(probeSpec as never);
    const localController = !sharedLoader && typeof AbortController === 'function' ? new AbortController() : null;
    const logger = {
        level: () => 0,
        error: () => {},
        warn: () => {},
        info: () => {},
        debug: () => {},
    };
    const vegaLoaderFactory = (vegaModule as unknown as {
        loader?: (opts?: Record<string, unknown>) => unknown;
    }).loader;
    const loader = sharedLoader
        ? sharedLoader.loader
        : (typeof vegaLoaderFactory === 'function' && localController?.signal
            ? vegaLoaderFactory({ http: { signal: localController.signal } })
            : undefined);
    const viewOptions: Record<string, unknown> = { renderer: 'none', logger };
    if (loader) viewOptions.loader = loader;
    const probeView = new vegaModule.View(probeRuntime, viewOptions as never);
    let finalized = false;
    const finalizeOnce = (abortShared: boolean) => {
        if (finalized) return;
        finalized = true;
        if (abortShared) {
            sharedLoader?.abort();
        }
        try { localController?.abort(); } catch { /* ignore */ }
        try { probeView.finalize(); } catch { /* ignore */ }
    };

    let timer: ReturnType<typeof setTimeout> | undefined;
    let onAbort: (() => void) | undefined;
    try {
        const evalPromise = Promise.resolve().then(async () => {
            if (typeof probeView.runAsync === 'function') {
                await probeView.runAsync();
            } else if (typeof probeView.run === 'function') {
                probeView.run();
            }
            const bgFn = (probeView as unknown as { background?: () => unknown }).background;
            if (typeof bgFn === 'function') {
                const bg = bgFn.call(probeView);
                if (typeof bg === 'string' && bg.trim()) return bg;
            }
            const sigFn = (probeView as unknown as { signal?: (name: string) => unknown }).signal;
            if (typeof sigFn === 'function') {
                try {
                    const bgSig = sigFn.call(probeView, 'background');
                    if (typeof bgSig === 'string' && bgSig.trim()) return bgSig;
                } catch { /* signal may not exist */ }
            }
            return null;
        });
        evalPromise.catch(() => {});

        const racers: Array<Promise<string | null>> = [evalPromise];
        if (signal) {
            racers.push(new Promise<never>((_, reject) => {
                if (signal.aborted) {
                    finalizeOnce(true);
                    reject(new VegaAbortedError());
                    return;
                }
                onAbort = () => {
                    finalizeOnce(true);
                    reject(new VegaAbortedError());
                };
                signal.addEventListener('abort', onAbort, { once: true });
            }));
        }
        if (Number.isFinite(timeoutMs) && timeoutMs > 0) {
            racers.push(new Promise<string | null>(resolve => {
                timer = setTimeout(() => {
                    // Abort and invalidate the probe loader session on probe timeout so the final
                    // chart starts with a fresh bounded loader instead of reusing a stalled promise.
                    finalizeOnce(true);
                    resolve(null);
                }, Math.min(timeoutMs, 2000));
            }));
        }
        const evaluatedBg = await Promise.race(racers);
        if (signal?.aborted) throw new VegaAbortedError();
        if (evaluatedBg !== null) {
            const evaluatedPolicy = computeVegaBackgroundPolicyFromColor(evaluatedBg, isDark);
            if (evaluatedPolicy) return evaluatedPolicy;
        }
    } catch (err) {
        if (err instanceof VegaAbortedError) throw err;
    } finally {
        if (timer !== undefined) clearTimeout(timer);
        if (onAbort && signal) signal.removeEventListener('abort', onAbort);
        finalizeOnce(Boolean(sharedLoader?.hasPendingLoads()));
    }
    return basePolicy;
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
    if (typeof rawSpec !== 'object' || rawSpec === null) {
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
    const styleTextObj = (typeof styleText === 'object' && styleText !== null)
        ? (styleText as Record<string, unknown>)
        : null;
    const styleTextFill = styleTextObj?.fill !== undefined ? styleTextObj.fill : styleTextObj?.color;
    const existingText = (typeof config.text === 'object' && config.text !== null
        ? { ...(config.text as Record<string, unknown>) }
        : {}) as Record<string, unknown>;
    let modified = false;
    // Vega-Lite 6 ignores `config.style.text.fill` when synthesizing `encode.update.fill` for text
    // marks and falls back to `"black"` (invisible on dark backgrounds — W16-13). Mirror an explicit
    // style-only text fill into `config.text.fill` without overriding explicit mark/encoding choices.
    if (styleTextFill !== undefined && existingText.fill === undefined && existingText.color === undefined) {
        existingText.fill = styleTextFill;
        config.text = existingText;
        modified = true;
    } else if (styleTextFill === undefined && authorBg.needsDarkForegroundDefaults && existingText.fill === undefined && existingText.color === undefined) {
        existingText.color = '#e6edf3';
        config.text = existingText;
        modified = true;
    }
    if (!modified) {
        return rawSpec;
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

        // Always supply a dark-surface default for base `config.text.fill` even when a named
        // `config.style.text.fill` exists: in raw Vega, named styles only apply to marks opting into
        // `style: "text"`, while unstyled text marks still read `config.text.fill` (W18-11).
        // Conversely, when the author already specified `config.text.fill`, do not invent a
        // higher-precedence `config.style.text.fill` that would overwrite it for `style: "text"` marks (R60 W-F09).
        const authorTextFill = typeof config.text === 'object' && config.text !== null
            ? (config.text as Record<string, unknown>).fill
            : undefined;
        mergeObj('text', { fill: fg });

        const mergeStyle = (k: string, d: Record<string, unknown>) => {
            const cur = existingStyle[k];
            existingStyle[k] = typeof cur === 'object' && cur !== null ? { ...d, ...(cur as Record<string, unknown>) } : { ...d };
        };
        if (authorTextFill === undefined) {
            mergeStyle('text', { fill: fg });
        }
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
 * Extracts literal diagram source text from a `<code>` subtree while preserving visible `<br>`
 * elements as line feeds (`\n`), keeping escaped `&lt;br&gt;` text nodes verbatim (F-01), and
 * skipping author-hidden descendants (`hidden`, `aria-hidden="true"`, `display:none`, or effective
 * `visibility:hidden`/`collapse` unless overridden by `visibility:visible`) (R43 F-02).
 */
export function extractCodeElementText(node: Node, inheritedVisibilityHidden = false): string {
    if (node.nodeType === Node.TEXT_NODE) {
        return inheritedVisibilityHidden ? '' : (node.nodeValue || '');
    }
    if (node.nodeType !== Node.ELEMENT_NODE) {
        return '';
    }
    const el = node as Element;
    if (el.hasAttribute('hidden') || el.getAttribute('aria-hidden') === 'true') {
        return '';
    }
    const styleObj = (el as HTMLElement | SVGElement).style;
    const inlineDisplay = styleObj?.display?.trim().toLowerCase() || '';
    const computedDisplay = !inlineDisplay && el.isConnected && typeof getComputedStyle === 'function'
        ? getComputedStyle(el).display.trim().toLowerCase()
        : '';
    if (inlineDisplay === 'none' || computedDisplay === 'none') {
        return '';
    }
    let visHidden = inheritedVisibilityHidden;
    const inlineVis = styleObj?.visibility?.trim().toLowerCase() || '';
    if (inlineVis === 'visible') {
        visHidden = false;
    } else if (inlineVis === 'hidden' || inlineVis === 'collapse') {
        visHidden = true;
    } else if (el.isConnected && typeof getComputedStyle === 'function') {
        const compVis = getComputedStyle(el).visibility.trim().toLowerCase();
        if (compVis === 'hidden' || compVis === 'collapse') {
            visHidden = true;
        }
    }
    if (el.tagName === 'BR') {
        return visHidden ? '' : '\n';
    }
    let text = '';
    for (const child of Array.from(el.childNodes)) {
        text += extractCodeElementText(child, visHidden);
    }
    return text;
}

/**
 * Returns true when an author explicitly hid a raw HTML diagram source block (`hidden`,
 * `aria-hidden="true"`, CSS `display:none`, or effective `visibility:hidden`/`collapse` without
 * a nearer `visibility:visible` override on `<pre>`, `<code>`, or an ancestor up to `boundary`),
 * so diagram conversion never reveals hidden content or triggers unreachable failures (F-02, R43 F-02/F-03).
 */
export function isExplicitlyHiddenDiagramSource(pre: Element, block: Element, boundary?: Element | null): boolean {
    if (isAuthorHiddenElement(block, boundary, { includeAriaHidden: true })) {
        return true;
    }
    // Check `pre` directly in case `block` wasn't connected under `pre` yet.
    return pre !== block.parentElement && isAuthorHiddenElement(pre, boundary, { includeAriaHidden: true });
}

/**
 * Ensures any secondary authored anchor (`<code id="...">` distinct from `<pre id="...">`) stays
 * mounted inside `wrapper` across initial render and theme refreshes without duplicating IDs (F-02).
 */
export function syncAuthoredSecondaryAnchor(wrapper: Element): void {
    const secondaryId = (wrapper.getAttribute('data-authored-secondary-id') || '').trim();
    if (!secondaryId || wrapper.getAttribute('id') === secondaryId) return;
    const existing = Array.from(wrapper.children).find(
        c => c.getAttribute('data-flux-authored-anchor') === 'true' && c.getAttribute('id') === secondaryId
    );
    if (existing) return;
    const anchor = document.createElement('span');
    anchor.setAttribute('id', secondaryId);
    anchor.setAttribute('data-flux-authored-anchor', 'true');
    anchor.setAttribute('style', 'display:block;height:0;margin:0;padding:0;overflow:hidden;pointer-events:none;');
    wrapper.prepend(anchor);
}

/**
 * Copies source-line mappings, safe sanitized semantic attributes (`dir`, `lang`, `title`), and
 * authored anchor IDs from a replaced `<pre><code>` diagram source onto its rendered wrapper (F-02).
 */
export function transferAuthoredDiagramAttributes(pre: Element, block: Element, wrapper: Element): void {
    copySourceRange(pre, wrapper);
    for (const attr of ['dir', 'lang', 'title'] as const) {
        const val = pre.getAttribute(attr);
        if (val !== null && !wrapper.hasAttribute(attr)) {
            wrapper.setAttribute(attr, val);
        }
    }
    const preVis = (pre as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
    const codeVis = (block as HTMLElement).style?.visibility?.trim().toLowerCase() || '';
    if ((preVis === 'visible' || codeVis === 'visible') && wrapper instanceof HTMLElement) {
        wrapper.style.visibility = 'visible';
    }
    const preId = (pre.getAttribute('id') || '').trim();
    const codeId = (block.getAttribute('id') || '').trim();
    if (preId) {
        wrapper.setAttribute('id', preId);
        if (codeId && codeId !== preId) {
            wrapper.setAttribute('data-authored-secondary-id', codeId);
            syncAuthoredSecondaryAnchor(wrapper);
        }
    } else if (codeId) {
        wrapper.setAttribute('id', codeId);
    }
}

/**
 * Detects Mermaid's synthetic maxTextSize fallback SVG (`graph TB;a[Maximum text size in diagram exceeded];style a fill:#faa`)
 * without falsely flagging user-authored diagrams that intentionally contain that text (W14-01).
 */
function isMermaidTextLimitFallbackSVG(root: ParentNode, processedCode: string): boolean {
    // Strip Mermaid comment lines (`%% ...`) so a large comment containing the warning phrase
    // cannot defeat fallback detection, while preserving short intentional diagrams within
    // Mermaid's effective `maxTextSize` limit (W15-01, W18-08).
    const exceedsMaxTextSize = processedCode.length > MERMAID_MAX_TEXT_SIZE;
    if (!exceedsMaxTextSize) {
        const uncommentedCode = processedCode
            .split(/\r\n|\r|\n/)
            .filter(line => !/^\s*%%/.test(line))
            .join('\n');
        if (uncommentedCode.includes(MERMAID_TEXT_LIMIT_SENTINEL)) return false;
    }
    const svg = root.querySelector('svg');
    if (!svg) return false;
    const nodes = svg.querySelectorAll('.node');
    if (nodes.length !== 1) return false;
    if (svg.querySelector('.edgePath, .flowchart-link')) return false;
    const soleNode = nodes[0];
    const rawNodeId = soleNode.getAttribute('id') || '';
    const svgId = svg.getAttribute('id') || '';
    // Mermaid 11 prefixes fallback node IDs with `<svgId>-` (e.g. `mermaid-1-0-svg-flowchart-a-0`) (W15-01).
    const normalizedNodeId = (svgId && rawNodeId.startsWith(`${svgId}-`))
        ? rawNodeId.slice(svgId.length + 1)
        : rawNodeId;
    if (!/^flowchart-a-\d+$/.test(normalizedNodeId)) return false;
    const nodeText = (soleNode.textContent || '').replace(/\s+/g, ' ').trim();
    if (nodeText !== MERMAID_TEXT_LIMIT_SENTINEL) return false;
    const html = svg.innerHTML.toLowerCase();
    return html.includes('#faa') || html.includes('rgb(255, 170, 170)') || html.includes('rgb(255,170,170)');
}

/**
 * Collects all surviving document `[id]` and `[data-heading-slug]` values so generated
 * Mermaid and Graphviz SVG IDs never collide with Markdown headings or anchors (W20-13, W21-06).
 */
function collectReservedDocumentIds(roots: readonly Element[]): Set<string> {
    const reserved = new Set<string>();
    for (const root of roots) {
        if (root.hasAttribute('id')) {
            const rootId = root.getAttribute('id');
            if (rootId) reserved.add(rootId);
        }
        root.querySelectorAll('[id]').forEach(el => {
            const existingId = el.getAttribute('id');
            if (existingId) reserved.add(existingId);
        });
        root.querySelectorAll('[data-heading-slug]').forEach(el => {
            const slug = el.getAttribute('data-heading-slug');
            if (slug) reserved.add(slug);
        });
        root.querySelectorAll('[data-heading-unicode-slug]').forEach(el => {
            const uSlug = el.getAttribute('data-heading-unicode-slug');
            if (uSlug) {
                reserved.add(uSlug);
                reserved.add(uSlug.normalize('NFC'));
            }
        });
    }
    return reserved;
}

function rewriteSvgInternalIdReferences(
    svg: SVGSVGElement,
    idMap: Map<string, string>,
    preservedDocumentAnchors?: { has(id: string): boolean }
): void {
    if (idMap.size === 0) return;
    const rewriteUrlRefs = (val: string): string =>
        val.replace(/url\(\s*(['"]?)#([^)'"]+)\1\s*\)/g, (match, quote: string, refId: string) => {
            let decoded = refId;
            try { decoded = decodeURIComponent(refId); } catch { /* keep raw */ }
            const mapped = idMap.get(decoded) ?? idMap.get(refId);
            return mapped ? `url(${quote}#${mapped}${quote})` : match;
        });
    const rewriteIdList = (val: string): string =>
        val.split(/(\s+)/).map(tok => (!tok || /^\s+$/.test(tok) ? tok : (idMap.get(tok) ?? tok))).join('');
    const XLINK_NS = 'http://www.w3.org/1999/xlink';
    const allDescendants: Element[] = [svg, ...Array.from(svg.querySelectorAll('*'))];
    for (const el of allDescendants) {
        if (el.tagName.toLowerCase() === 'style' && el.textContent) {
            const rewrittenCss = rewriteSvgStylesheetIds(el.textContent, idMap).css;
            if (rewrittenCss !== el.textContent) el.textContent = rewrittenCss;
        }
        const isHyperlink = el.localName.toLowerCase() === 'a';
        for (const attr of Array.from(el.attributes)) {
            const name = attr.name;
            const lname = attr.localName.toLowerCase();
            const val = attr.value;
            if (!val) continue;
            if (name === 'href' || name === 'xlink:href') {
                if (val.startsWith('#')) {
                    const targetId = val.slice(1);
                    const decodedTarget = decodeLocalSVGFragmentId(val) ?? targetId;
                    // R46 F-09: Distinguish authored hyperlinks (`<a>`) from SVG structural
                    // references (`<use>`, `<textPath>`, gradients, etc.). Preserve fragment links
                    // targeting an existing document anchor rather than redirecting them to
                    // generated diagram node IDs such as `flux-gv-1-node1`.
                    if (
                        isHyperlink
                        && preservedDocumentAnchors
                        && (
                            preservedDocumentAnchors.has(targetId)
                            || preservedDocumentAnchors.has(decodedTarget)
                            || preservedDocumentAnchors.has(decodedTarget.normalize('NFC'))
                        )
                    ) {
                        continue;
                    }
                    const mapped = idMap.get(decodedTarget) ?? idMap.get(targetId);
                    if (mapped) {
                        if (attr.namespaceURI === XLINK_NS) {
                            el.setAttributeNS(XLINK_NS, 'xlink:href', `#${mapped}`);
                        } else {
                            el.setAttribute(name, `#${mapped}`);
                        }
                    }
                }
            } else if (SVG_ARIA_IDREF_ATTRS.has(lname)) {
                const updated = rewriteIdList(val);
                if (updated !== val) el.setAttribute(name, updated);
            } else if (val.includes('url(')) {
                const updated = rewriteUrlRefs(val);
                if (updated !== val) el.setAttribute(name, updated);
            }
        }
    }
}

/**
 * Ensures no `[id]` inside a sanitized SVG collides with surviving document IDs, heading aliases,
 * or earlier staged diagrams in the same batch, remapping internal references consistently without
 * copying the entire reserved-ID set per diagram (W21-06, R61 W-F14).
 */
function ensureUniqueSvgIds(fragment: DocumentFragment, reservedIds: Set<string>, prefixBase: string): void {
    const svgs = Array.from(fragment.querySelectorAll('svg')).filter(s => !s.parentElement?.closest('svg'));
    if (svgs.length === 0) return;
    for (let svgIdx = 0; svgIdx < svgs.length; svgIdx++) {
        const svg = svgs[svgIdx];
        const svgPrefix = svgs.length > 1 ? `${prefixBase}-${svgIdx + 1}` : prefixBase;
        const addedToReserved = new Set<string>();
        const allNodes: Element[] = [
            ...(svg.hasAttribute('id') ? [svg] : []),
            ...Array.from(svg.querySelectorAll('[id]')),
        ];
        const idMap = new Map<string, string>();
        const seenInSvg = new Set<string>();
        for (const el of allNodes) {
            const oldId = el.getAttribute('id');
            if (!oldId) continue;
            if (reservedIds.has(oldId) || seenInSvg.has(oldId) || document.getElementById(oldId)) {
                let suffix = 2;
                let candidate = `${svgPrefix}-${oldId}`;
                while (reservedIds.has(candidate) || seenInSvg.has(candidate) || document.getElementById(candidate)) {
                    candidate = `${svgPrefix}-${oldId}-${suffix++}`;
                }
                idMap.set(oldId, candidate);
                el.setAttribute('id', candidate);
                seenInSvg.add(candidate);
                if (!reservedIds.has(candidate)) {
                    reservedIds.add(candidate);
                    addedToReserved.add(candidate);
                }
            } else {
                seenInSvg.add(oldId);
                reservedIds.add(oldId);
                addedToReserved.add(oldId);
            }
        }
        const preExistingAnchors = {
            has: (id: string): boolean => reservedIds.has(id) && !addedToReserved.has(id),
        };
        rewriteSvgInternalIdReferences(svg, idMap, preExistingAnchors);
    }
}

/**
 * Namespaces every `id` inside a mounted Graphviz SVG and rewrites local SVG references atomically
 * so Graphviz node IDs (e.g. `node1` or prefixed names) never collide with document heading IDs (W14-04, W21-06).
 */
function namespaceGraphvizSVGIds(svg: SVGSVGElement, reservedIds: Set<string>): void {
    const elementsWithId = Array.from(svg.querySelectorAll('[id]'));
    if (elementsWithId.length === 0 && !svg.hasAttribute('id')) return;
    const addedToReserved = new Set<string>();
    const prefix = `flux-gv-${++graphvizRenderCounter}-`;
    const idMap = new Map<string, string>();
    const allNodes: Element[] = svg.hasAttribute('id') ? [svg, ...elementsWithId] : elementsWithId;
    for (const el of allNodes) {
        const oldId = el.getAttribute('id');
        if (!oldId) continue;
        let newId = `${prefix}${oldId}`;
        let suffix = 2;
        while (reservedIds.has(newId) || document.getElementById(newId)) {
            newId = `${prefix}${oldId}-${suffix++}`;
        }
        if (!reservedIds.has(newId)) {
            reservedIds.add(newId);
            addedToReserved.add(newId);
        }
        idMap.set(oldId, newId);
        el.setAttribute('id', newId);
    }
    const preExistingAnchors = {
        has: (id: string): boolean => reservedIds.has(id) && !addedToReserved.has(id),
    };
    rewriteSvgInternalIdReferences(svg, idMap, preExistingAnchors);
}

function markDiagramErrorChromeAsDiagnostic(errNode: Element): void {
    // W34-12: Exclude generated Mermaid/Typst titles, guidance, disclosure summaries, and
    // technical error messages from Find while leaving the original `.mermaid-error-source` /
    // `.typst-error-source` searchable once.
    errNode.querySelectorAll(
        '.mermaid-error-title, .mermaid-error-guidance, .mermaid-error-details > summary, .mermaid-error-message, ' +
        '.typst-error-title, .typst-error-guidance, .typst-error-details > summary, .typst-error-message'
    ).forEach(el => markRendererOwned(el, 'diagnostic-notice'));
}

export async function renderMermaidDiagrams(
    roots: readonly Element[],
    outputDiv: HTMLElement,
    mermaidTheme: 'dark' | 'default',
    protectSelection: boolean,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    onDiagramMounted?: (el: Element) => void,
    options?: { onlyRegisteredHosts?: boolean; signal?: AbortSignal; timeoutMs?: number }
): Promise<void> {
    // When invoked from the Markdown render pipeline (`onlyRegisteredHosts: true`), process ONLY
    // fenced Mermaid hosts registered during conversion so raw HTML `<div class="mermaid">`
    // elements behave identically across fresh and Follow renders (W22-06).
    const allMermaidDivs = queryRoots(roots, '.mermaid');
    const mermaidDivs = options?.onlyRegisteredHosts
        ? allMermaidDivs.filter(div => originalDiagramSource(div)?.language === 'mermaid')
        : allMermaidDivs;
    if (mermaidDivs.length === 0) return;

    const signal = options?.signal;
    const totalBudgetMs = options?.timeoutMs ?? defaultMermaidTimeoutMs;
    let deadlineAt = Date.now() + Math.max(1, totalBudgetMs);
    const extendMermaidDeadline = (pausedMs: number) => { deadlineAt += pausedMs; };
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) return;

    try {
        if (!mermaidInstance) {
            const remainingLoadMs = deadlineAt - Date.now();
            const mermaidModule = await raceWithMermaidDeadline(
                () => import('mermaid'),
                isStillActive,
                signal,
                remainingLoadMs
            );
            if (!isStillActive()) return;
            mermaidInstance = mermaidModule.default;
        }
        const mermaid = mermaidInstance;
        if (mermaidCurrentTheme !== mermaidTheme) {
            mermaid.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true, maxTextSize: MERMAID_MAX_TEXT_SIZE });
            mermaidCurrentTheme = mermaidTheme;
        }

        let katexCssFailed = false;
        const needsKatex = mermaidDivs.some(div => (originalDiagramSource(div)?.source ?? div.textContent ?? '').includes('$$'));
        if (needsKatex) {
            const loadKatexCss = mermaidKatexLoaderForTesting ?? (() => import('katex/dist/katex.min.css'));
            const loadFonts = mermaidFontPreloaderForTesting ?? preloadBundledWebFonts;
            try {
                await raceWithMermaidDeadline(
                    loadKatexCss,
                    isStillActive,
                    signal,
                    deadlineAt - Date.now()
                );
                if (!isStillActive()) return;
                // Best-effort cache of bundled KaTeX WOFF2 fonts for standalone SVG/sync HTML exports (W22-19, W22-20).
                // Cap font preloading to a bounded sub-budget so it never starves Mermaid SVG rendering (R56 F-01).
                const fontBudgetMs = Math.min(Math.floor(Math.max(0, deadlineAt - Date.now()) / 4), 2000);
                if (fontBudgetMs > 0) {
                    await raceWithMermaidDeadline(
                        () => loadFonts(fontBudgetMs).catch(() => false),
                        isStillActive,
                        signal,
                        fontBudgetMs
                    ).catch(fontErr => {
                        if (fontErr instanceof MermaidCancelledError || !isStillActive()) throw fontErr;
                        return false;
                    });
                }
                if (!isStillActive()) return;
            } catch (katexErr) {
                if (katexErr instanceof MermaidCancelledError || !isStillActive()) return;
                logToSwift('JS Error loading katex stylesheet for mermaid');
                if (!isStillActive()) return;
                katexCssFailed = true;
            }
        }

        // Collect existing document IDs & heading slugs so Mermaid's internal `<svg id>` and
        // nested SVG IDs never collide with a Markdown heading fragment or explicit anchor (W20-13, W21-06).
        const focusDialogForMermaid = document.querySelector('body > section#diagram-focus[role="dialog"]');
        const usedIds = collectReservedDocumentIds(focusDialogForMermaid ? [outputDiv, focusDialogForMermaid] : [outputDiv]);
        const allocateMermaidSvgId = (base: string): string => {
            let candidate = `${base}-svg`;
            let suffix = 1;
            while (usedIds.has(candidate) || document.getElementById(candidate)) {
                candidate = `${base}-svg-${++suffix}`;
            }
            return candidate;
        };

        for (const div of mermaidDivs) {
            if (!isStillActive()) return;
            const stored = originalDiagramSource(div);
            const code = stored?.source ?? (div.textContent || '');
            rememberDiagramSource(div, 'mermaid', code);
            const targetHost = div as HTMLElement;
            if (katexCssFailed && code.includes('$$')) {
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(() => [targetHost], isStillActive, extendMermaidDeadline)) return;
                if (!isStillActive() || !div.isConnected) continue;
                div.classList.add('mermaid-error', 'module-load-error');
                markRendererOwned(div, 'error-node');
                continue;
            }
            const processedCode = preprocessMermaidNewlines(
                preprocessMermaidGanttTaskColons(code)
            );
            const baseId = div.getAttribute('data-mermaid-render-id') || div.id || `flux-mermaid-${++mermaidRenderCounter}`;
            const svgRenderId = allocateMermaidSvgId(baseId);
            try {
                const remainingMs = deadlineAt - Date.now();
                if (remainingMs <= 0) {
                    throw new MermaidTimeoutError(`Mermaid render timed out after ${Math.round(totalBudgetMs)}ms`);
                }
                const { svg } = await raceWithMermaidDeadline(
                    () => mermaid.render(svgRenderId, processedCode),
                    isStillActive,
                    signal,
                    remainingMs
                );
                if (!isStillActive()) return;
                const sanitized = sanitizeDiagramHTML(svg);
                const verifyTemplate = document.createElement('template');
                verifyTemplate.innerHTML = sanitized;
                if (!verifyTemplate.content.querySelector('svg')) {
                    throw new Error('Mermaid returned no SVG');
                }
                if (isMermaidTextLimitFallbackSVG(verifyTemplate.content, processedCode)) {
                    if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(() => [targetHost], isStillActive, extendMermaidDeadline)) return;
                    if (!isStillActive() || !div.isConnected) continue;
                    logToSwift('JS Mermaid text size limit exceeded');
                    const lbl = rendererLabels();
                    div.innerHTML = `<div class="mermaid-error mermaid-size-limit-error">
                        <div class="mermaid-error-title">${lbl.mermaidSizeLimitError}</div>
                        <p class="mermaid-error-guidance">${escapeHtml(lbl.mermaidSizeLimitGuidance)}</p>
                        <details class="mermaid-error-details"><summary>${lbl.showSourceCode}</summary>
                        <pre class="mermaid-error-source">${escapeHtml(code)}</pre></details>
                    </div>`;
                    syncAuthoredSecondaryAnchor(div);
                    const errNode = div.querySelector('.mermaid-error');
                    if (errNode) {
                        copySourceRange(div, errNode);
                        markRendererOwned(errNode, 'error-node');
                        markDiagramErrorChromeAsDiagnostic(errNode);
                    }
                    continue;
                }
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(() => [targetHost], isStillActive, extendMermaidDeadline)) return;
                if (!isStillActive() || !div.isConnected) continue;
                ensureUniqueSvgIds(verifyTemplate.content, usedIds, svgRenderId);
                div.innerHTML = verifyTemplate.innerHTML;
                syncAuthoredSecondaryAnchor(div);
                markOwnedMermaidKatexErrors(div, code);
                onDiagramMounted?.(div);
            } catch (renderErr: unknown) {
                if (renderErr instanceof MermaidCancelledError || !isStillActive()) return;
                // Preserve live Quick Look selection/copy on this diagram host even on Mermaid error replacement (W8-12, W23-06).
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(() => [targetHost], isStillActive, extendMermaidDeadline)) return;
                if (!isStillActive() || !div.isConnected) continue;
                const isTimeout = renderErr instanceof MermaidTimeoutError;
                const errorMessage = renderErr instanceof Error ? renderErr.message : String(renderErr);
                const isSyntax = !isTimeout && isMermaidSyntaxFailureMessage(errorMessage);
                logToSwift(isTimeout ? 'JS Mermaid render timed out' : 'JS Mermaid render error');
                const lbl = rendererLabels();
                const titleText = isTimeout
                    ? lbl.mermaidTimeoutError
                    : (isSyntax ? lbl.mermaidSyntaxError : lbl.mermaidRenderError);
                const guidanceText = isTimeout
                    ? lbl.mermaidTimeoutGuidance
                    : (isSyntax ? lbl.mermaidErrorGuidance : lbl.mermaidRenderErrorGuidance);
                const extraClass = isTimeout ? ' mermaid-timeout-error' : '';
                const failureAttr = isTimeout ? ' data-mermaid-failure="timeout"' : '';
                div.innerHTML = `<div class="mermaid-error${extraClass}"${failureAttr}>
                    <div class="mermaid-error-title">${escapeHtml(titleText)}</div>
                    <p class="mermaid-error-guidance">${escapeHtml(guidanceText)}</p>
                    <details class="mermaid-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>
                    <pre class="mermaid-error-message">${escapeHtml(errorMessage)}</pre>
                    <pre class="mermaid-error-source">${escapeHtml(code)}</pre></details>
                </div>`;
                // R45 F-11: Preserve inner authored `<code id="...">` anchor on syntax errors just
                // like the success and size-limit branches so fragment links still reach the error.
                syncAuthoredSecondaryAnchor(div);
                const errNode = div.querySelector('.mermaid-error');
                if (errNode) {
                    copySourceRange(div, errNode);
                    markRendererOwned(errNode, 'error-node');
                    markDiagramErrorChromeAsDiagnostic(errNode);
                }
            }
        }
    } catch (err: unknown) {
        if (err instanceof MermaidCancelledError || !isStillActive()) return;
        logToSwift('JS Error loading/running mermaid');
        if (!isStillActive()) return;
        if (protectSelection && !await waitForSafeTargetsCommit(
            () => mermaidDivs.filter((block): block is HTMLElement => block instanceof HTMLElement && block.isConnected && !block.querySelector('svg')),
            isStillActive
        )) return;
        if (isStillActive()) {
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
    abortSignal?: AbortSignal,
    overrideLoader?: unknown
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
    const loader = overrideLoader ?? (typeof vegaLoaderFactory === 'function' && abortSignal
        ? vegaLoaderFactory({ http: { signal: abortSignal } })
        : undefined);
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
    timeoutMs = defaultVegaTimeoutMs,
    sharedLoader?: VegaRenderLoaderSession
): Promise<string> {
    if (signal?.aborted) throw new VegaAbortedError();
    const localController = !sharedLoader && typeof AbortController === 'function' ? new AbortController() : null;
    const monitored = createMonitoredVegaView(vegaModule, runtime, localController?.signal, sharedLoader?.loader);
    const view = monitored.view;
    let finalized = false;
    const finalizeOnce = () => {
        if (finalized) return;
        finalized = true;
        sharedLoader?.abort();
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
                    reject(new VegaTimeoutError('Vega rendering timed out'));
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

function raceWithVegaDeadline<T>(
    operation: () => Promise<T>,
    isCurrent: () => boolean,
    signal: AbortSignal | undefined,
    timeoutMs: number,
    timeoutMessage = 'Vega rendering timed out'
): Promise<T> {
    if (!isCurrent() || signal?.aborted) {
        return Promise.reject(new VegaAbortedError());
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return Promise.reject(new VegaTimeoutError(timeoutMessage));
    }
    let opPromise: Promise<T>;
    try {
        opPromise = Promise.resolve(operation());
    } catch (err) {
        return Promise.reject(err);
    }
    opPromise.catch(() => {});

    let timer: ReturnType<typeof setTimeout> | undefined;
    let livenessPoll: ReturnType<typeof setInterval> | undefined;
    let onAbort: (() => void) | undefined;

    const cleanup = () => {
        if (timer !== undefined) { clearTimeout(timer); timer = undefined; }
        if (livenessPoll !== undefined) { clearInterval(livenessPoll); livenessPoll = undefined; }
        if (onAbort && signal) { signal.removeEventListener('abort', onAbort); onAbort = undefined; }
    };

    const guardPromise = new Promise<never>((_, reject) => {
        if (signal) {
            onAbort = () => {
                cleanup();
                reject(new VegaAbortedError());
            };
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(() => {
            cleanup();
            reject(new VegaTimeoutError(timeoutMessage));
        }, timeoutMs);
        livenessPoll = setInterval(() => {
            if (!isCurrent() || signal?.aborted) {
                cleanup();
                reject(new VegaAbortedError());
            }
        }, 25);
    });

    return Promise.race([opPromise, guardPromise]).then(
        val => {
            cleanup();
            if (!isCurrent() || signal?.aborted) throw new VegaAbortedError();
            return val;
        },
        err => {
            cleanup();
            throw err;
        }
    );
}

export async function renderVegaDiagrams(
    roots: readonly Element[],
    theme: string,
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    outputDiv?: HTMLElement,
    protectSelection = false,
    onDiagramMounted?: (el: Element) => void,
    options?: {
        signal?: AbortSignal;
        timeoutMs?: number;
        loadVega?: () => Promise<typeof import('vega')>;
        loadVegaLite?: () => Promise<typeof import('vega-lite')>;
    }
): Promise<void> {
    const vegaBlocks = queryRoots(roots, 'pre.hljs > code.language-vega, pre.hljs > code.language-vega-lite').filter(block => {
        const pre = block.parentElement;
        return !!pre && soleCodeChild(pre) === block && !isExplicitlyHiddenDiagramSource(pre, block, outputDiv);
    });
    if (vegaBlocks.length === 0) return;
    const signal = options?.signal;
    const totalBudgetMs = options?.timeoutMs ?? defaultVegaTimeoutMs;
    let stageDeadline = Date.now() + Math.max(1, totalBudgetMs);
    const extendVegaDeadline = (pausedMs: number) => { stageDeadline += pausedMs; };
    const loadVega = options?.loadVega ?? (() => import('vega'));
    const loadVegaLite = options?.loadVegaLite ?? (() => import('vega-lite'));

    const needsVegaLite = vegaBlocks.some(block => block.classList.contains('language-vega-lite'));
    let vegaModule: typeof import('vega') | null = null;
    let vegaLiteModule: typeof import('vega-lite') | null = null;

    // R55 W-02: Bound both Vega/Vega-Lite dynamic imports and all blocks under one shared
    // stage deadline so stalled imports or multi-chart batches cannot multiply timeouts.
    try {
        vegaModule = await raceWithVegaDeadline(
            loadVega,
            isCurrent,
            signal,
            stageDeadline - Date.now(),
            'Vega module load timed out'
        );
        if (!isCurrent() || signal?.aborted) return;
    } catch (err) {
        if (err instanceof VegaAbortedError || !isCurrent() || signal?.aborted) return;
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
            vegaLiteModule = await raceWithVegaDeadline(
                loadVegaLite,
                isCurrent,
                signal,
                stageDeadline - Date.now(),
                'Vega-Lite module load timed out'
            );
            if (!isCurrent() || signal?.aborted) return;
        } catch (err) {
            if (err instanceof VegaAbortedError || !isCurrent() || signal?.aborted) return;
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

    const reservedVegaIds = outputDiv ? collectReservedDocumentIds([outputDiv]) : collectReservedDocumentIds(roots);
    for (const block of vegaBlocks) {
        if (!isCurrent() || signal?.aborted) return;
        const pre = block.parentElement;
        if (!pre || !pre.isConnected) continue;
        const isVegaLite = block.classList.contains('language-vega-lite');
        if (isVegaLite && !vegaLiteModule) continue;
        const src = extractCodeElementText(block);
        try {
            const remainingForBlock = stageDeadline - Date.now();
            if (remainingForBlock <= 0) {
                throw new VegaTimeoutError('Vega rendering timed out');
            }
            const rawSpec = JSON.parse(src);
            const isDark = theme === 'dark';
            let sharedLoader = createSharedVegaLoaderSession(vegaModule!, signal);
            let authorBg: VegaBackgroundPolicy;
            let svgStr: string;
            try {
                const probeBudgetMs = Math.min(Math.floor(remainingForBlock / 2), 2000);
                authorBg = probeBudgetMs > 0
                    ? await resolveEffectiveVegaBackgroundPolicy(
                        rawSpec,
                        isVegaLite,
                        vegaModule!,
                        vegaLiteModule,
                        isDark,
                        signal,
                        probeBudgetMs,
                        sharedLoader
                    )
                    : analyzeVegaAuthorBackground(rawSpec, isDark);
                if (!isCurrent() || signal?.aborted) return;
                const remainingForSvg = stageDeadline - Date.now();
                if (remainingForSvg <= 0) {
                    throw new VegaTimeoutError('Vega rendering timed out');
                }
                if (sharedLoader?.isAborted()) {
                    sharedLoader = createSharedVegaLoaderSession(vegaModule!, signal);
                }
                const compiledInput = isVegaLite ? prepareVegaLiteSpecForTheme(rawSpec, isDark, authorBg) : rawSpec;
                const vegaSpec = isVegaLite ? vegaLiteModule!.compile(compiledInput as never).spec : rawSpec;
                applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
                const runtime = vegaModule!.parse(vegaSpec);
                svgStr = await renderMonitoredVegaSVG(vegaModule!, runtime, signal, remainingForSvg, sharedLoader);
            } finally {
                sharedLoader?.abort();
            }
            if (!isCurrent() || signal?.aborted) return;
            if (protectSelection && outputDiv && !await waitForSafeTargetsCommitExcludingBudget(() => [pre as HTMLElement], () => isCurrent() && !signal?.aborted, extendVegaDeadline)) return;
            if (!isCurrent() || signal?.aborted) return;
            if (!pre.isConnected) continue;
            const wrapper = document.createElement('div');
            wrapper.className = 'vega-diagram';
            wrapper.setAttribute('data-vega-kind', isVegaLite ? 'vega-lite' : 'vega');
            if (authorBg.needsDarkPrintBackdrop) {
                wrapper.setAttribute('data-vega-dark-backdrop', 'true');
            }
            rememberDiagramSource(wrapper, isVegaLite ? 'vega-lite' : 'vega', src);
            // Remap any Vega-generated SVG IDs (e.g. `clip1`, `clip2`) against surviving document
            // heading/anchor IDs and earlier staged diagrams before mounting (W29-14).
            const vegaTemplate = document.createElement('template');
            vegaTemplate.innerHTML = sanitizeDiagramHTML(svgStr);
            if (!vegaTemplate.content.querySelector('svg')) {
                throw new Error('Vega returned no SVG');
            }
            ensureUniqueSvgIds(vegaTemplate.content, reservedVegaIds, `flux-vega-${++vegaRenderCounter}`);
            wrapper.appendChild(vegaTemplate.content);
            transferAuthoredDiagramAttributes(pre, block, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (err instanceof VegaAbortedError || !isCurrent() || signal?.aborted) return;
            if (protectSelection && outputDiv && !await waitForSafeTargetsCommitExcludingBudget(() => [pre as HTMLElement], () => isCurrent() && !signal?.aborted, extendVegaDeadline)) return;
            if (!isCurrent() || signal?.aborted || !pre.isConnected) continue;
            const isTimeout = err instanceof VegaTimeoutError;
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(isTimeout ? '[Vega] Render timed out' : '[Vega] Render error');
            const lbl = rendererLabels();
            const errDiv = document.createElement('div');
            errDiv.className = isTimeout ? 'vega-error vega-timeout-error' : 'vega-error';
            if (isTimeout) errDiv.setAttribute('data-vega-failure', 'timeout');
            errDiv.innerHTML = `<div class="vega-error-title">${escapeHtml(isTimeout ? lbl.vegaTimeoutError : lbl.vegaError)}</div>` +
                `<p class="vega-error-guidance">${escapeHtml(isTimeout ? lbl.vegaTimeoutGuidance : lbl.vegaErrorGuidance)}</p>` +
                `<details class="vega-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>` +
                `<pre class="vega-error-message">${escapeHtml(msg)}</pre></details>`;
            copySourceRange(pre, errDiv);
            markRendererOwned(errDiv, 'error-node');
            markRendererOwned(errDiv, 'diagnostic-notice');
            pre.insertAdjacentElement('afterend', errDiv);
        }
    }
}

export type ThemeRefreshOutcome = 'committed' | 'stale' | 'failed';

const themeRefreshErrorNodes = new WeakMap<HTMLElement, HTMLElement>();

/**
 * Marks genuine Mermaid-produced KaTeX math parse errors as renderer-owned while ignoring
 * author-defined Mermaid SVG classes (e.g. `classDef katex-error fill:#f88; class A katex-error`, F-03).
 * Real KaTeX errors inside Mermaid are HTML `<span>` nodes rendered inside `<foreignObject>`.
 */
function markOwnedMermaidKatexErrors(container: ParentNode, code: string): void {
    for (const el of Array.from(container.querySelectorAll('.katex-error'))) {
        if (el.namespaceURI !== 'http://www.w3.org/1999/xhtml' || el.localName !== 'span') continue;
        if (!el.closest('foreignObject')) continue;
        const title = (el.getAttribute('title') || '').trim();
        // Genuine KaTeX errors in real Mermaid always come from `$$` labels and carry a ParseError
        // title, while unit-test mocks inject `<foreignObject><span class="katex-error">...</span></foreignObject>`.
        // Reject author-styled SVG elements and any non-error HTML span that has neither `$$` math
        // syntax nor a KaTeX error title when a real title is absent outside mock `<foreignObject>`.
        if (title && !/^ParseError\b|^KaTeX\b/i.test(title)) continue;
        if (!code.includes('$$') && el.closest('g.katex-error')) continue;
        markRendererOwned(el, 'error-node');
    }
}

function hasOwnedMermaidRenderError(div: HTMLElement): boolean {
    return Array.from(div.querySelectorAll('.mermaid-error')).some(
        el => isRendererOwned(el, 'error-node') && !el.classList.contains('diagram-theme-error')
    );
}

function clearThemeRefreshFailureNotice(host: HTMLElement): void {
    const tracked = themeRefreshErrorNodes.get(host);
    if (tracked && isRendererOwned(tracked, 'error-node')) {
        const parent = tracked.parentElement;
        if (parent && parent !== host && parent.classList.contains('error-feedback-region') && isRendererOwned(parent, 'ui-wrapper')) {
            parent.remove();
        } else {
            tracked.remove();
        }
    }
    themeRefreshErrorNodes.delete(host);
}

function attachThemeRefreshFailureNotice(
    host: HTMLElement,
    kind: 'mermaid' | 'vega',
    reason: 'timeout' | 'module' | 'error' = 'error'
): void {
    const cls = kind === 'mermaid' ? 'mermaid-error' : 'vega-error';
    const timeoutCls = kind === 'mermaid' ? 'mermaid-timeout-error' : 'vega-timeout-error';
    const failureAttr = kind === 'mermaid' ? 'data-mermaid-failure' : 'data-vega-failure';
    const tracked = themeRefreshErrorNodes.get(host);
    let notice = (tracked && host.contains(tracked) && isRendererOwned(tracked, 'error-node')) ? tracked : null;
    if (!notice) {
        notice = document.createElement('div');
        notice.className = `${cls} diagram-theme-error`;
        notice.setAttribute('role', 'status');
        copySourceRange(host, notice);
        markRendererOwned(notice, 'error-node');
        markRendererOwned(notice, 'diagnostic-notice');
        host.appendChild(notice);
    }
    // R63 W-F09: Preserve timeout and module-unavailable failure metadata on theme-refresh notices
    // (and clear stale flags when reusing an existing notice) so error-feedback offers Retry
    // instead of sending readers to edit valid source syntax.
    notice.classList.toggle(timeoutCls, reason === 'timeout');
    notice.classList.toggle('module-load-error', reason === 'module');
    if (reason === 'timeout') {
        notice.setAttribute(failureAttr, 'timeout');
    } else {
        notice.removeAttribute(failureAttr);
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
    options?: { protectSelection?: boolean; signal?: AbortSignal; vegaTimeoutMs?: number; mermaidTimeoutMs?: number }
): Promise<ThemeRefreshOutcome> {
    const mermaidTheme: 'dark' | 'default' = theme === 'dark' ? 'dark' : 'default';
    const signal = options?.signal;
    const protectSelection = options?.protectSelection === true;
    const vegaTimeoutMs = options?.vegaTimeoutMs ?? defaultVegaTimeoutMs;
    const mermaidTimeoutMs = options?.mermaidTimeoutMs ?? defaultMermaidTimeoutMs;
    const mermaidDeadlineAt = Date.now() + Math.max(1, mermaidTimeoutMs);
    const stillActive = () => isCurrent() && !signal?.aborted;
    // Also check a focused diagram host moved out of `#markdown-preview` into the real focus dialog.
    const scopeRoots: Element[] = [outputDiv];
    const focusDialog = document.querySelector('body > section#diagram-focus[role="dialog"]');
    if (focusDialog) scopeRoots.push(focusDialog);

    const stagedMermaid: Array<{ div: HTMLElement; sanitized: string; code: string }> = [];
    const stagedVega: Array<{ div: HTMLElement; sanitized: string; needsDarkPrintBackdrop: boolean }> = [];
    const failedTargets: Array<{ div: HTMLElement; kind: 'mermaid' | 'vega'; reason: 'timeout' | 'module' | 'error' }> = [];

    const mermaidDivs = queryRoots(scopeRoots, '.mermaid')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !hasOwnedMermaidRenderError(div) && !!originalDiagramSource(div));
    if (mermaidDivs.length > 0) {
        try {
            if (!mermaidInstance) {
                const mermaidModule = await raceWithMermaidDeadline(
                    () => import('mermaid'),
                    stillActive,
                    signal,
                    mermaidDeadlineAt - Date.now()
                );
                if (!stillActive()) return 'stale';
                mermaidInstance = mermaidModule.default;
            }
            if (mermaidCurrentTheme !== mermaidTheme) {
                mermaidInstance.initialize({ startOnLoad: false, theme: mermaidTheme, suppressErrorRendering: true, maxTextSize: MERMAID_MAX_TEXT_SIZE });
                mermaidCurrentTheme = mermaidTheme;
            }
            // Retry KaTeX CSS if any Mermaid diagram in this batch needs `$$` math labels (W11-05).
            let katexCssFailureReason: 'timeout' | 'module' | null = null;
            const needsKatex = mermaidDivs.some(div => (originalDiagramSource(div)?.source || '').includes('$$'));
            if (needsKatex) {
                const loadKatexCss = mermaidKatexLoaderForTesting ?? (() => import('katex/dist/katex.min.css'));
                const loadFonts = mermaidFontPreloaderForTesting ?? preloadBundledWebFonts;
                try {
                    await raceWithMermaidDeadline(
                        loadKatexCss,
                        stillActive,
                        signal,
                        mermaidDeadlineAt - Date.now()
                    );
                    if (!stillActive()) return 'stale';
                    const fontBudgetMs = Math.min(Math.floor(Math.max(0, mermaidDeadlineAt - Date.now()) / 4), 2000);
                    if (fontBudgetMs > 0) {
                        await raceWithMermaidDeadline(
                            () => loadFonts(fontBudgetMs).catch(() => false),
                            stillActive,
                            signal,
                            fontBudgetMs
                        ).catch(fontErr => {
                            if (fontErr instanceof MermaidCancelledError || !stillActive()) throw fontErr;
                            return false;
                        });
                    }
                    if (!stillActive()) return 'stale';
                } catch (katexErr) {
                    if (katexErr instanceof MermaidCancelledError || !stillActive()) return 'stale';
                    logToSwift('JS Error loading katex stylesheet for mermaid');
                    if (!stillActive()) return 'stale';
                    katexCssFailureReason = katexErr instanceof MermaidTimeoutError ? 'timeout' : 'module';
                }
            }
            const reservedThemeIds = collectReservedDocumentIds(scopeRoots);
            for (const div of mermaidDivs) {
                if (!stillActive() || !div.isConnected) return 'stale';
                const code = originalDiagramSource(div)?.source || '';
                if (!code) continue;
                if (katexCssFailureReason && code.includes('$$')) {
                    failedTargets.push({ div, kind: 'mermaid', reason: katexCssFailureReason });
                    break;
                }
                const processedCode = preprocessMermaidNewlines(preprocessMermaidGanttTaskColons(code));
                // Use a fresh unique render ID that avoids all surviving document IDs, heading
                // slugs, and previously staged diagrams in this batch (W21-06).
                let freshRenderId = '';
                do {
                    freshRenderId = `mermaid-theme-${++mermaidRenderCounter}`;
                } while (reservedThemeIds.has(freshRenderId) || document.getElementById(freshRenderId));
                try {
                    const remainingMs = mermaidDeadlineAt - Date.now();
                    if (remainingMs <= 0) {
                        throw new MermaidTimeoutError(`Mermaid theme refresh timed out after ${Math.round(mermaidTimeoutMs)}ms`);
                    }
                    const activeMermaid = mermaidInstance;
                    const { svg } = await raceWithMermaidDeadline(
                        () => activeMermaid.render(freshRenderId, processedCode),
                        stillActive,
                        signal,
                        remainingMs
                    );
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
                    ensureUniqueSvgIds(verifyTemplate.content, reservedThemeIds, freshRenderId);
                    stagedMermaid.push({ div, sanitized: verifyTemplate.innerHTML, code });
                } catch (err: unknown) {
                    if (err instanceof MermaidCancelledError || !stillActive()) return 'stale';
                    const reason: 'timeout' | 'error' = err instanceof MermaidTimeoutError ? 'timeout' : 'error';
                    logToSwift('[Mermaid] Theme refresh failed; preserving previous batch');
                    failedTargets.push({ div, kind: 'mermaid', reason });
                    break;
                }
            }
        } catch (err: unknown) {
            if (err instanceof MermaidCancelledError || !stillActive()) return 'stale';
            const reason: 'timeout' | 'module' = err instanceof MermaidTimeoutError ? 'timeout' : 'module';
            logToSwift('[Mermaid] Theme refresh module unavailable; preserving previous batch');
            failedTargets.push({ div: mermaidDivs[0], kind: 'mermaid', reason });
        }
    }

    const vegaDivs = queryRoots(scopeRoots, '.vega-diagram')
        .filter((div): div is HTMLElement => div instanceof HTMLElement && !!originalDiagramSource(div));
    if (failedTargets.length === 0 && vegaDivs.length > 0) {
        const vegaThemeDeadline = Date.now() + Math.max(1, vegaTimeoutMs);
        try {
            const vegaModule = await raceWithVegaDeadline(
                () => import('vega'),
                stillActive,
                signal,
                vegaThemeDeadline - Date.now(),
                'Vega module load timed out'
            );
            if (!stillActive()) return 'stale';
            const needsVL = vegaDivs.some(d => (originalDiagramSource(d)?.language ?? d.getAttribute('data-vega-kind')) === 'vega-lite');
            const vegaLiteModule = needsVL
                ? await raceWithVegaDeadline(
                    () => import('vega-lite'),
                    stillActive,
                    signal,
                    vegaThemeDeadline - Date.now(),
                    'Vega-Lite module load timed out'
                )
                : null;
            if (!stillActive()) return 'stale';
            const isDark = theme === 'dark';
            const reservedVegaThemeIds = collectReservedDocumentIds(scopeRoots);
            for (const div of vegaDivs) {
                if (!stillActive() || !div.isConnected) return 'stale';
                const stored = originalDiagramSource(div);
                const src = stored?.source || '';
                if (!src) continue;
                const isVL = (stored?.language ?? div.getAttribute('data-vega-kind')) === 'vega-lite';
                try {
                    const remainingForDiv = vegaThemeDeadline - Date.now();
                    if (remainingForDiv <= 0) {
                        throw new VegaTimeoutError('Vega rendering timed out');
                    }
                    const rawSpec = JSON.parse(src);
                    let sharedLoader = createSharedVegaLoaderSession(vegaModule, signal);
                    let authorBg: VegaBackgroundPolicy;
                    let svgStr: string;
                    try {
                        const probeBudgetMs = Math.min(Math.floor(remainingForDiv / 2), 2000);
                        authorBg = probeBudgetMs > 0
                            ? await resolveEffectiveVegaBackgroundPolicy(
                                rawSpec,
                                isVL,
                                vegaModule,
                                vegaLiteModule,
                                isDark,
                                signal,
                                probeBudgetMs,
                                sharedLoader
                            )
                            : analyzeVegaAuthorBackground(rawSpec, isDark);
                        if (!stillActive() || !div.isConnected) return 'stale';
                        const remainingForSvg = vegaThemeDeadline - Date.now();
                        if (remainingForSvg <= 0) {
                            throw new VegaTimeoutError('Vega rendering timed out');
                        }
                        if (sharedLoader?.isAborted()) {
                            sharedLoader = createSharedVegaLoaderSession(vegaModule, signal);
                        }
                        const compiledInput = isVL ? prepareVegaLiteSpecForTheme(rawSpec, isDark, authorBg) : rawSpec;
                        const vegaSpec = isVL && vegaLiteModule ? vegaLiteModule.compile(compiledInput as never).spec : rawSpec;
                        applyVegaThemeConfig(vegaSpec as Record<string, unknown>, isDark, authorBg);
                        const runtime = vegaModule.parse(vegaSpec);
                        svgStr = await renderMonitoredVegaSVG(vegaModule, runtime, signal, remainingForSvg, sharedLoader);
                    } finally {
                        sharedLoader?.abort();
                    }
                    if (!stillActive() || !div.isConnected) return 'stale';
                    const sanitized = sanitizeDiagramHTML(svgStr);
                    const verifyTemplate = document.createElement('template');
                    verifyTemplate.innerHTML = sanitized;
                    if (!verifyTemplate.content.querySelector('svg')) {
                        throw new Error('Vega returned no SVG');
                    }
                    ensureUniqueSvgIds(verifyTemplate.content, reservedVegaThemeIds, `flux-vega-theme-${++vegaRenderCounter}`);
                    stagedVega.push({ div, sanitized: verifyTemplate.innerHTML, needsDarkPrintBackdrop: authorBg.needsDarkPrintBackdrop });
                } catch (err) {
                    if (err instanceof VegaAbortedError || !stillActive()) return 'stale';
                    const reason: 'timeout' | 'error' = err instanceof VegaTimeoutError ? 'timeout' : 'error';
                    logToSwift('[Vega] Theme refresh failed; preserving previous batch');
                    failedTargets.push({ div, kind: 'vega', reason });
                    break;
                }
            }
        } catch (err) {
            if (err instanceof VegaAbortedError || !stillActive()) return 'stale';
            const reason: 'timeout' | 'module' = err instanceof VegaTimeoutError ? 'timeout' : 'module';
            logToSwift('[Vega] Theme refresh module unavailable; preserving previous batch');
            failedTargets.push({ div: vegaDivs[0], kind: 'vega', reason });
        }
    }

    if (!stillActive()) return 'stale';

    if (failedTargets.length > 0) {
        for (const { div, kind, reason } of failedTargets) {
            if (div.isConnected) attachThemeRefreshFailureNotice(div, kind, reason);
        }
        return 'failed';
    }

    // Protect live Quick Look selections and pending copy receipts ONLY on the staged diagram
    // subtrees being replaced (both in preview and in #diagram-focus), checking all live targets
    // atomically per poll so unrelated text selections never stall theme refresh/export and a
    // selection moving from Focus to preview cannot be lost mid-wait (W11-08, W22-11, W22-12).
    const allStagedHosts: HTMLElement[] = [
        ...stagedMermaid.map(entry => entry.div),
        ...stagedVega.map(entry => entry.div),
    ];
    if (protectSelection && allStagedHosts.length > 0) {
        if (!await waitForSafeTargetsCommit(() => allStagedHosts, stillActive)) return 'stale';
        if (!stillActive()) return 'stale';
    }

    // In non-deferred contexts (App preview and Diagram Focus), preserve any intersecting text
    // selection (including backward direction) across the atomic SVG swap without delaying on
    // unrelated prose selections (W23-07).
    let restoreIntersectingSelection: (() => boolean) | null = null;
    if (allStagedHosts.length > 0) {
        const liveSel = window.getSelection();
        if (liveSel && liveSel.rangeCount > 0 && !liveSel.isCollapsed && liveSel.anchorNode && liveSel.focusNode) {
            const range = liveSel.getRangeAt(0);
            const containingHost = allStagedHosts.find(
                host => host.isConnected && host.contains(liveSel.anchorNode) && host.contains(liveSel.focusNode)
            );
            if (containingHost) {
                restoreIntersectingSelection = captureContainerSelectionRestore(containingHost, liveSel);
            } else if (
                outputDiv.contains(liveSel.anchorNode) &&
                outputDiv.contains(liveSel.focusNode) &&
                allStagedHosts.some(host => host.isConnected && range.intersectsNode(host))
            ) {
                restoreIntersectingSelection = captureRootSelectionRestore(outputDiv);
            }
        }
    }

    // Publish all staged Mermaid and Vega SVGs synchronously in one atomic commit.
    for (const { div, sanitized, code } of stagedMermaid) {
        if (!div.isConnected) continue;
        clearThemeRefreshFailureNotice(div);
        // Clear any initial host-level module-load failure & ownership on verified retry (W11-05).
        div.classList.remove('mermaid-error', 'module-load-error');
        unmarkRendererOwned(div, 'error-node');
        const viewport = div.querySelector<HTMLElement>('.mermaid-viewport');
        if (viewport) {
            viewport.innerHTML = sanitized;
            syncAuthoredSecondaryAnchor(div);
            markOwnedMermaidKatexErrors(viewport, code);
            const newSvg = viewport.querySelector('svg');
            if (newSvg) rebindMermaidSVG(div, newSvg, { deferLayout: true });
        } else {
            div.innerHTML = sanitized;
            syncAuthoredSecondaryAnchor(div);
            markOwnedMermaidKatexErrors(div, code);
            ensureMermaidLayoutHost(outputDiv, div, { deferLayout: true });
        }
        onDiagramMounted?.(div);
        // Re-sync exportability AFTER `onDiagramMounted` rewrites/inlines any `<image>` hrefs (W24-13).
        syncMermaidExportAvailability(div);
    }
    if (stagedMermaid.length > 0) {
        relayoutMermaidRoot(outputDiv);
    }
    for (const { div, sanitized, needsDarkPrintBackdrop } of stagedVega) {
        if (!div.isConnected) continue;
        clearThemeRefreshFailureNotice(div);
        if (needsDarkPrintBackdrop) div.setAttribute('data-vega-dark-backdrop', 'true');
        else div.removeAttribute('data-vega-dark-backdrop');
        div.innerHTML = sanitized;
        syncAuthoredSecondaryAnchor(div);
        onDiagramMounted?.(div);
    }
    restoreIntersectingSelection?.();
    return 'committed';
}

interface GraphvizDotToken {
    kind: 'ident' | 'quoted' | 'html' | 'punct' | 'edgeop';
    value: string;
    raw?: string;
}

/**
 * Analyzes Graphviz DOT image references, separating all candidate registrations (`candidateRefs`)
 * from effective required images (`requiredRefs`) after evaluating node/edge/graph defaults,
 * lexical subgraph scopes, and explicit overrides such as `a [image=""]` (R46 F-03, R47 F-01,
 * R60 W-F04/W-F05, R61 W-F07/W-F08).
 */
export function analyzeGraphvizImageRefs(src: string): { candidateRefs: string[]; requiredRefs: string[] } {
    const candidateRefs = new Set<string>();
    const len = src.length;
    const decodeXmlEntitiesOnce = (raw: string): string =>
        raw.replace(/&(?:#x([0-9a-fA-F]+)|#([0-9]+)|(amp|lt|gt|quot|apos));/gi, (match, hex, dec, named) => {
            if (hex) {
                const cp = parseInt(hex, 16);
                return Number.isFinite(cp) && cp > 0 && cp <= 0x10FFFF ? String.fromCodePoint(cp) : match;
            }
            if (dec) {
                const cp = parseInt(dec, 10);
                return Number.isFinite(cp) && cp > 0 && cp <= 0x10FFFF ? String.fromCodePoint(cp) : match;
            }
            switch ((named as string).toLowerCase()) {
                case 'amp': return '&';
                case 'lt': return '<';
                case 'gt': return '>';
                case 'quot': return '"';
                case 'apos': return "'";
                default: return match;
            }
        });

    // R60 W-F04: Strip XML comments/CDATA inside HTML-like labels, honor attribute quotes only
    // inside tags, and decode XML entities once on `<IMG SRC="...">` values.
    const extractHtmlLabelImageRefs = (html: string): string[] => {
        const found: string[] = [];
        const inner = html.length >= 2 && html[0] === '<' && html[html.length - 1] === '>'
            ? html.slice(1, -1)
            : html;
        let idx = 0;
        const innerLen = inner.length;
        while (idx < innerLen) {
            const lt = inner.indexOf('<', idx);
            if (lt < 0) break;
            if (inner.startsWith('<!--', lt)) {
                const endComment = inner.indexOf('-->', lt + 4);
                idx = endComment < 0 ? innerLen : endComment + 3;
                continue;
            }
            if (inner.startsWith('<![CDATA[', lt)) {
                const endCdata = inner.indexOf(']]>', lt + 9);
                idx = endCdata < 0 ? innerLen : endCdata + 3;
                continue;
            }
            let tagEnd = lt + 1;
            let attrQuote: '"' | "'" | '' = '';
            while (tagEnd < innerLen) {
                const c = inner[tagEnd];
                if (attrQuote) {
                    if (c === attrQuote) attrQuote = '';
                } else if (c === '"' || c === "'") {
                    attrQuote = c;
                } else if (c === '>') {
                    break;
                }
                tagEnd++;
            }
            const tagBody = inner.slice(lt + 1, tagEnd);
            if (/^img(?=[\s/>]|$)/i.test(tagBody)) {
                const attrRe = /(?:^|[\s/])src\s*=\s*(?:"([^"]*)"|'([^']*)')/gi;
                let am: RegExpExecArray | null;
                while ((am = attrRe.exec(tagBody)) !== null) {
                    const rawVal = am[1] ?? am[2] ?? '';
                    const decoded = decodeXmlEntitiesOnce(rawVal);
                    if (decoded.trim()) {
                        found.push(decoded);
                        candidateRefs.add(decoded);
                    }
                }
            }
            idx = tagEnd < innerLen ? tagEnd + 1 : innerLen;
        }
        return found;
    };

    const skipWsAndComments = (pos: number, lineStart: boolean): { pos: number; atLineStart: boolean } => {
        let i = pos;
        let atStart = lineStart;
        while (i < len) {
            const ch = src[i];
            if (ch === '\n' || ch === '\r') {
                atStart = true;
                i++;
                continue;
            }
            if (ch === ' ' || ch === '\t' || ch === '\f' || ch === '\v') {
                i++;
                continue;
            }
            if (atStart && ch === '#') {
                while (i < len && src[i] !== '\n' && src[i] !== '\r') i++;
                continue;
            }
            if (ch === '/' && src[i + 1] === '/') {
                atStart = false;
                while (i < len && src[i] !== '\n' && src[i] !== '\r') i++;
                continue;
            }
            if (ch === '/' && src[i + 1] === '*') {
                atStart = false;
                i += 2;
                while (i + 1 < len && !(src[i] === '*' && src[i + 1] === '/')) i++;
                i = Math.min(len, i + 2);
                continue;
            }
            break;
        }
        return { pos: i, atLineStart: atStart };
    };

    // R61 W-F07 & R62 W-F01: Splice DOT escaped line continuations (`\\\n` / `\\\r\n` / `\\\r`)
    // and decode ONLY `\"` -> `"` inside quoted strings; per Graphviz DOT lexer semantics, all
    // other backslashes (including `\\` and `\l` in paths like `assets\logo.svg`) stay verbatim.
    const readQuotedString = (start: number): { value: string; nextPos: number } => {
        let i = start + 1;
        let out = '';
        while (i < len) {
            const sc = src[i];
            if (sc === '\\' && i + 1 < len) {
                const nextCh = src[i + 1];
                if (nextCh === '\n') {
                    i += 2;
                    continue;
                }
                if (nextCh === '\r') {
                    i += (i + 2 < len && src[i + 2] === '\n') ? 3 : 2;
                    continue;
                }
                if (nextCh === '"') {
                    out += '"';
                    i += 2;
                    continue;
                }
                out += sc + nextCh;
                i += 2;
                continue;
            }
            i++;
            if (sc === '"') break;
            out += sc;
        }
        return { value: out, nextPos: i };
    };

    const readConcatenatedQuotedString = (start: number): { value: string; nextPos: number } => {
        const first = readQuotedString(start);
        let combined = first.value;
        let cur = first.nextPos;
        while (true) {
            const ws = skipWsAndComments(cur, false);
            if (ws.pos >= len || src[ws.pos] !== '+') break;
            const afterPlus = skipWsAndComments(ws.pos + 1, false);
            if (afterPlus.pos >= len || src[afterPlus.pos] !== '"') break;
            const part = readQuotedString(afterPlus.pos);
            combined += part.value;
            cur = part.nextPos;
        }
        return { value: combined, nextPos: cur };
    };

    const readHtmlLikeString = (start: number): { html: string; nextPos: number } => {
        let i = start + 1;
        let depth = 1;
        let inTag = false;
        let inQuote: '"' | "'" | '' = '';
        while (i < len && depth > 0) {
            if (!inTag) {
                if (src.startsWith('<!--', i)) {
                    const endComment = src.indexOf('-->', i + 4);
                    i = endComment < 0 ? len : endComment + 3;
                    continue;
                }
                if (src.startsWith('<![CDATA[', i)) {
                    const endCdata = src.indexOf(']]>', i + 9);
                    i = endCdata < 0 ? len : endCdata + 3;
                    continue;
                }
                const hc = src[i];
                if (hc === '<') {
                    depth++;
                    if (i + 1 < len && /[A-Za-z/?!]/.test(src[i + 1])) {
                        inTag = true;
                    }
                } else if (hc === '>') {
                    depth--;
                }
                i++;
                continue;
            }
            const hc = src[i];
            if (inQuote) {
                if (hc === inQuote) inQuote = '';
                i++;
                continue;
            }
            if (hc === '"' || hc === "'") {
                inQuote = hc;
                i++;
                continue;
            }
            if (hc === '<') {
                depth++;
            } else if (hc === '>') {
                depth--;
                inTag = false;
            }
            i++;
        }
        return { html: src.slice(start, i), nextPos: i };
    };

    const tokens: GraphvizDotToken[] = [];
    let i = 0;
    let atLineStart = true;
    while (i < len) {
        const skipped = skipWsAndComments(i, atLineStart);
        i = skipped.pos;
        atLineStart = skipped.atLineStart;
        if (i >= len) break;
        const ch = src[i];
        atLineStart = false;
        if (ch === '<') {
            const { html, nextPos } = readHtmlLikeString(i);
            const inner = html.length >= 2 && html[0] === '<' && html[html.length - 1] === '>'
                ? html.slice(1, -1)
                : html;
            tokens.push({ kind: 'html', value: inner, raw: html });
            i = nextPos;
            continue;
        }
        if (ch === '"') {
            const q = readConcatenatedQuotedString(i);
            tokens.push({ kind: 'quoted', value: q.value });
            i = q.nextPos;
            continue;
        }
        if ((ch === '-' && (src[i + 1] === '>' || src[i + 1] === '-'))) {
            tokens.push({ kind: 'edgeop', value: src.slice(i, i + 2) });
            i += 2;
            continue;
        }
        if ('{}[];,=:'.includes(ch)) {
            tokens.push({ kind: 'punct', value: ch });
            i++;
            continue;
        }
        let nextPos = i;
        while (nextPos < len && !/[\s{}[\];,=:"<>]/.test(src[nextPos])) {
            if (src[nextPos] === '/' && (src[nextPos + 1] === '/' || src[nextPos + 1] === '*')) break;
            if (src[nextPos] === '-' && (src[nextPos + 1] === '>' || src[nextPos + 1] === '-')) break;
            nextPos++;
        }
        if (nextPos === i) {
            tokens.push({ kind: 'punct', value: ch });
            i++;
        } else {
            tokens.push({ kind: 'ident', value: src.slice(i, nextPos) });
            i = nextPos;
        }
    }

    const isIdToken = (t: GraphvizDotToken | undefined): t is GraphvizDotToken =>
        t !== undefined && (t.kind === 'ident' || t.kind === 'quoted' || t.kind === 'html');

    interface ParsedAttrs {
        image?: string;
        labelImages?: string[];
        xlabelImages?: string[];
        headlabelImages?: string[];
        taillabelImages?: string[];
        style?: string;
    }
    interface ScopeDefaults {
        nodeImage: string;
        nodeLabelImages: string[];
        nodeXlabelImages: string[];
        nodeStyle: string;
        edgeLabelImages: string[];
        edgeXlabelImages: string[];
        edgeHeadlabelImages: string[];
        edgeTaillabelImages: string[];
        edgeStyle: string;
    }
    interface EdgeRecord {
        labelImages: string[];
        xlabelImages: string[];
        headlabelImages: string[];
        taillabelImages: string[];
        style: string;
    }
    const isStyleInvis = (style: string): boolean =>
        style.length > 0 && style.split(',').some(part => part.trim().toLowerCase() === 'invis');
    const nodes = new Map<string, { image: string; labelImages: string[]; xlabelImages: string[]; style: string }>();
    const nonStrictEdges: EdgeRecord[] = [];
    const strictEdges = new Map<string, EdgeRecord>();
    const graphLabelByScope = new Map<number, { labelImages: string[]; xlabelImages: string[] }>();
    let scopeCounter = 0;
    let isStrictGraph = false;
    let isDirectedGraph = true;

    const recordAttrAssignment = (keyRaw: string, valTok: GraphvizDotToken, target: ParsedAttrs): void => {
        const key = keyRaw.toLowerCase();
        if (key === 'image') {
            // R61 W-F07: Angle-delimited DOT string (`image=<d.svg>`) carries the image filename directly.
            const imagePath = valTok.value;
            target.image = imagePath.trim() ? imagePath : '';
            if (imagePath.trim()) candidateRefs.add(imagePath);
            return;
        }
        if (key === 'style') {
            target.style = valTok.value;
            return;
        }
        if (key === 'label') {
            target.labelImages = valTok.kind === 'html'
                ? extractHtmlLabelImageRefs(valTok.raw ?? `<${valTok.value}>`)
                : [];
            return;
        }
        if (key === 'xlabel') {
            target.xlabelImages = valTok.kind === 'html'
                ? extractHtmlLabelImageRefs(valTok.raw ?? `<${valTok.value}>`)
                : [];
            return;
        }
        if (key === 'headlabel') {
            target.headlabelImages = valTok.kind === 'html'
                ? extractHtmlLabelImageRefs(valTok.raw ?? `<${valTok.value}>`)
                : [];
            return;
        }
        if (key === 'taillabel') {
            target.taillabelImages = valTok.kind === 'html'
                ? extractHtmlLabelImageRefs(valTok.raw ?? `<${valTok.value}>`)
                : [];
            return;
        }
        if (valTok.kind === 'html') {
            extractHtmlLabelImageRefs(valTok.raw ?? `<${valTok.value}>`);
        }
    };

    let pos = 0;
    const parseAttrLists = (): ParsedAttrs => {
        const parsed: ParsedAttrs = {};
        while (pos < tokens.length && tokens[pos].kind === 'punct' && tokens[pos].value === '[') {
            pos++; // consume '['
            while (pos < tokens.length && !(tokens[pos].kind === 'punct' && tokens[pos].value === ']')) {
                const keyTok = tokens[pos];
                if (keyTok.kind === 'punct' && (keyTok.value === ',' || keyTok.value === ';')) {
                    pos++;
                    continue;
                }
                if (isIdToken(keyTok) && tokens[pos + 1]?.kind === 'punct' && tokens[pos + 1].value === '=' && isIdToken(tokens[pos + 2])) {
                    recordAttrAssignment(keyTok.value, tokens[pos + 2], parsed);
                    pos += 3;
                    continue;
                }
                if (keyTok.kind === 'html') {
                    extractHtmlLabelImageRefs(keyTok.raw ?? `<${keyTok.value}>`);
                }
                pos++;
            }
            if (pos < tokens.length && tokens[pos].kind === 'punct' && tokens[pos].value === ']') {
                pos++;
            }
        }
        return parsed;
    };

    const ensureNode = (nodeId: string, scope: ScopeDefaults) => {
        let entry = nodes.get(nodeId);
        if (!entry) {
            entry = {
                image: scope.nodeImage,
                labelImages: [...scope.nodeLabelImages],
                xlabelImages: [...scope.nodeXlabelImages],
                style: scope.nodeStyle,
            };
            nodes.set(nodeId, entry);
        }
        return entry;
    };

    const skipOptionalPort = (): void => {
        if (pos < tokens.length && tokens[pos].kind === 'punct' && tokens[pos].value === ':') {
            pos++;
            if (pos < tokens.length && isIdToken(tokens[pos])) pos++;
            if (pos < tokens.length && tokens[pos].kind === 'punct' && tokens[pos].value === ':') {
                pos++;
                if (pos < tokens.length && isIdToken(tokens[pos])) pos++;
            }
        }
    };

    const recordEdgeImages = (
        endpointGroups: ReadonlyArray<ReadonlyArray<string>>,
        edgeAttrs: ParsedAttrs,
        scope: ScopeDefaults
    ): void => {
        // R63 W-F06: In `strict` graphs/digraphs, subsequent declarations for the same edge
        // update only explicitly supplied attributes on that unique edge (normalizing endpoint
        // order for undirected `strict graph`), so superseding an HTML `<IMG>` label with a plain
        // label clears the old image from `requiredRefs` while preserving it in `candidateRefs`.
        const makeNewRecord = (): EdgeRecord => ({
            labelImages: [...(edgeAttrs.labelImages ?? scope.edgeLabelImages)],
            xlabelImages: [...(edgeAttrs.xlabelImages ?? scope.edgeXlabelImages)],
            headlabelImages: [...(edgeAttrs.headlabelImages ?? scope.edgeHeadlabelImages)],
            taillabelImages: [...(edgeAttrs.taillabelImages ?? scope.edgeTaillabelImages)],
            style: edgeAttrs.style ?? scope.edgeStyle,
        });
        if (isStrictGraph && endpointGroups.length >= 2) {
            let recordedAnyPair = false;
            for (let idx = 0; idx < endpointGroups.length - 1; idx++) {
                const left = endpointGroups[idx];
                const right = endpointGroups[idx + 1];
                for (const u of left) {
                    for (const v of right) {
                        recordedAnyPair = true;
                        const key = isDirectedGraph
                            ? `${u}\0${v}`
                            : (u <= v ? `${u}\0${v}` : `${v}\0${u}`);
                        const existing = strictEdges.get(key);
                        if (!existing) {
                            strictEdges.set(key, makeNewRecord());
                        } else {
                            if (edgeAttrs.labelImages !== undefined) existing.labelImages = [...edgeAttrs.labelImages];
                            if (edgeAttrs.xlabelImages !== undefined) existing.xlabelImages = [...edgeAttrs.xlabelImages];
                            if (edgeAttrs.headlabelImages !== undefined) existing.headlabelImages = [...edgeAttrs.headlabelImages];
                            if (edgeAttrs.taillabelImages !== undefined) existing.taillabelImages = [...edgeAttrs.taillabelImages];
                            if (edgeAttrs.style !== undefined) existing.style = edgeAttrs.style;
                        }
                    }
                }
            }
            if (recordedAnyPair) return;
        }
        nonStrictEdges.push(makeNewRecord());
    };

    const parseBlock = (parentScope: ScopeDefaults): string[] => {
        const myScopeId = ++scopeCounter;
        const blockNodes: string[] = [];
        const scope: ScopeDefaults = {
            nodeImage: parentScope.nodeImage,
            nodeLabelImages: [...parentScope.nodeLabelImages],
            nodeXlabelImages: [...parentScope.nodeXlabelImages],
            nodeStyle: parentScope.nodeStyle,
            edgeLabelImages: [...parentScope.edgeLabelImages],
            edgeXlabelImages: [...parentScope.edgeXlabelImages],
            edgeHeadlabelImages: [...parentScope.edgeHeadlabelImages],
            edgeTaillabelImages: [...parentScope.edgeTaillabelImages],
            edgeStyle: parentScope.edgeStyle,
        };
        const scopeGraphLabels = { labelImages: [] as string[], xlabelImages: [] as string[] };
        graphLabelByScope.set(myScopeId, scopeGraphLabels);

        const parseSubgraphExpr = (): string[] | null => {
            if (tokens[pos]?.kind === 'ident' && tokens[pos].value.toLowerCase() === 'subgraph') {
                pos++;
                if (pos < tokens.length && isIdToken(tokens[pos]) && tokens[pos + 1]?.kind === 'punct' && tokens[pos + 1].value === '{') {
                    pos++;
                }
            }
            if (tokens[pos]?.kind === 'punct' && tokens[pos].value === '{') {
                pos++;
                return parseBlock(scope);
            }
            return null;
        };

        while (pos < tokens.length) {
            const tok = tokens[pos];
            if (tok.kind === 'punct' && tok.value === '}') {
                pos++;
                return blockNodes;
            }
            if (tok.kind === 'punct' && (tok.value === ';' || tok.value === ',')) {
                pos++;
                continue;
            }
            // Subgraph or anonymous block (possibly followed by edgeop `->` / `--`)
            if ((tok.kind === 'ident' && tok.value.toLowerCase() === 'subgraph') || (tok.kind === 'punct' && tok.value === '{')) {
                const subNodes = parseSubgraphExpr();
                if (subNodes !== null) {
                    blockNodes.push(...subNodes);
                    if (tokens[pos]?.kind === 'edgeop') {
                        const endpointGroups: string[][] = [subNodes];
                        while (tokens[pos]?.kind === 'edgeop') {
                            pos++;
                            if ((tokens[pos]?.kind === 'ident' && tokens[pos].value.toLowerCase() === 'subgraph') || (tokens[pos]?.kind === 'punct' && tokens[pos].value === '{')) {
                                const rhsSub = parseSubgraphExpr() ?? [];
                                blockNodes.push(...rhsSub);
                                endpointGroups.push(rhsSub);
                            } else if (isIdToken(tokens[pos])) {
                                const rhsId = tokens[pos].value;
                                ensureNode(rhsId, scope);
                                blockNodes.push(rhsId);
                                endpointGroups.push([rhsId]);
                                pos++;
                                skipOptionalPort();
                            }
                        }
                        const edgeAttrs = parseAttrLists();
                        recordEdgeImages(endpointGroups, edgeAttrs, scope);
                    }
                    continue;
                }
            }
            // Default attribute statements: `node [...]`, `edge [...]`, `graph [...]`
            if (tok.kind === 'ident' && tokens[pos + 1]?.kind === 'punct' && tokens[pos + 1].value === '[') {
                const kw = tok.value.toLowerCase();
                if (kw === 'node' || kw === 'edge' || kw === 'graph') {
                    pos++;
                    const attrs = parseAttrLists();
                    if (kw === 'node') {
                        if (attrs.image !== undefined) scope.nodeImage = attrs.image;
                        if (attrs.labelImages !== undefined) scope.nodeLabelImages = attrs.labelImages;
                        if (attrs.xlabelImages !== undefined) scope.nodeXlabelImages = attrs.xlabelImages;
                        if (attrs.style !== undefined) scope.nodeStyle = attrs.style;
                    } else if (kw === 'edge') {
                        if (attrs.labelImages !== undefined) scope.edgeLabelImages = attrs.labelImages;
                        if (attrs.xlabelImages !== undefined) scope.edgeXlabelImages = attrs.xlabelImages;
                        if (attrs.headlabelImages !== undefined) scope.edgeHeadlabelImages = attrs.headlabelImages;
                        if (attrs.taillabelImages !== undefined) scope.edgeTaillabelImages = attrs.taillabelImages;
                        if (attrs.style !== undefined) scope.edgeStyle = attrs.style;
                    } else {
                        if (attrs.labelImages !== undefined) scopeGraphLabels.labelImages = attrs.labelImages;
                        if (attrs.xlabelImages !== undefined) scopeGraphLabels.xlabelImages = attrs.xlabelImages;
                    }
                    continue;
                }
            }
            // Graph-level `id = value` assignment
            if (isIdToken(tok) && tokens[pos + 1]?.kind === 'punct' && tokens[pos + 1].value === '=' && isIdToken(tokens[pos + 2])) {
                const parsed: ParsedAttrs = {};
                recordAttrAssignment(tok.value, tokens[pos + 2], parsed);
                if (parsed.labelImages !== undefined) scopeGraphLabels.labelImages = parsed.labelImages;
                if (parsed.xlabelImages !== undefined) scopeGraphLabels.xlabelImages = parsed.xlabelImages;
                pos += 3;
                continue;
            }
            // Node or Edge statement
            if (isIdToken(tok)) {
                const firstNodeId = tok.value;
                pos++;
                skipOptionalPort();
                if (tokens[pos]?.kind === 'edgeop') {
                    ensureNode(firstNodeId, scope);
                    blockNodes.push(firstNodeId);
                    const endpointGroups: string[][] = [[firstNodeId]];
                    while (tokens[pos]?.kind === 'edgeop') {
                        pos++;
                        if ((tokens[pos]?.kind === 'ident' && tokens[pos].value.toLowerCase() === 'subgraph') || (tokens[pos]?.kind === 'punct' && tokens[pos].value === '{')) {
                            const rhsSub = parseSubgraphExpr() ?? [];
                            blockNodes.push(...rhsSub);
                            endpointGroups.push(rhsSub);
                        } else if (isIdToken(tokens[pos])) {
                            const rhsId = tokens[pos].value;
                            ensureNode(rhsId, scope);
                            blockNodes.push(rhsId);
                            endpointGroups.push([rhsId]);
                            pos++;
                            skipOptionalPort();
                        }
                    }
                    const edgeAttrs = parseAttrLists();
                    recordEdgeImages(endpointGroups, edgeAttrs, scope);
                } else {
                    const nodeEntry = ensureNode(firstNodeId, scope);
                    blockNodes.push(firstNodeId);
                    const nodeAttrs = parseAttrLists();
                    if (nodeAttrs.image !== undefined) nodeEntry.image = nodeAttrs.image;
                    if (nodeAttrs.labelImages !== undefined) nodeEntry.labelImages = nodeAttrs.labelImages;
                    if (nodeAttrs.xlabelImages !== undefined) nodeEntry.xlabelImages = nodeAttrs.xlabelImages;
                    if (nodeAttrs.style !== undefined) nodeEntry.style = nodeAttrs.style;
                }
                continue;
            }
            pos++;
        }
        return blockNodes;
    };

    // Parse optional `[strict] (graph|digraph) [id]` prelude before the root `{` block.
    const rootScope: ScopeDefaults = {
        nodeImage: '',
        nodeLabelImages: [],
        nodeXlabelImages: [],
        nodeStyle: '',
        edgeLabelImages: [],
        edgeXlabelImages: [],
        edgeHeadlabelImages: [],
        edgeTaillabelImages: [],
        edgeStyle: '',
    };
    const braceIdx = tokens.findIndex(t => t.kind === 'punct' && t.value === '{');
    if (braceIdx >= 0) {
        let h = 0;
        if (h < braceIdx && tokens[h].kind === 'ident' && tokens[h].value.toLowerCase() === 'strict') {
            isStrictGraph = true;
            h++;
        }
        if (h < braceIdx && tokens[h].kind === 'ident') {
            const gKind = tokens[h].value.toLowerCase();
            if (gKind === 'graph') isDirectedGraph = false;
            else if (gKind === 'digraph') isDirectedGraph = true;
        }
        pos = braceIdx + 1;
        parseBlock(rootScope);
    } else {
        // Fallback scan for partial/malformed snippets without a root `{ ... }` block.
        for (let t = 0; t < tokens.length; t++) {
            const tk = tokens[t];
            if (tk.kind === 'html') {
                extractHtmlLabelImageRefs(tk.raw ?? `<${tk.value}>`);
            } else if (isIdToken(tk) && tk.value.toLowerCase() === 'image' && tokens[t + 1]?.kind === 'punct' && tokens[t + 1].value === '=' && isIdToken(tokens[t + 2])) {
                const v = tokens[t + 2].value;
                if (v.trim()) candidateRefs.add(v);
                t += 2;
            }
        }
    }

    const requiredRefs = new Set<string>();
    for (const node of nodes.values()) {
        if (isStyleInvis(node.style)) continue;
        if (node.image.trim()) requiredRefs.add(node.image);
        for (const r of node.labelImages) if (r.trim()) requiredRefs.add(r);
        for (const r of node.xlabelImages) if (r.trim()) requiredRefs.add(r);
    }
    const emitEdgeRecord = (edge: EdgeRecord): void => {
        if (isStyleInvis(edge.style)) return;
        for (const r of edge.labelImages) if (r.trim()) requiredRefs.add(r);
        for (const r of edge.xlabelImages) if (r.trim()) requiredRefs.add(r);
        for (const r of edge.headlabelImages) if (r.trim()) requiredRefs.add(r);
        for (const r of edge.taillabelImages) if (r.trim()) requiredRefs.add(r);
    };
    for (const edge of strictEdges.values()) emitEdgeRecord(edge);
    for (const edge of nonStrictEdges) emitEdgeRecord(edge);
    for (const gl of graphLabelByScope.values()) {
        for (const r of gl.labelImages) if (r.trim()) requiredRefs.add(r);
        for (const r of gl.xlabelImages) if (r.trim()) requiredRefs.add(r);
    }
    return {
        candidateRefs: Array.from(candidateRefs),
        requiredRefs: Array.from(requiredRefs),
    };
}

/**
 * Extracts unique `image="..."` attributes and HTML-like `<IMG SRC="...">` references from
 * Graphviz DOT source with quote, HTML-label, and comment awareness (`/* ... *\/`, `// ...`,
 * `# ...` lines) so prose inside quoted labels (e.g. `label="an image=foo.png text"`) is never
 * misclassified as an image attribute (R46 F-03, R47 F-01, R61 W-F07).
 */
export function extractGraphvizImageRefs(src: string): string[] {
    return analyzeGraphvizImageRefs(src).candidateRefs;
}

function decodeBase64PrefixBytes(b64: string, maxBytes: number): Uint8Array | null {
    try {
        const clean = b64.replace(/\s+/g, '');
        const maxChars = Math.ceil(maxBytes / 3) * 4;
        let slice: string;
        if (clean.length <= maxChars) {
            const rem = clean.length % 4;
            slice = rem === 0 ? clean : clean + '='.repeat(4 - rem);
        } else {
            slice = clean.slice(0, maxChars - (maxChars % 4));
        }
        if (!slice) return null;
        if (typeof atob === 'function') {
            const bin = atob(slice);
            const out = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
            return out;
        }
        const Buf = (globalThis as { Buffer?: { from(s: string, enc: string): Uint8Array } }).Buffer;
        if (Buf) return new Uint8Array(Buf.from(slice, 'base64'));
    } catch { /* ignore */ }
    return null;
}

function parseRootSvgOpeningTagAttributes(decoded: string): Map<string, string> | null {
    const limit = Math.min(decoded.length, 65536);
    let i = 0;
    while (i < limit) {
        const lt = decoded.indexOf('<', i);
        if (lt < 0 || lt >= limit) return null;
        if (decoded.startsWith('<!--', lt)) {
            const end = decoded.indexOf('-->', lt + 4);
            if (end < 0 || end >= limit) return null;
            i = end + 3;
            continue;
        }
        if (decoded.startsWith('<?', lt)) {
            const end = decoded.indexOf('?>', lt + 2);
            if (end < 0 || end >= limit) return null;
            i = end + 2;
            continue;
        }
        if (decoded.startsWith('<![CDATA[', lt)) {
            const end = decoded.indexOf(']]>', lt + 9);
            if (end < 0 || end >= limit) return null;
            i = end + 3;
            continue;
        }
        if (decoded.startsWith('<!', lt)) {
            let j = lt + 2;
            let quote = '';
            let bracketDepth = 0;
            while (j < limit) {
                const c = decoded[j];
                if (quote) {
                    if (c === quote) quote = '';
                } else if (c === '"' || c === "'") {
                    quote = c;
                } else if (c === '[') {
                    bracketDepth++;
                } else if (c === ']' && bracketDepth > 0) {
                    bracketDepth--;
                } else if (c === '>' && bracketDepth === 0) {
                    break;
                }
                j++;
            }
            if (j >= limit) return null;
            i = j + 1;
            continue;
        }
        if (
            lt + 4 <= limit
            && decoded.slice(lt + 1, lt + 4).toLowerCase() === 'svg'
            && (lt + 4 === limit || /[\s/>]/.test(decoded[lt + 4]))
        ) {
            const attrs = new Map<string, string>();
            let j = lt + 4;
            while (j < limit) {
                while (j < limit && /\s/.test(decoded[j])) j++;
                if (j >= limit || decoded[j] === '>') break;
                if (decoded[j] === '/') {
                    j++;
                    continue;
                }
                const nameStart = j;
                while (j < limit && !/[\s=/>"']/.test(decoded[j])) j++;
                if (j === nameStart) {
                    j++;
                    continue;
                }
                const name = decoded.slice(nameStart, j).toLowerCase();
                while (j < limit && /\s/.test(decoded[j])) j++;
                if (j >= limit || decoded[j] !== '=') continue;
                j++; // skip '='
                while (j < limit && /\s/.test(decoded[j])) j++;
                if (j >= limit) break;
                let value = '';
                const q = decoded[j];
                if (q === '"' || q === "'") {
                    j++;
                    const valStart = j;
                    while (j < limit && decoded[j] !== q) j++;
                    value = decoded.slice(valStart, j);
                    if (j < limit && decoded[j] === q) j++;
                } else {
                    const valStart = j;
                    while (j < limit && !/[\s/>]/.test(decoded[j])) j++;
                    value = decoded.slice(valStart, j);
                }
                if (!attrs.has(name)) {
                    attrs.set(name, value);
                }
            }
            return attrs;
        }
        i = lt + 1;
    }
    return null;
}

export function parseDataUriImageDimensions(dataUri: string): { width: string; height: string } | null {
    // R61 W-F06: Split at the first comma and parse MIME parameters separately from `;base64`
    // so a greedy parameter match never consumes `;base64` and falls back to 48x48px.
    const trimmed = dataUri.trim();
    const commaIdx = trimmed.indexOf(',');
    if (commaIdx < 0) return null;
    const header = trimmed.slice(0, commaIdx);
    const body = trimmed.slice(commaIdx + 1);
    const headerMatch = /^data:image\/([a-z0-9.+-]+)((?:;[^;]*)*)$/i.exec(header);
    if (!headerMatch) return null;
    const subtype = headerMatch[1].toLowerCase();
    const params = headerMatch[2]
        ? headerMatch[2].slice(1).split(';').map(p => p.trim().toLowerCase())
        : [];
    const isBase64 = params.length > 0 && params[params.length - 1] === 'base64';
    if (subtype === 'svg+xml') {
        try {
            let decoded: string;
            if (isBase64) {
                const rawBytes = decodeBase64PrefixBytes(body, 65536) ?? new Uint8Array();
                decoded = typeof TextDecoder !== 'undefined'
                    ? new TextDecoder().decode(rawBytes)
                    : Array.from(rawBytes, b => String.fromCharCode(b)).join('');
            } else {
                decoded = decodeURIComponent(body);
            }
            // R62 W-F09: Parse exact attribute names on the root `<svg ...>` opening tag with a
            // bounded, quote-aware scanner so suffixed attributes like `stroke-width` or
            // `data-height` never shadow real `width` / `height` attributes.
            const attrs = parseRootSvgOpeningTagAttributes(decoded);
            if (attrs) {
                const dimRe = /^\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)(px|pt|pc|em|in|cm|mm|q)?\s*$/i;
                const wm = attrs.get('width') !== undefined ? dimRe.exec(attrs.get('width')!) : null;
                const hm = attrs.get('height') !== undefined ? dimRe.exec(attrs.get('height')!) : null;
                if (wm && hm && Number(wm[1]) > 0 && Number(hm[1]) > 0) {
                    const formatDim = (rawNum: string, rawUnit?: string): string => {
                        const unit = rawUnit?.toLowerCase();
                        if (unit === 'q' || unit === 'pc') {
                            const px = parseSVGLengthPx(`${rawNum}${unit}`);
                            if (px !== undefined) return `${px}px`;
                        }
                        return `${rawNum}${rawUnit || 'px'}`;
                    };
                    return { width: formatDim(wm[1], wm[2]), height: formatDim(hm[1], hm[2]) };
                }
                // R63 W-F15: Support signed decimal exponent notation in viewBox coordinates
                // (matching `svg-image-layout.ts`), validating finite numbers and positive size.
                const vbRaw = attrs.get('viewbox');
                const numPat = '([+-]?(?:\\d+(?:\\.\\d*)?|\\.\\d+)(?:e[+-]?\\d+)?)';
                const vbRe = new RegExp(`^\\s*${numPat}[\\s,]+${numPat}[\\s,]+${numPat}[\\s,]+${numPat}\\s*$`, 'i');
                const vb = vbRaw !== undefined ? vbRe.exec(vbRaw) : null;
                if (vb) {
                    const x = Number(vb[1]);
                    const y = Number(vb[2]);
                    const w = Number(vb[3]);
                    const h = Number(vb[4]);
                    if (Number.isFinite(x) && Number.isFinite(y) && Number.isFinite(w) && Number.isFinite(h) && w > 0 && h > 0) {
                        return { width: `${w}px`, height: `${h}px` };
                    }
                }
            }
        } catch { /* ignore */ }
        return null;
    }
    if (!isBase64) return null;
    const bytes = decodeBase64PrefixBytes(body, 4096);
    if (!bytes) return null;
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    if (bytes.length >= 24 && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
        const w = view.getUint32(16, false);
        const h = view.getUint32(20, false);
        if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
    }
    if (bytes.length >= 10 && bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46) {
        const w = view.getUint16(6, true);
        const h = view.getUint16(8, true);
        if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
    }
    if (bytes.length >= 4 && bytes[0] === 0xff && bytes[1] === 0xd8) {
        let pos = 2;
        while (pos + 9 < bytes.length) {
            if (bytes[pos] !== 0xff) break;
            const marker = bytes[pos + 1];
            if (marker === 0xd9 || marker === 0xda) break;
            const segLen = view.getUint16(pos + 2, false);
            if (segLen < 2) break;
            if ((marker >= 0xc0 && marker <= 0xc3) || (marker >= 0xc5 && marker <= 0xc7) || (marker >= 0xc9 && marker <= 0xcb) || (marker >= 0xcd && marker <= 0xcf)) {
                const h = view.getUint16(pos + 5, false);
                const w = view.getUint16(pos + 7, false);
                if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
                break;
            }
            pos += 2 + segLen;
        }
    }
    if (bytes.length >= 30 && bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46
        && bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) {
        const chunk = String.fromCharCode(bytes[12], bytes[13], bytes[14], bytes[15]);
        if (chunk === 'VP8X' && bytes.length >= 30) {
            const w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
            const h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
            if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
        } else if (chunk === 'VP8L' && bytes.length >= 25 && bytes[20] === 0x2f) {
            const bits = view.getUint32(21, true);
            const w = (bits & 0x3fff) + 1;
            const h = ((bits >> 14) & 0x3fff) + 1;
            if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
        } else if (chunk === 'VP8 ' && bytes.length >= 30 && bytes[23] === 0x9d && bytes[24] === 0x01 && bytes[25] === 0x2a) {
            const w = view.getUint16(26, true) & 0x3fff;
            const h = view.getUint16(28, true) & 0x3fff;
            if (w > 0 && h > 0) return { width: `${w}px`, height: `${h}px` };
        }
    }
    return null;
}

export const GRAPHVIZ_BUDGET = {
    maxSourceChars: 65_536,
    maxEdgeOps: 400,
    maxStatements: 500,
    maxBraceDepth: 16,
    maxRecordNesting: 12,
    maxHtmlLabelTags: 250,
    maxBlocksPerRender: 32,
    defaultTimeoutMs: 8_000,
} as const;

// Tighter pre-layout budget applied ONLY when Web Workers are unavailable and Graphviz must fall
// back to synchronous main-thread WASM execution (R53 W-01).
export const GRAPHVIZ_SYNC_FALLBACK_BUDGET = {
    maxSourceChars: 16_384,
    maxEdgeOps: 80,
    maxStatements: 160,
    maxBraceDepth: 8,
    maxRecordNesting: 6,
    maxHtmlLabelTags: 80,
    maxBlocksPerRender: 8,
    defaultTimeoutMs: 8_000,
} as const;

export interface GraphvizComplexityBudget {
    maxSourceChars: number;
    maxEdgeOps: number;
    maxStatements: number;
    maxBraceDepth: number;
    maxRecordNesting: number;
    maxHtmlLabelTags: number;
}

/**
 * R52 W-03: Enforces a conservative DOT complexity/work budget BEFORE calling
 * Graphviz WASM layout so dense graphs, deep record nesting, or oversized DOT inputs surface
 * an owned Graphviz error instead of wedging layout execution.
 */
export function validateGraphvizDotBudget(
    src: string,
    budget: GraphvizComplexityBudget = GRAPHVIZ_BUDGET
): string | null {
    if (src.length > budget.maxSourceChars) {
        return `Graphviz source exceeds ${budget.maxSourceChars} character layout budget (${src.length} chars).`;
    }
    let braceDepth = 0;
    let maxBraceDepth = 0;
    let htmlDepth = 0;
    let htmlTagCount = 0;
    let edgeOps = 0;
    let statements = 0;
    let maxRecordNesting = 0;
    let inString = false;
    let recordDepth = 0;
    let inLineComment = false;
    let inBlockComment = false;
    let statementHasToken = false;

    for (let i = 0; i < src.length; i++) {
        const ch = src[i];
        const next = i + 1 < src.length ? src[i + 1] : '';

        if (inLineComment) {
            if (ch === '\n' || ch === '\r') inLineComment = false;
            continue;
        }
        if (inBlockComment) {
            if (ch === '*' && next === '/') {
                inBlockComment = false;
                i++;
            }
            continue;
        }
        if (inString) {
            if (ch === '\\') {
                i++;
                continue;
            }
            if (ch === '"') {
                inString = false;
                recordDepth = 0;
            } else if (ch === '{') {
                recordDepth++;
                if (recordDepth > maxRecordNesting) maxRecordNesting = recordDepth;
            } else if (ch === '}') {
                recordDepth = Math.max(0, recordDepth - 1);
            }
            continue;
        }
        if (htmlDepth > 0) {
            if (ch === '<') {
                htmlDepth++;
                htmlTagCount++;
                if (htmlTagCount > budget.maxHtmlLabelTags) {
                    return `Graphviz HTML label exceeds ${budget.maxHtmlLabelTags} tag layout budget.`;
                }
            } else if (ch === '>') {
                htmlDepth--;
            }
            continue;
        }

        if (ch === '/' && next === '/') {
            inLineComment = true;
            i++;
            continue;
        }
        if (ch === '/' && next === '*') {
            inBlockComment = true;
            i++;
            continue;
        }
        if (ch === '#' && (i === 0 || src[i - 1] === '\n' || src[i - 1] === '\r')) {
            inLineComment = true;
            continue;
        }
        if (ch === '"') {
            inString = true;
            recordDepth = 0;
            statementHasToken = true;
            continue;
        }
        if (ch === '<') {
            htmlDepth = 1;
            htmlTagCount++;
            statementHasToken = true;
            continue;
        }
        if (ch === '{') {
            braceDepth++;
            if (braceDepth > maxBraceDepth) maxBraceDepth = braceDepth;
            if (maxBraceDepth > budget.maxBraceDepth) {
                return `Graphviz subgraph nesting exceeds ${budget.maxBraceDepth} levels.`;
            }
            statementHasToken = false;
            continue;
        }
        if (ch === '}') {
            braceDepth = Math.max(0, braceDepth - 1);
            if (statementHasToken) {
                statements++;
                statementHasToken = false;
            }
            continue;
        }
        if (ch === '-' && (next === '>' || next === '-')) {
            edgeOps++;
            if (edgeOps > budget.maxEdgeOps) {
                return `Graphviz diagram exceeds ${budget.maxEdgeOps} edges layout budget.`;
            }
            statementHasToken = true;
            i++;
            continue;
        }
        if (ch === ';' || ch === '\n') {
            if (statementHasToken) {
                statements++;
                statementHasToken = false;
                if (statements > budget.maxStatements) {
                    return `Graphviz diagram exceeds ${budget.maxStatements} statements layout budget.`;
                }
            }
            continue;
        }
        if (!/\s/.test(ch)) {
            statementHasToken = true;
        }
    }
    if (statementHasToken) statements++;
    if (maxRecordNesting > budget.maxRecordNesting) {
        return `Graphviz record label nesting exceeds ${budget.maxRecordNesting} levels.`;
    }
    if (statements > budget.maxStatements) {
        return `Graphviz diagram exceeds ${budget.maxStatements} statements layout budget.`;
    }
    return null;
}

class GraphvizCancelledError extends Error {
    constructor() {
        super('Graphviz layout cancelled');
        this.name = 'GraphvizCancelledError';
    }
}

class GraphvizModuleLoadError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'GraphvizModuleLoadError';
    }
}

let activeGraphvizWorker: GraphvizWorkerLike | null = null;
let graphvizWorkerBusy = false;
let graphvizWorkerReqId = 0;

/** Test helper to terminate and clear any cached Graphviz worker between test cases. */
export function resetGraphvizWorkerForTesting(): void {
    if (activeGraphvizWorker) {
        try {
            activeGraphvizWorker.terminate();
        } catch { /* ignore */ }
        activeGraphvizWorker = null;
    }
    graphvizWorkerBusy = false;
}

/**
 * Executes a Graphviz layout inside a dedicated Web Worker so synchronous WASM execution never
 * blocks WebKit's main thread and can be forcibly interrupted via `worker.terminate()` the
 * instant the layout deadline expires or the render is aborted/superseded (R53 W-01).
 */
async function executeGraphvizInWorker(
    src: string,
    dotOptions: GraphvizDotOptions | undefined,
    isCurrent: () => boolean,
    signal: AbortSignal | undefined,
    timeoutMs: number,
    workerFactory?: () => GraphvizWorkerLike | null | Promise<GraphvizWorkerLike | null>
): Promise<{ usedWorker: true; svg: string } | { usedWorker: false }> {
    if (!isCurrent() || signal?.aborted) {
        throw new GraphvizCancelledError();
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        throw new GraphvizTimeoutError('Graphviz layout timed out');
    }

    const deadlineAt = Date.now() + Math.max(1, timeoutMs);

    let worker: GraphvizWorkerLike | null = null;
    let isSharedReusable = false;
    if (!workerFactory && activeGraphvizWorker && !graphvizWorkerBusy) {
        worker = activeGraphvizWorker;
        isSharedReusable = true;
    } else {
        // R55 W-01, R63 W-F07/W-F08: Race worker acquisition against the remaining render deadline
        // and abort signal, surface startup timeouts as `GraphvizTimeoutError`, and abort the
        // factory waiter so stalled imports are evicted and late workers are never leaked.
        const acquireRemainingMs = deadlineAt - Date.now();
        if (acquireRemainingMs <= 0) {
            throw new GraphvizTimeoutError(`Graphviz layout timed out after ${Math.round(timeoutMs)}ms`);
        }
        let acquireSettled = false;
        let acquireTimer: ReturnType<typeof setTimeout> | undefined;
        let acquirePoll: ReturnType<typeof setInterval> | undefined;
        let onAcquireAbort: (() => void) | undefined;
        const acquireController = typeof AbortController === 'function' ? new AbortController() : undefined;

        const clearAcquireGuards = () => {
            if (acquireTimer !== undefined) { clearTimeout(acquireTimer); acquireTimer = undefined; }
            if (acquirePoll !== undefined) { clearInterval(acquirePoll); acquirePoll = undefined; }
            if (onAcquireAbort && signal) { signal.removeEventListener('abort', onAcquireAbort); onAcquireAbort = undefined; }
        };

        let rawAcquire: Promise<GraphvizWorkerCreateResult>;
        try {
            if (workerFactory) {
                rawAcquire = Promise.resolve(workerFactory()).then(
                    acquired => acquired
                        ? { worker: acquired, reason: 'ok' as const }
                        : { worker: null, reason: 'unsupported' as const },
                    err => ({
                        worker: null,
                        reason: 'load-error' as const,
                        error: err instanceof Error ? err : new Error(String(err)),
                    })
                );
            } else {
                rawAcquire = Promise.resolve(createDefaultGraphvizWorkerWithResult({
                    signal: acquireController?.signal,
                    isAlive: () => !acquireSettled && isCurrent() && !signal?.aborted,
                }));
            }
        } catch (err) {
            rawAcquire = Promise.resolve({
                worker: null,
                reason: 'load-error' as const,
                error: err instanceof Error ? err : new Error(String(err)),
            });
        }
        const safeAcquire = rawAcquire.then(
            result => {
                if (acquireSettled) {
                    if (result.worker) {
                        try { result.worker.terminate(); } catch { /* ignore */ }
                    }
                    return { worker: null, reason: 'unsupported' as const };
                }
                return result;
            },
            err => ({
                worker: null,
                reason: 'load-error' as const,
                error: err instanceof Error ? err : new Error(String(err)),
            })
        );

        const acquireGuard = new Promise<never>((_, reject) => {
            if (signal) {
                onAcquireAbort = () => {
                    if (acquireSettled) return;
                    acquireSettled = true;
                    acquireController?.abort();
                    clearAcquireGuards();
                    reject(new GraphvizCancelledError());
                };
                signal.addEventListener('abort', onAcquireAbort, { once: true });
            }
            acquireTimer = setTimeout(() => {
                if (acquireSettled) return;
                acquireSettled = true;
                acquireController?.abort();
                clearAcquireGuards();
                reject(new GraphvizTimeoutError(`Graphviz layout timed out after ${Math.round(timeoutMs)}ms`));
            }, acquireRemainingMs);
            acquirePoll = setInterval(() => {
                if (!acquireSettled && (!isCurrent() || signal?.aborted)) {
                    acquireSettled = true;
                    acquireController?.abort();
                    clearAcquireGuards();
                    reject(new GraphvizCancelledError());
                }
            }, 25);
        });

        let acquireResult: GraphvizWorkerCreateResult;
        try {
            acquireResult = await Promise.race([safeAcquire, acquireGuard]);
            acquireSettled = true;
            clearAcquireGuards();
        } catch (err) {
            acquireSettled = true;
            acquireController?.abort();
            clearAcquireGuards();
            throw err;
        }
        if (acquireResult.reason === 'load-error') {
            throw new GraphvizModuleLoadError(
                acquireResult.error?.message || 'Failed to load Graphviz worker module'
            );
        }
        worker = acquireResult.worker;
        if (!worker) {
            return { usedWorker: false };
        }
        if (!workerFactory && !activeGraphvizWorker) {
            activeGraphvizWorker = worker;
            isSharedReusable = true;
        }
    }

    if (!isCurrent() || signal?.aborted) {
        if (!isSharedReusable) {
            try { worker.terminate(); } catch { /* ignore */ }
        }
        throw new GraphvizCancelledError();
    }

    const layoutTimeoutMs = deadlineAt - Date.now();
    if (layoutTimeoutMs <= 0) {
        if (!isSharedReusable) {
            try { worker.terminate(); } catch { /* ignore */ }
        }
        throw new GraphvizTimeoutError(`Graphviz layout timed out after ${Math.round(timeoutMs)}ms`);
    }

    if (isSharedReusable) {
        graphvizWorkerBusy = true;
    }

    const reqId = ++graphvizWorkerReqId;
    return await new Promise<{ usedWorker: true; svg: string }>((resolve, reject) => {
        let settled = false;
        let timer: ReturnType<typeof setTimeout> | undefined;
        let livenessPoll: ReturnType<typeof setInterval> | undefined;

        const terminateWorker = () => {
            if (activeGraphvizWorker === worker) {
                activeGraphvizWorker = null;
                graphvizWorkerBusy = false;
            }
            try {
                worker!.terminate();
            } catch { /* ignore */ }
        };

        const cleanup = (keepWorker: boolean) => {
            if (timer !== undefined) {
                clearTimeout(timer);
                timer = undefined;
            }
            if (livenessPoll !== undefined) {
                clearInterval(livenessPoll);
                livenessPoll = undefined;
            }
            signal?.removeEventListener('abort', onAbort);
            worker!.removeEventListener('message', onMessage);
            worker!.removeEventListener('error', onError);
            if (!keepWorker) {
                terminateWorker();
            } else if (isSharedReusable) {
                graphvizWorkerBusy = false;
            } else {
                try { worker!.terminate(); } catch { /* ignore */ }
            }
        };

        const onAbort = () => {
            if (settled) return;
            settled = true;
            cleanup(false);
            reject(new GraphvizCancelledError());
        };

        const onMessage: EventListener = (evt: Event) => {
            if (settled) return;
            const data = (evt as MessageEvent<{ id?: number; ok?: boolean; svg?: string; error?: string; errorKind?: 'load' | 'render' }>).data;
            if (!data || data.id !== reqId) return;
            settled = true;
            const stillLive = isCurrent() && !signal?.aborted;
            cleanup(stillLive && data.errorKind !== 'load');
            if (!stillLive) {
                reject(new GraphvizCancelledError());
                return;
            }
            if (data.ok && typeof data.svg === 'string') {
                resolve({ usedWorker: true, svg: data.svg });
            } else if (data.errorKind === 'load') {
                reject(new GraphvizModuleLoadError(data.error || 'Failed to load Graphviz module'));
            } else {
                reject(new Error(data.error || 'Graphviz worker layout failed'));
            }
        };

        const onError: EventListener = (evt: Event) => {
            if (settled) return;
            settled = true;
            cleanup(false);
            const msg = (evt as ErrorEvent).message || 'Graphviz worker error';
            reject(new Error(msg));
        };

        worker!.addEventListener('message', onMessage);
        worker!.addEventListener('error', onError);
        if (signal) {
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(() => {
            if (settled) return;
            settled = true;
            cleanup(false);
            reject(new GraphvizTimeoutError(`Graphviz layout timed out after ${Math.round(timeoutMs)}ms`));
        }, layoutTimeoutMs);
        livenessPoll = setInterval(() => {
            if (!settled && (!isCurrent() || signal?.aborted)) {
                onAbort();
            }
        }, 25);

        try {
            worker!.postMessage({ id: reqId, src, format: 'svg', dotOptions });
        } catch (err) {
            if (!settled) {
                settled = true;
                cleanup(false);
                reject(err instanceof Error ? err : new Error(String(err)));
            }
        }
    });
}

function raceWithGraphvizDeadline<T>(
    operation: () => Promise<T>,
    isCurrent: () => boolean,
    signal?: AbortSignal,
    timeoutMs: number = GRAPHVIZ_BUDGET.defaultTimeoutMs
): Promise<T> {
    if (!isCurrent() || signal?.aborted) {
        return Promise.reject(new GraphvizCancelledError());
    }
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
        return Promise.reject(new GraphvizTimeoutError('Graphviz layout timed out'));
    }
    return new Promise<T>((resolve, reject) => {
        let settled = false;
        let timer: ReturnType<typeof setTimeout> | undefined;
        const onAbort = () => {
            if (settled) return;
            settled = true;
            if (timer !== undefined) clearTimeout(timer);
            reject(new GraphvizCancelledError());
        };
        const cleanup = () => {
            if (timer !== undefined) {
                clearTimeout(timer);
                timer = undefined;
            }
            signal?.removeEventListener('abort', onAbort);
        };
        if (signal) {
            signal.addEventListener('abort', onAbort, { once: true });
        }
        timer = setTimeout(() => {
            if (settled) return;
            settled = true;
            cleanup();
            reject(new GraphvizTimeoutError(`Graphviz layout timed out after ${Math.round(timeoutMs)}ms`));
        }, timeoutMs);

        Promise.resolve()
            .then(operation)
            .then(
                val => {
                    if (settled) return;
                    settled = true;
                    cleanup();
                    if (!isCurrent() || signal?.aborted) {
                        reject(new GraphvizCancelledError());
                    } else {
                        resolve(val);
                    }
                },
                err => {
                    if (settled) return;
                    settled = true;
                    cleanup();
                    reject(err);
                }
            );
    });
}

function yieldMacrotaskIfCurrent(isCurrent: () => boolean, signal?: AbortSignal): Promise<boolean> {
    if (!isCurrent() || signal?.aborted) return Promise.resolve(false);
    return new Promise<boolean>(resolve => {
        let done = false;
        const onAbort = () => {
            if (done) return;
            done = true;
            clearTimeout(timer);
            resolve(false);
        };
        const timer = setTimeout(() => {
            if (done) return;
            done = true;
            signal?.removeEventListener('abort', onAbort);
            resolve(isCurrent() && !signal?.aborted);
        }, 0);
        signal?.addEventListener('abort', onAbort, { once: true });
    });
}

export async function renderGraphvizDiagrams(
    roots: readonly Element[],
    isCurrent: () => boolean,
    logToSwift: (msg: string) => void,
    outputDiv?: HTMLElement,
    protectSelection = false,
    onDiagramMounted?: (el: Element) => void,
    options?: {
        resolveImage?: (source: string) => { resolved: string; isSupported: boolean };
        signal?: AbortSignal;
        timeoutMs?: number;
        workerFactory?: () => GraphvizWorkerLike | null | Promise<GraphvizWorkerLike | null>;
        dotExecutor?: (
            src: string,
            format?: string,
            dotOptions?: GraphvizDotOptions,
            execCtx?: { signal?: AbortSignal; timeoutMs: number }
        ) => string | Promise<string>;
        initialBlockIndex?: number;
    }
): Promise<void> {
    const dotBlocks = queryRoots(roots, 'pre.hljs > code.language-dot, pre.hljs > code.language-graphviz').filter(block => {
        const pre = block.parentElement;
        return !!pre && soleCodeChild(pre) === block && !isExplicitlyHiddenDiagramSource(pre, block, outputDiv);
    });
    if (dotBlocks.length === 0) return;
    const signal = options?.signal;
    const totalBudgetMs = options?.timeoutMs ?? GRAPHVIZ_BUDGET.defaultTimeoutMs;
    let renderDeadline = Date.now() + Math.max(1, totalBudgetMs);
    const extendGraphvizDeadline = (pausedMs: number) => { renderDeadline += pausedMs; };
    const isStillActive = () => isCurrent() && !signal?.aborted;
    const initialBlockIndex = Math.max(0, options?.initialBlockIndex ?? 0);

    const mountGraphvizError = async (
        pre: HTMLElement,
        detailMessage: string,
        errorOptions?: { isTimeout?: boolean }
    ): Promise<boolean> => {
        if (!isStillActive()) return false;
        if (protectSelection && outputDiv && !await waitForSafeTargetsCommitExcludingBudget(() => [pre], isStillActive, extendGraphvizDeadline)) return false;
        if (!isStillActive() || !pre.isConnected) return true;
        const isTimeout = errorOptions?.isTimeout === true;
        const lbl = rendererLabels();
        const errDiv = document.createElement('div');
        errDiv.className = isTimeout ? 'graphviz-error graphviz-timeout-error' : 'graphviz-error';
        if (isTimeout) errDiv.setAttribute('data-graphviz-failure', 'timeout');
        errDiv.innerHTML = `<div class="graphviz-error-title">${escapeHtml(isTimeout ? lbl.graphvizTimeoutError : lbl.graphvizError)}</div>` +
            `<p class="graphviz-error-guidance">${escapeHtml(isTimeout ? lbl.graphvizTimeoutGuidance : lbl.graphvizErrorGuidance)}</p>` +
            `<details class="graphviz-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>` +
            `<pre class="graphviz-error-message">${escapeHtml(detailMessage)}</pre></details>`;
        copySourceRange(pre, errDiv);
        markRendererOwned(errDiv, 'error-node');
        markRendererOwned(errDiv, 'diagnostic-notice');
        pre.insertAdjacentElement('afterend', errDiv);
        return true;
    };

    const reservedGraphvizIds = collectReservedDocumentIds(outputDiv ? [outputDiv] : roots);
    for (let blockIdx = 0; blockIdx < dotBlocks.length; blockIdx++) {
        const block = dotBlocks[blockIdx];
        if (!isStillActive()) return;
        // Yield between blocks so document supersession, Follow stop, or render cancellation
        // can interrupt multi-diagram batches without waiting for all layouts to finish (R52 W-03).
        if (blockIdx > 0 && !(await yieldMacrotaskIfCurrent(isStillActive, signal))) return;
        const pre = block.parentElement;
        if (!pre || !pre.isConnected) continue;
        const rawSrc = extractCodeElementText(block);
        const src = rawSrc.trim();
        const lang = block.classList.contains('language-graphviz') ? 'graphviz' : 'dot';
        if (!src) {
            const lbl = rendererLabels();
            if (!(await mountGraphvizError(pre, lbl.emptyGraphvizSource))) return;
            continue;
        }
        if (initialBlockIndex + blockIdx >= GRAPHVIZ_BUDGET.maxBlocksPerRender) {
            logToSwift('[Graphviz] Block count budget exceeded');
            if (!(await mountGraphvizError(pre, `Graphviz diagram exceeds ${GRAPHVIZ_BUDGET.maxBlocksPerRender} diagrams per document budget.`))) return;
            continue;
        }
        const budgetViolation = validateGraphvizDotBudget(src, GRAPHVIZ_BUDGET);
        if (budgetViolation) {
            logToSwift('[Graphviz] Layout complexity budget exceeded');
            if (!(await mountGraphvizError(pre, budgetViolation))) return;
            continue;
        }
        const remainingMs = renderDeadline - Date.now();
        if (remainingMs <= 0) {
            logToSwift('[Graphviz] Layout deadline exceeded');
            if (!(await mountGraphvizError(pre, `Graphviz layout timed out after ${Math.round(totalBudgetMs)}ms`, { isTimeout: true }))) return;
            continue;
        }
        try {
            // R46 F-03, R61 W-F07/W-F08: Supply image geometry to Graphviz WASM for referenced
            // images while distinguishing candidate registrations from effective required images
            // so overridden/unused defaults never reject valid graphs.
            const { candidateRefs: dotCandidateRefs, requiredRefs: dotRequiredRefs } = analyzeGraphvizImageRefs(src);
            const requiredSet = new Set(dotRequiredRefs);
            let dotImages: Array<{ path: string; width: string; height: string }> | undefined;
            if (dotCandidateRefs.length > 0) {
                dotImages = [];
                for (const ref of dotCandidateRefs) {
                    const resolvedInfo = options?.resolveImage?.(ref);
                    if (resolvedInfo && !resolvedInfo.isSupported) {
                        if (requiredSet.has(ref)) {
                            throw new Error(`Unsupported Graphviz image reference: ${ref}`);
                        }
                        continue;
                    }
                    const resolvedUrl = resolvedInfo?.resolved ?? ref;
                    const dims = /^data:image\//i.test(resolvedUrl)
                        ? parseDataUriImageDimensions(resolvedUrl)
                        : null;
                    dotImages.push({
                        path: ref,
                        width: dims?.width ?? '48px',
                        height: dims?.height ?? '48px',
                    });
                }
            }
            const dotOpts = dotImages && dotImages.length > 0 ? { images: dotImages } : undefined;
            let svgStr: string;
            if (options?.dotExecutor) {
                svgStr = await raceWithGraphvizDeadline(
                    async () => await options.dotExecutor!(src, 'svg', dotOpts, {
                        signal,
                        timeoutMs: Math.max(1, renderDeadline - Date.now()),
                    }),
                    isStillActive,
                    signal,
                    remainingMs
                );
            } else {
                // R54 W-03: Never execute uninterruptible synchronous Graphviz WASM on the UI
                // thread when a terminateable Web Worker cannot be created; fail with a bounded,
                // actionable renderer error instead so the deadline can never be bypassed.
                const workerOutcome = await executeGraphvizInWorker(
                    src,
                    dotOpts,
                    isStillActive,
                    signal,
                    remainingMs,
                    options?.workerFactory
                );
                if (!workerOutcome.usedWorker) {
                    throw new Error('Graphviz diagram rendering requires Web Worker support to stay responsive.');
                }
                svgStr = workerOutcome.svg;
            }
            if (!isStillActive()) return;
            if (protectSelection && outputDiv && !await waitForSafeTargetsCommitExcludingBudget(() => [pre as HTMLElement], isStillActive, extendGraphvizDeadline)) return;
            if (!isStillActive()) return;
            if (!pre.isConnected) continue;
            const wrapper = document.createElement('div');
            wrapper.className = 'graphviz-diagram';
            rememberDiagramSource(wrapper, lang, rawSrc);
            wrapper.innerHTML = sanitizeDiagramHTML(svgStr);
            const gvSvg = wrapper.querySelector('svg');
            if (!gvSvg) {
                const lbl = rendererLabels();
                if (!(await mountGraphvizError(pre, lbl.emptyGraphvizSource))) return;
                continue;
            }
            if (dotRequiredRefs.length > 0) {
                // R62 W-F01: Compare every required visible image path against the emitted `<image>`
                // hrefs before URL rewriting so a layout that drops one of several required images
                // surfaces a diagram error and blocks export instead of reporting ready.
                const XLINK_NS = 'http://www.w3.org/1999/xlink';
                const emittedHrefs = new Set<string>();
                for (const imgEl of Array.from(gvSvg.querySelectorAll('image'))) {
                    const rawHref = imgEl.hasAttribute('href')
                        ? (imgEl.getAttribute('href') ?? '')
                        : (imgEl.getAttributeNS(XLINK_NS, 'href') ?? imgEl.getAttribute('xlink:href') ?? '');
                    if (rawHref) {
                        emittedHrefs.add(rawHref);
                        emittedHrefs.add(rawHref.trim());
                    }
                }
                const missingRequired = dotRequiredRefs.filter(
                    ref => !emittedHrefs.has(ref) && !emittedHrefs.has(ref.trim())
                );
                if (missingRequired.length > 0) {
                    throw new Error(`Graphviz layout omitted referenced image(s): ${missingRequired.join(', ')}`);
                }
            }
            namespaceGraphvizSVGIds(gvSvg, reservedGraphvizIds);
            transferAuthoredDiagramAttributes(pre, block, wrapper);
            pre.replaceWith(wrapper);
            onDiagramMounted?.(wrapper);
        } catch (err: unknown) {
            if (err instanceof GraphvizCancelledError || !isStillActive()) return;
            if (err instanceof GraphvizModuleLoadError) {
                logToSwift('[Graphviz] Failed to load module');
                if (protectSelection && outputDiv && !await waitForSafeTargetsCommitExcludingBudget(() => [pre], isStillActive, extendGraphvizDeadline)) return;
                if (!isStillActive() || !pre.isConnected) continue;
                pre.classList.add('graphviz-error', 'module-load-error');
                markRendererOwned(pre, 'error-node');
                continue;
            }
            const isTimeout = err instanceof GraphvizTimeoutError;
            const msg = err instanceof Error ? err.message : String(err);
            logToSwift(isTimeout ? '[Graphviz] Layout timed out' : '[Graphviz] Render error');
            if (!(await mountGraphvizError(pre, msg, { isTimeout }))) return;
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
    options?: {
        signal?: AbortSignal;
        typstSources?: ReadonlyMap<string, string>;
        onlyRegisteredPlaceholders?: boolean;
        timeoutMs?: number;
    }
): Promise<void> {
    const isAdmittedPlaceholder = (el: Element): boolean => {
        if (options?.onlyRegisteredPlaceholders) {
            return isRendererOwned(el, 'typst-placeholder');
        }
        return el.hasAttribute('data-typst-id') || el.hasAttribute('data-typst-source');
    };
    const soleEnclosingPreFence = (placeholder: Element): HTMLElement | null => {
        const pre = placeholder.closest('pre');
        if (!pre) return null;
        // Only replace an enclosing `<pre>` when `placeholder` (optionally wrapped in a sole `<code>`)
        // accounts for all non-whitespace children of `<pre>`, never erasing surrounding example text (W25-11).
        const hasOnlyChild = (parent: Element, target: Element): boolean => {
            for (const child of Array.from(parent.childNodes)) {
                if (child === target) continue;
                if (child.nodeType === Node.TEXT_NODE && !(child.textContent || '').trim()) continue;
                return false;
            }
            return true;
        };
        if (placeholder.parentElement === pre) {
            return hasOnlyChild(pre, placeholder) ? pre : null;
        }
        const parent = placeholder.parentElement;
        if (parent && parent.tagName === 'CODE' && parent.parentElement === pre) {
            return hasOnlyChild(parent, placeholder) && hasOnlyChild(pre, parent) ? pre : null;
        }
        return null;
    };
    const typstPlaceholders = queryRoots(roots, '.typst-placeholder').filter(
        el => isAdmittedPlaceholder(el) && !isAuthorHiddenElement(el, outputDiv, { includeAriaHidden: false })
    );
    if (typstPlaceholders.length === 0) return;

    const resolvePlaceholderSource = (placeholder: Element): { found: boolean; source: string } => {
        const tokenId = placeholder.getAttribute('data-typst-id');
        if (tokenId !== null) {
            if (options?.typstSources?.has(tokenId)) {
                return { found: true, source: options.typstSources.get(tokenId)! };
            }
            return { found: false, source: '' };
        }
        if (placeholder.hasAttribute('data-typst-source')) {
            return { found: true, source: placeholder.getAttribute('data-typst-source') || '' };
        }
        return { found: false, source: '' };
    };

    const signal = options?.signal;
    const totalBudgetMs = options?.timeoutMs ?? defaultTypstTimeoutMs;
    let stageDeadline = Date.now() + Math.max(1, totalBudgetMs);
    const extendTypstDeadline = (pausedMs: number) => { stageDeadline += pausedMs; };
    const isStillActive = () => isCurrent() && !signal?.aborted;
    if (!isStillActive()) return;

    const loadTypstRenderer = typstRendererLoaderForTesting ?? (() => import('./typst-renderer'));
    try {
        // R56 F-01: Bound lazy typst-renderer chunk loading and all Typst blocks under one shared
        // stage deadline + AbortSignal so stalled chunk fetches never leave renders pending.
        const { renderTypstBlock } = await raceWithMermaidDeadline(
            loadTypstRenderer,
            isStillActive,
            signal,
            stageDeadline - Date.now()
        );
        if (!isStillActive()) return;
        // R61 W-F14: Collect reserved document IDs lazily ONCE per render pass and update
        // incrementally as each Typst SVG mounts so N headings + N formulas stays O(N).
        let reservedTypstIds: Set<string> | null = null;
        for (const placeholder of typstPlaceholders) {
            if (!isStillActive()) return;
            const resolved = resolvePlaceholderSource(placeholder);
            const lang = placeholder.getAttribute('data-typst-lang') || 'typst';
            const getTypstTarget = (): HTMLElement[] => {
                const host = (soleEnclosingPreFence(placeholder) ?? placeholder) as HTMLElement;
                return host.isConnected ? [host] : [];
            };
            if (!resolved.found) {
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(getTypstTarget, isStillActive, extendTypstDeadline)) return;
                if (!isStillActive() || !placeholder.isConnected) continue;
                logToSwift('JS Typst source entry missing');
                const errWrap = document.createElement('div');
                errWrap.className = 'typst-math-block typst-error';
                errWrap.innerHTML = `<div class="typst-error-title">${rendererLabels().typstRenderError}</div>`;
                const fence = soleEnclosingPreFence(placeholder);
                copySourceRange(fence ?? placeholder, errWrap);
                markRendererOwned(errWrap, 'error-node');
                markDiagramErrorChromeAsDiagnostic(errWrap);
                if (fence && fence.isConnected) fence.replaceWith(errWrap);
                else placeholder.replaceWith(errWrap);
                continue;
            }
            const source = resolved.source;
            try {
                const remainingForBlock = stageDeadline - Date.now();
                if (remainingForBlock <= 0) {
                    const timeoutErr = new Error(`Typst rendering timed out after ${Math.round(totalBudgetMs)}ms`);
                    timeoutErr.name = 'TypstStageTimeoutError';
                    throw timeoutErr;
                }
                const rendered = await renderTypstBlock(source, context, outputDiv, isStillActive, signal, remainingForBlock);
                // R53 W-02: Treat `signal.aborted` as a strict publication fence and never replace
                // a live placeholder with empty or canceled Typst output.
                if (!isStillActive()) return;
                if (!rendered.trim()) continue;
                const block = document.createElement('div');
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(getTypstTarget, isStillActive, extendTypstDeadline)) return;
                if (!isStillActive() || !placeholder.isConnected) continue;
                // WR-17: Reserve document and previously mounted IDs before inserting native Typst
                // SVGs so shared glyph definitions (e.g. `g6TFdZA4L`) never collide across multiple
                // Typst blocks or authored document anchors.
                const typstTemplate = document.createElement('template');
                typstTemplate.innerHTML = rendered;
                if (typstTemplate.content.querySelector('svg')) {
                    if (reservedTypstIds === null) {
                        const focusDialogForTypst = document.querySelector('body > section#diagram-focus[role="dialog"]');
                        reservedTypstIds = collectReservedDocumentIds(
                            focusDialogForTypst ? [outputDiv, focusDialogForTypst] : [outputDiv]
                        );
                    }
                    ensureUniqueSvgIds(typstTemplate.content, reservedTypstIds, `flux-typst-${++typstSvgIdCounter}`);
                }
                block.appendChild(typstTemplate.content);
                block.querySelectorAll('.typst-error').forEach(el => {
                    markRendererOwned(el, 'error-node');
                    markDiagramErrorChromeAsDiagnostic(el);
                });
                rememberDiagramSource(block, lang, source);
                // Also register source on the inner `.typst-math-block` printed node (W23-04).
                block.querySelectorAll('.typst-math-block').forEach(inner => rememberDiagramSource(inner, lang, source));
                const fence = soleEnclosingPreFence(placeholder);
                if (fence) {
                    copySourceRange(fence, block);
                    fence.replaceWith(block);
                } else {
                    copySourceRange(placeholder, block);
                    placeholder.replaceWith(block);
                }
                onDiagramMounted?.(block);
            } catch (err: unknown) {
                if (!isStillActive()) return;
                if (protectSelection && !await waitForSafeTargetsCommitExcludingBudget(getTypstTarget, isStillActive, extendTypstDeadline)) return;
                if (!isStillActive() || !placeholder.isConnected) continue;
                const isTimeout = err instanceof Error && (err.name === 'TypstTimeoutError' || err.name === 'TypstStageTimeoutError');
                logToSwift(isTimeout ? 'JS Typst render timed out' : 'JS Typst render error');
                const lbl = rendererLabels();
                const errWrap = document.createElement('div');
                errWrap.className = isTimeout ? 'typst-math-block typst-error typst-timeout-error' : 'typst-math-block typst-error';
                if (isTimeout) errWrap.setAttribute('data-typst-failure', 'timeout');
                const errDetail = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
                errWrap.innerHTML = `<div class="typst-error-title">${escapeHtml(isTimeout ? lbl.typstTimeoutError : lbl.typstRenderError)}</div>` +
                    `<p class="typst-error-guidance">${escapeHtml(isTimeout ? lbl.typstTimeoutGuidance : lbl.typstErrorGuidance)}</p>` +
                    `<details class="typst-error-details"><summary>${escapeHtml(lbl.technicalDetails)}</summary>` +
                    `<pre class="typst-error-message">${escapeHtml(errDetail)}</pre>` +
                    `<pre class="typst-error-source">${escapeHtml(source)}</pre></details>`;
                const fence = soleEnclosingPreFence(placeholder);
                copySourceRange(fence ?? placeholder, errWrap);
                markRendererOwned(errWrap, 'error-node');
                markDiagramErrorChromeAsDiagnostic(errWrap);
                if (fence && fence.isConnected) {
                    fence.replaceWith(errWrap);
                } else {
                    placeholder.replaceWith(errWrap);
                }
            }
        }
    } catch (loadErr) {
        if (loadErr instanceof MermaidCancelledError || !isStillActive()) return;
        logToSwift('JS Error loading typst-renderer');
        const getRemainingTargets = (): HTMLElement[] => {
            const set = new Set<HTMLElement>();
            for (const block of [...typstPlaceholders, ...Array.from(outputDiv.querySelectorAll('.typst-placeholder')).filter(isAdmittedPlaceholder)]) {
                if (!block.isConnected) continue;
                set.add((soleEnclosingPreFence(block) ?? block) as HTMLElement);
            }
            return Array.from(set);
        };
        if (protectSelection && !await waitForSafeTargetsCommit(getRemainingTargets, isStillActive)) return;
        if (isStillActive()) {
            const labels = rendererLabels();
            const remaining = new Set<Element>([
                ...typstPlaceholders,
                ...Array.from(outputDiv.querySelectorAll('.typst-placeholder')).filter(isAdmittedPlaceholder),
            ]);
            remaining.forEach(block => {
                if (!block.isConnected) return;
                const resolved = resolvePlaceholderSource(block);
                const source = resolved.source;
                const errWrap = document.createElement('div');
                errWrap.className = 'typst-math-block typst-error module-load-error';
                errWrap.innerHTML = `<div class="typst-error-title">${escapeHtml(labels.typstModuleUnavailable)}</div>` +
                    `<details class="typst-error-details"><summary>${escapeHtml(labels.showSourceCode)}</summary>` +
                    `<pre class="typst-error-source">${escapeHtml(source)}</pre></details>`;
                const fence = soleEnclosingPreFence(block);
                copySourceRange(fence ?? block, errWrap);
                markRendererOwned(errWrap, 'error-node');
                markDiagramErrorChromeAsDiagnostic(errWrap);
                if (fence && fence.isConnected) {
                    fence.replaceWith(errWrap);
                } else {
                    block.replaceWith(errWrap);
                }
            });
        }
    }
}
