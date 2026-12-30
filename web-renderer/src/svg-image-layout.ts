interface SVGMetrics { width: number; height?: number; textWidthInEm?: number }

export function parseSVGLengthPx(value: string | null): number | undefined {
    const match = value?.trim().match(/^([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)(px|pt|pc|in|cm|mm|q)?$/i);
    if (!match) return undefined;
    const factors: Record<string, number> = {
        px: 1,
        pt: 96 / 72,
        pc: 16,
        in: 96,
        cm: 96 / 2.54,
        mm: 96 / 25.4,
        q: 96 / 101.6,
    };
    const number = Number(match[1]) * (factors[match[2]?.toLowerCase() || 'px'] || 1);
    return Number.isFinite(number) && number > 0 ? number : undefined;
}

function parseViewBox(svg: SVGSVGElement): [number, number, number, number] | null {
    const box = (svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(Number);
    if (box.length === 4 && box.every(Number.isFinite) && box[2] > 0 && box[3] > 0) {
        return [box[0], box[1], box[2], box[3]];
    }
    return null;
}

function stripCSSComments(raw: string): string {
    let out = '';
    let i = 0;
    let quote: '"' | "'" | null = null;
    while (i < raw.length) {
        const ch = raw[i];
        if (quote) {
            if (ch === '\\' && i + 1 < raw.length) {
                out += raw.slice(i, i + 2);
                i += 2;
                continue;
            }
            if (ch === quote) quote = null;
            out += ch;
            i++;
            continue;
        }
        if (ch === '"' || ch === "'") {
            quote = ch;
            out += ch;
            i++;
            continue;
        }
        if (ch === '/' && raw[i + 1] === '*') {
            const end = raw.indexOf('*/', i + 2);
            out += ' ';
            if (end < 0) break;
            i = end + 2;
            continue;
        }
        out += ch;
        i++;
    }
    return out;
}

function splitCSSDeclarations(raw: string): string[] {
    const stripped = stripCSSComments(raw);
    const parts: string[] = [];
    let start = 0;
    let quote: '"' | "'" | null = null;
    let parenDepth = 0;
    for (let i = 0; i < stripped.length; i++) {
        const ch = stripped[i];
        if (quote) {
            if (ch === '\\' && i + 1 < stripped.length) { i++; continue; }
            if (ch === quote) quote = null;
            continue;
        }
        if (ch === '"' || ch === "'") { quote = ch; continue; }
        if (ch === '(') { parenDepth++; continue; }
        if (ch === ')' && parenDepth > 0) { parenDepth--; continue; }
        if (ch === ';' && parenDepth === 0) {
            parts.push(stripped.slice(start, i));
            start = i + 1;
        }
    }
    if (start < stripped.length) parts.push(stripped.slice(start));
    return parts;
}

function isValidCSSLengthPropValue(prop: string, value: string): boolean {
    const lower = value.trim().toLowerCase();
    if (!lower) return false;
    if (lower === 'initial' || lower === 'inherit' || lower === 'unset' || lower === 'revert') return true;
    if ((prop === 'width' || prop === 'height') && lower === 'auto') return true;
    if (prop === 'max-width' && lower === 'none') return true;
    if (/^(?:calc|min|max|clamp)\([\s\S]+\)$/.test(lower)) return true;
    if (/^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?(?:px|pt|pc|in|cm|mm|q|em|rem|ex|ch|vw|vh|vmin|vmax|%)$/i.test(lower)) {
        return true;
    }
    return parseSVGLengthPx(lower) !== undefined || /^[+-]?(?:0+(?:\.0*)?|\.0+)$/.test(lower);
}

function parseInlineStyleProp(svg: SVGSVGElement, prop: string): string | null {
    const raw = svg.getAttribute('style');
    if (!raw) return null;
    const target = prop.toLowerCase();
    let normalVal: string | null = null;
    let importantVal: string | null = null;
    for (const part of splitCSSDeclarations(raw)) {
        const colon = part.indexOf(':');
        if (colon < 0) continue;
        const name = part.slice(0, colon).trim().toLowerCase();
        if (name !== target) continue;
        const rawVal = part.slice(colon + 1).trim();
        const imp = /\s*!\s*important\s*$/i.test(rawVal);
        const cleaned = rawVal.replace(/\s*!\s*important\s*$/i, '').trim();
        if (!cleaned || !isValidCSSLengthPropValue(target, cleaned)) continue;
        if (imp) importantVal = cleaned;
        else normalVal = cleaned;
    }
    return importantVal ?? normalVal;
}

/**
 * Resolves authored display/export pixel dimensions per CSS/SVG cascade (W7-08, W8-08):
 * resolvable inline CSS `style` lengths take precedence over presentation attributes (`width`/`height`),
 * which take precedence over logical `viewBox` user units. `viewBox` supplies missing aspect ratio
 * or fallback dimensions when explicit pixel lengths are absent.
 */
export function resolveSVGExportDimensions(svg: SVGSVGElement): { width: number; height: number } | null {
    const rawInlineWidth = parseInlineStyleProp(svg, 'width');
    const rawInlineHeight = parseInlineStyleProp(svg, 'height');
    // Distinguish explicit inline CSS `auto` from an absent declaration so higher-priority
    // `height: auto` / `width: auto` overrides presentation attributes and derives the
    // remaining dimension from `viewBox` (W22-18).
    const inlineWidthIsAuto = rawInlineWidth?.trim().toLowerCase() === 'auto';
    const inlineHeightIsAuto = rawInlineHeight?.trim().toLowerCase() === 'auto';
    const inlineWidth = inlineWidthIsAuto ? undefined : parseSVGLengthPx(rawInlineWidth);
    const inlineHeight = inlineHeightIsAuto ? undefined : parseSVGLengthPx(rawInlineHeight);
    const explicitWidth = inlineWidth ?? (inlineWidthIsAuto ? undefined : parseSVGLengthPx(svg.getAttribute('width')));
    const explicitHeight = inlineHeight ?? (inlineHeightIsAuto ? undefined : parseSVGLengthPx(svg.getAttribute('height')));
    const box = parseViewBox(svg);
    if (explicitWidth !== undefined && explicitHeight !== undefined) {
        return { width: explicitWidth, height: explicitHeight };
    }
    if (explicitWidth !== undefined && box) {
        return { width: explicitWidth, height: explicitWidth * box[3] / box[2] };
    }
    if (explicitHeight !== undefined && box) {
        return { width: explicitHeight * box[2] / box[3], height: explicitHeight };
    }
    if (box) {
        return { width: box[2], height: box[3] };
    }
    return null;
}

function pixels(value: string | null): number | undefined {
    return parseSVGLengthPx(value);
}

function splitDataURLFragment(source: string): { base: string; fragment: string } {
    if (!/^data:image\/svg\+xml[;,]/i.test(source)) return { base: source, fragment: '' };
    const comma = source.indexOf(',');
    if (comma < 0) return { base: source, fragment: '' };
    const payload = source.slice(comma + 1);
    // In a base64 or URI-encoded SVG data URL, `#` cannot legally appear in base64 or encoded UTF-8 payload,
    // so a trailing `#...` is an SVG fragment identifier (e.g. `#detail` or `#svgView(...)`).
    const hash = payload.indexOf('#');
    if (hash < 0) return { base: source, fragment: '' };
    return { base: source.slice(0, comma + 1 + hash), fragment: payload.slice(hash) };
}

/** Read geometry only. The parsed document is never mounted or executed. */
function readSVG(source: string): SVGSVGElement | undefined {
    const { base } = splitDataURLFragment(source);
    if (!/^data:image\/svg\+xml[;,]/i.test(base) || base.length > 12 * 1024 * 1024) return undefined;
    try {
        const comma = base.indexOf(',');
        const header = base.slice(0, comma);
        const payload = base.slice(comma + 1);
        const xml = /;base64$/i.test(header)
            ? new TextDecoder().decode(Uint8Array.from(atob(payload), c => c.charCodeAt(0)))
            : decodeURIComponent(payload);
        if (/<!DOCTYPE|<!ENTITY/i.test(xml)) return undefined;
        const doc = new DOMParser().parseFromString(xml, 'image/svg+xml');
        const svg = doc.documentElement;
        if (svg.localName !== 'svg' || doc.querySelector('parsererror')) return undefined;
        return svg as unknown as SVGSVGElement;
    } catch { return undefined; }
}

function metricsForSVG(svg: SVGSVGElement): SVGMetrics | undefined {
    const box = parseViewBox(svg);
    const viewWidth = box ? box[2] : undefined;
    const viewHeight = box ? box[3] : undefined;
    const rawInlineWidth = parseInlineStyleProp(svg, 'width');
    const rawInlineHeight = parseInlineStyleProp(svg, 'height');
    const inlineWidthIsAuto = rawInlineWidth?.trim().toLowerCase() === 'auto';
    const inlineHeightIsAuto = rawInlineHeight?.trim().toLowerCase() === 'auto';
    const inlineWidth = inlineWidthIsAuto ? undefined : pixels(rawInlineWidth);
    const inlineHeight = inlineHeightIsAuto ? undefined : pixels(rawInlineHeight);
    const explicitWidth = inlineWidth ?? (inlineWidthIsAuto ? undefined : pixels(svg.getAttribute('width')));
    const explicitHeight = inlineHeight ?? (inlineHeightIsAuto ? undefined : pixels(svg.getAttribute('height')));
    const declaredMax = pixels(parseInlineStyleProp(svg, 'max-width'));

    // Prefer authored CSS dimensions over logical viewBox user units (W7-08).
    // Only fall back to viewBox width when no explicit CSS width (e.g. `width="100%"` or omitted) is given.
    let baseWidth: number | undefined;
    let baseHeight: number | undefined;
    if (explicitWidth !== undefined && explicitHeight !== undefined) {
        baseWidth = explicitWidth;
        baseHeight = explicitHeight;
    } else if (explicitWidth !== undefined) {
        baseWidth = explicitWidth;
        baseHeight = (viewWidth && viewHeight) ? (explicitWidth * viewHeight / viewWidth) : undefined;
    } else if (explicitHeight !== undefined && viewWidth && viewHeight) {
        baseWidth = explicitHeight * viewWidth / viewHeight;
        baseHeight = explicitHeight;
    } else if (viewWidth !== undefined && viewHeight !== undefined) {
        baseWidth = viewWidth;
        baseHeight = viewHeight;
    }
    if (baseWidth === undefined && declaredMax !== undefined) {
        baseWidth = declaredMax;
    }
    if (!baseWidth) return undefined;

    let width = baseWidth;
    let height = baseHeight;
    if (declaredMax !== undefined && declaredMax < width) {
        if (height !== undefined) height = height * (declaredMax / width);
        width = declaredMax;
    }

    if (!svg.querySelector('text, tspan, foreignObject')) {
        return height !== undefined ? { width, height } : { width };
    }
    // A conservative cap from declared font sizes, including embedded CSS and root SVG attributes (R63 W-F14).
    // This is metadata, not computed CSS: no external styles/fonts are fetched.
    const fontNodes = [
        ...((svg.hasAttribute('style') || svg.hasAttribute('font-size')) ? [svg] : []),
        ...Array.from(svg.querySelectorAll('style, [style], [font-size]')),
    ];
    const declarations = stripCSSComments(
        fontNodes
            .flatMap(node => [node.localName === 'style' ? node.textContent || '' : node.getAttribute('style') || '', `font-size:${node.getAttribute('font-size') || ''}`]).join(';')
    );
    const values = Array.from(declarations.matchAll(/font-size\s*:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)\s*(px|pt|pc|in|cm|mm|q|em|rem|%)?(?=\s*[;}!]|\s*$)/gi));
    let font = 16;
    for (const match of values) {
        if (!match[2] || /^(px|pt|pc|in|cm|mm|q)$/i.test(match[2])) font = Math.max(font, pixels(match[1] + (match[2] || 'px')) || 16);
    }
    let relative = 1;
    for (const match of values) {
        if (/^(em|rem|%)$/i.test(match[2] || '')) relative = Math.max(relative, Number(match[1]) / (match[2] === '%' ? 100 : 1));
    }
    const textWidthInEm = (viewWidth || width) / (font * relative);
    return height !== undefined ? { width, height, textWidthInEm } : { width, textWidthInEm };
}

export function svgImageMetrics(source: string): { width: number; textWidthInEm?: number } | undefined {
    const svg = readSVG(source);
    const m = svg ? metricsForSVG(svg) : undefined;
    if (!m) return undefined;
    return m.textWidthInEm !== undefined ? { width: m.width, textWidthInEm: m.textWidthInEm } : { width: m.width };
}

import { isAuthorHiddenElement } from './authored-visibility';

/** Center a diagram paragraph without turning inline icons into blocks. */
function centerStandaloneSVG(img: HTMLImageElement): void {
    if (isAuthorHiddenElement(img, undefined, { includeAriaHidden: false })) return;
    const onlyChild = (parent: Element, child: Element) => Array.from(parent.childNodes).every(node =>
        node === child || node.nodeType === Node.COMMENT_NODE || (node.nodeType === Node.TEXT_NODE && !node.textContent?.trim()));
    const container = img.parentElement;
    const linked = container?.tagName === 'A' && onlyChild(container, img);
    const paragraph = linked ? container.parentElement : container;
    if (paragraph?.tagName !== 'P' || !onlyChild(paragraph, linked ? container : img)) return;
    if (img.style.cssFloat || img.style.position || img.style.display || img.style.margin || img.style.marginLeft || img.style.marginRight || img.style.marginInline) return;
    for (let node: HTMLElement | null = img; node; node = node.parentElement) {
        if (node.hasAttribute('align') || node.style.textAlign) return;
    }
    // Also respect class-based author alignment. Default start/left in a plain
    // paragraph remains eligible; explicit inline/attribute left was checked above.
    if (['right', 'center', 'end'].includes(getComputedStyle(paragraph).textAlign)) return;
    img.classList.add('svg-standalone');
}

export function constrainSVGImage(img: HTMLImageElement, source: string): string {
    const { fragment } = splitDataURLFragment(source);
    const svg = readSVG(source);
    // Require the real SVG namespace and a CSS style interface before mutating dimensions so
    // unqualified `<svg>` XML roots fall back cleanly to ordinary image loading/error paths (W26-01).
    const validSvgRoot = !!svg
        && svg.namespaceURI === 'http://www.w3.org/2000/svg'
        && typeof svg.style?.setProperty === 'function';
    const metrics = validSvgRoot ? metricsForSVG(svg!) : undefined;
    if (metrics && svg && validSvgRoot) {
        img.classList.add('svg-image');
        centerStandaloneSVG(img);
        const limits = ['100%', `${metrics.width}px`];
        if (metrics.textWidthInEm) limits.push(`${metrics.textWidthInEm}em`);
        if (img.style.maxWidth && img.style.maxWidth !== 'none') limits.push(img.style.maxWidth);
        img.style.maxWidth = `min(${limits.join(', ')})`;
        const box = parseViewBox(svg);
        if (box && metrics.height !== undefined) {
            // WebKit can scale the viewport and the drawing independently for
            // percentage-sized SVG images. Preserve authored CSS dimensions and aspect ratio
            // (including non-uniform `preserveAspectRatio="none"`), using viewBox aspect only
            // when explicit height was omitted (W7-08).
            const width = metrics.width;
            const height = metrics.height;
            svg.setAttribute('width', String(width));
            svg.setAttribute('height', String(height));
            svg.style.setProperty('width', `${width}px`, 'important');
            svg.style.setProperty('height', `${height}px`, 'important');
            // Preserve meaningful SVG view fragments (e.g. `#detail`) on normalized data URLs.
            return 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(svg)) + fragment;
        }
        return source;
    }
    // Non-inlined SVGs retain image isolation too. Use only the browser's
    // decoded intrinsic size rather than adding cross-origin/resource fetches.
    if (!/^data:image\/svg\+xml[;,]/i.test(source) && !/\.svg(?:[?#]|$)/i.test(source)) return source;
    img.classList.add('svg-image');
    centerStandaloneSVG(img);
    const size = () => {
        if (img.naturalWidth > 0 && !img.style.maxWidth) img.style.maxWidth = `min(100%, ${img.naturalWidth}px)`;
    };
    img.addEventListener('load', size, { once: true });
    if (img.complete) size();
    return source;
}
