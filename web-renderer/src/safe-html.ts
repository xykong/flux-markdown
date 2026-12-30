import DOMPurify from 'dompurify';
import { eligiblePrecedingPictureSources, isLocalFileURL, isValidSrcsetDescriptor, parseSrcset } from './image-source';

export function sanitizeMathHTML(html: string): string {
    return sanitizeMathOutput(html).html;
}

export function sanitizeMathOutput(html: string): { html: string; ids: string[]; links: string[]; paths: number; formulas: number; blockedResources: boolean } {
    const fragment = DOMPurify.sanitize(html, {
        USE_PROFILES: { html: true, svg: true, mathMl: true },
        ADD_TAGS: ['mjx-container', 'mjx-assistive-mml', 'use'],
        ADD_ATTR: ['jax', 'display', 'overflow'],
        FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'input', 'button', 'textarea', 'select', 'base', 'link', 'meta', 'foreignObject', 'img', 'image', 'mglyph', 'audio', 'video', 'source', 'template'],
        FORBID_ATTR: ['srcdoc', 'name', 'autofocus', 'data-flux-ui-control', 'data-invalid-image-source', 'background', 'poster'],
        RETURN_DOM_FRAGMENT: true,
    }) ?? document.createDocumentFragment();
    // FORBID_TAGS / FORBID_ATTR enforce the boundary. Removal metadata only tells callers
    // that a formula lost visible resource content and must not appear complete.
    const blockedResources = DOMPurify.removed.some(item =>
        ('element' in item && item.element instanceof Element && /^(?:.*:)?(?:image|mglyph|img)$/i.test(item.element.localName))
        || ('attribute' in item && item.attribute instanceof Attr && /^(?:background|poster)$/i.test(item.attribute.localName))
    );
    const identities = new Map<string, Element[]>();
    fragment.querySelectorAll('[id]').forEach(node => {
        const id = node.getAttribute('id')!;
        identities.set(id, [...(identities.get(id) || []), node]);
    });
    const isValidMathUse = (startUse: Element): boolean => {
        let budget = 256;
        const visit = (useNode: Element, visiting: Set<Element>, depth: number): boolean => {
            if (depth > 8 || budget <= 0) return false;
            budget--;
            const refs = Array.from(useNode.attributes).filter(attr => attr.localName === 'href').map(attr => attr.value);
            if (refs.length === 0 || new Set(refs).size !== 1) return false;
            const ref = refs[0];
            if (!/^#[^\s#]+$/.test(ref)) return false;
            const targets = identities.get(ref.slice(1));
            if (!targets || targets.length !== 1) return false;
            const target = targets[0];
            if (!target.matches('path, g') || !target.closest('defs')) return false;
            if (target === useNode || target.contains(useNode) || visiting.has(target)) return false;
            for (const ancestor of visiting) {
                if (target.contains(ancestor)) return false;
            }
            visiting.add(target);
            try {
                for (const nestedUse of Array.from(target.querySelectorAll('use'))) {
                    if (visiting.has(nestedUse)) return false;
                    visiting.add(nestedUse);
                    const ok = visit(nestedUse, visiting, depth + 1);
                    visiting.delete(nestedUse);
                    if (!ok) return false;
                }
                return true;
            } finally {
                visiting.delete(target);
            }
        };
        return visit(startUse, new Set<Element>([startUse]), 0);
    };
    let mathRemovedUse = true;
    while (mathRemovedUse) {
        mathRemovedUse = false;
        const useNodes = Array.from(fragment.querySelectorAll('use'));
        const toRemove = useNodes.filter(node => !isValidMathUse(node));
        for (const node of toRemove) {
            const removedId = node.getAttribute('id');
            node.remove();
            if (removedId) {
                const list = identities.get(removedId)?.filter(el => el !== node);
                if (list && list.length > 0) identities.set(removedId, list);
                else identities.delete(removedId);
                mathRemovedUse = true;
            }
        }
    }
    // Math links are internal `#...` references across both `<a>` and MathML `[href]`.
    // Their actual targets are validated by the document session after collection.
    const links: string[] = [];
    fragment.querySelectorAll('*').forEach(node => {
        if (node.localName.toLowerCase() === 'use') return;
        const hrefAttrs = Array.from(node.attributes).filter(attr => attr.localName === 'href');
        if (hrefAttrs.length === 0) return;
        let standardHref: string | null = null;
        let xlinkHref: string | null = null;
        for (const attribute of hrefAttrs) {
            if (!/^#[^\s#]+$/.test(attribute.value)) {
                node.removeAttributeNode(attribute);
            } else if (attribute.namespaceURI === XLINK_NS || attribute.name.toLowerCase() === 'xlink:href') {
                xlinkHref = attribute.value;
            } else {
                standardHref = attribute.value;
            }
        }
        const surviving = standardHref ?? xlinkHref;
        if (node.localName.toLowerCase() === 'a') {
            if (standardHref === null && xlinkHref !== null) {
                node.setAttribute('href', xlinkHref);
            }
            node.removeAttributeNS(XLINK_NS, 'href');
            node.removeAttribute('xlink:href');
        }
        if (surviving) {
            links.push(surviving);
        }
    });
    fragment.querySelectorAll('[style]').forEach(node => {
        if (/\\|url\s*\(|(?:-webkit-)?image-set\s*\(|@import|expression\s*\(/i.test(node.getAttribute('style') || '')) {
            node.removeAttribute('style');
        }
    });
    const ids = Array.from(fragment.querySelectorAll('[id]')).map(node => node.id);
    const paths = fragment.querySelectorAll('svg path').length;
    const formulas = fragment.querySelectorAll('mjx-container').length;
    const container = document.createElement('div');
    container.appendChild(fragment);
    return { html: container.innerHTML, ids, links, paths, formulas, blockedResources };
}

const ALLOWED_DOCUMENT_URI_RE = /^(?:(?:https?|mailto|local-md):|file:\/\/(?:localhost)?\/|[^a-z]|[a-z][a-z0-9+.\-]*(?:[^a-z0-9+.\-:]|$)|(?!javascript:|vbscript:|data:|file:)[a-z0-9+.\-_/\\.]+:\d{1,7}(?::\d{1,7})?$)/i;
const SAFE_DATA_IMAGE_URI_RE = /^data:image\/(?:png|apng|jpe?g|jfif|gif|webp|avif|bmp|x-icon|vnd\.microsoft\.icon|svg\+xml)(?:;[a-z0-9=+-]+)*,/i;

function isSafeSrcsetCandidateURL(url: string): boolean {
    if (!url || /[\u0000-\u001F\u007F]/.test(url)) return false;
    if (/^data:/i.test(url)) return SAFE_DATA_IMAGE_URI_RE.test(url);
    if (/^file:/i.test(url)) return isLocalFileURL(url);
    if (/^(?:javascript|vbscript|mailto):/i.test(url)) return false;
    return ALLOWED_DOCUMENT_URI_RE.test(url);
}

export function sanitizeSrcsetValue(raw: string): string | null {
    const accepted: string[] = [];
    for (const { url, descriptor } of parseSrcset(raw)) {
        if (!isSafeSrcsetCandidateURL(url)) continue;
        if (!isValidSrcsetDescriptor(descriptor)) continue;
        accepted.push(descriptor ? `${url} ${descriptor}` : url);
    }
    return accepted.length > 0 ? accepted.join(', ') : null;
}

const XLINK_NS = 'http://www.w3.org/1999/xlink';

/** Reads an anchor's destination honoring standard `href` before legacy `xlink:href` (W13-07). */
export function readAnchorHref(anchor: Element): string | null {
    const standard = anchor.getAttribute('href');
    if (standard !== null) return standard;
    return anchor.getAttributeNS(XLINK_NS, 'href') ?? anchor.getAttribute('xlink:href');
}

/** Normalizes sanitized SVG `<a>` links to a single standard `href` attribute so click, hover, and export stay unified (W13-07). */
function normalizeSVGAnchors(fragment: DocumentFragment): void {
    fragment.querySelectorAll('svg a').forEach(anchor => {
        const standard = anchor.getAttribute('href');
        const xlink = anchor.getAttributeNS(XLINK_NS, 'href') ?? anchor.getAttribute('xlink:href');
        if (standard === null && xlink !== null) {
            anchor.setAttribute('href', xlink);
        }
        anchor.removeAttributeNS(XLINK_NS, 'href');
        anchor.removeAttribute('xlink:href');
    });
}

/**
 * Decodes a local SVG fragment reference (`#...`) once via `decodeURIComponent` for ID lookup
 * and remapping, rejecting non-local, whitespace-containing, empty, or malformed percent-encoded
 * fragments (R61 W-F10).
 */
export function decodeLocalSVGFragmentId(rawHref: string): string | null {
    if (!rawHref || !/^#[^\s#]+$/.test(rawHref)) return null;
    const rawFrag = rawHref.slice(1);
    try {
        const decoded = decodeURIComponent(rawFrag);
        return decoded.length > 0 ? decoded : null;
    } catch {
        return null;
    }
}

/**
 * Validates inline document SVG `<use>` references strictly to unambiguous, cycle-free local
 * geometry defined inside the same enclosing `<svg>` root (W13-06, R61 W-F10). Never allows
 * external URLs. Returns true if any `<use>` element was dropped due to a missing, ambiguous,
 * malformed, cyclic, or external target.
 */
function validateLocalSVGUseReferences(fragment: DocumentFragment): boolean {
    let removedAny = false;
    const svgs = Array.from(fragment.querySelectorAll('svg'));
    for (const svg of svgs) {
        if (svg.parentElement?.closest('svg')) continue;
        // Iterate to fixpoint so removing an invalid `<use id="...">` also drops dependents (R63 WH-F04),
        // and include the root `<svg id="...">` when checking ambiguity/ancestry (R63 WH-F03).
        let changedInSvg = true;
        while (changedInSvg) {
            changedInSvg = false;
            const idCounts = new Map<string, number>();
            const byId = new Map<string, Element>();
            const idNodes = [...(svg.hasAttribute('id') ? [svg] : []), ...Array.from(svg.querySelectorAll('[id]'))];
            for (const el of idNodes) {
                const id = el.getAttribute('id');
                if (!id) continue;
                idCounts.set(id, (idCounts.get(id) ?? 0) + 1);
                byId.set(id, el);
            }

            const useNodes = Array.from(svg.querySelectorAll('use'));
            const directTargets = new Map<Element, { rawHref: string; target: Element }>();
            const invalidUses = new Set<Element>();

            for (const node of useNodes) {
                const hasHref = node.hasAttribute('href');
                const rawHref = hasHref
                    ? node.getAttribute('href')
                    : (node.getAttributeNS(XLINK_NS, 'href') ?? node.getAttribute('xlink:href'));
                const allHrefs = Array.from(node.attributes)
                    .filter(attr => attr.localName === 'href')
                    .map(attr => attr.value);
                const targetId = rawHref ? decodeLocalSVGFragmentId(rawHref) : null;
                if (!rawHref || targetId === null || allHrefs.some(v => decodeLocalSVGFragmentId(v) === null)) {
                    invalidUses.add(node);
                    continue;
                }
                if (idCounts.get(targetId) !== 1) {
                    invalidUses.add(node);
                    continue;
                }
                const target = byId.get(targetId);
                if (!target || target === node || target.contains(node)) {
                    invalidUses.add(node);
                    continue;
                }
                directTargets.set(node, { rawHref, target });
            }

            const isValidUseGraph = (startNode: Element): boolean => {
                let budget = 256;
                const visit = (useNode: Element, visiting: Set<Element>, depth: number): boolean => {
                    if (depth > 8 || budget <= 0 || invalidUses.has(useNode)) return false;
                    budget--;
                    const info = directTargets.get(useNode);
                    if (!info) return false;
                    const target = info.target;
                    if (visiting.has(target)) return false;
                    for (const active of visiting) {
                        if (target.contains(active)) return false;
                    }
                    visiting.add(target);
                    try {
                        if (target.localName.toLowerCase() === 'use') {
                            return visit(target, visiting, depth + 1);
                        }
                        for (const nestedUse of Array.from(target.querySelectorAll('use'))) {
                            if (visiting.has(nestedUse) || invalidUses.has(nestedUse)) return false;
                            visiting.add(nestedUse);
                            const ok = visit(nestedUse, visiting, depth + 1);
                            visiting.delete(nestedUse);
                            if (!ok) return false;
                        }
                        return true;
                    } finally {
                        visiting.delete(target);
                    }
                };
                return visit(startNode, new Set<Element>([startNode]), 0);
            };

            const toRemove: Element[] = [];
            for (const node of useNodes) {
                if (invalidUses.has(node) || !isValidUseGraph(node)) {
                    toRemove.push(node);
                }
            }
            if (toRemove.length > 0) {
                for (const node of toRemove) {
                    node.remove();
                    removedAny = true;
                }
                changedInSvg = true;
                continue;
            }
            // All remaining `<use>` nodes in this SVG are valid and cycle-free; normalize onto `href`.
            for (const node of useNodes) {
                const info = directTargets.get(node);
                if (!info) continue;
                node.setAttribute('href', info.rawHref);
                node.removeAttributeNS(XLINK_NS, 'href');
                node.removeAttribute('xlink:href');
            }
        }
    }
    // Remove any orphaned `<use>` outside `<svg>`.
    fragment.querySelectorAll('use').forEach(node => {
        if (!node.closest('svg')) {
            node.remove();
            removedAny = true;
        }
    });
    return removedAny;
}

const SVG_URL_REF_ATTRS = [
    'fill', 'stroke', 'clip-path', 'mask', 'filter',
    'marker-start', 'marker-mid', 'marker-end', 'shape-inside', 'offset-path', 'cursor',
];

export const SVG_ARIA_IDREF_ATTRS = new Set([
    'aria-labelledby',
    'aria-describedby',
    'aria-controls',
    'aria-owns',
    'aria-flowto',
    'aria-activedescendant',
    'aria-details',
    'aria-errormessage',
]);

let domClobberProbeForm: HTMLFormElement | null | undefined;
let svgSafeIdCounter = 0;

function isDomClobberingSVGId(id: string): boolean {
    if (!id || typeof document === 'undefined') return false;
    if (domClobberProbeForm === undefined) {
        domClobberProbeForm = typeof document.createElement === 'function' ? document.createElement('form') : null;
    }
    return (id in document) || (domClobberProbeForm !== null && id in domClobberProbeForm);
}

function escapeCssIdent(value: string): string {
    const cssApi = (globalThis as unknown as { CSS?: { escape?: (s: string) => string } }).CSS;
    if (cssApi && typeof cssApi.escape === 'function') {
        return cssApi.escape(value);
    }
    let out = '';
    for (let i = 0; i < value.length; i++) {
        const code = value.charCodeAt(i);
        if (code === 0x0000) {
            out += '\uFFFD';
        } else if (
            (code >= 0x0001 && code <= 0x001F)
            || code === 0x007F
            || (i === 0 && code >= 0x0030 && code <= 0x0039)
            || (i === 1 && code >= 0x0030 && code <= 0x0039 && value.charCodeAt(0) === 0x002D)
        ) {
            out += `\\${code.toString(16)} `;
        } else if (i === 0 && value.length === 1 && code === 0x002D) {
            out += '\\-';
        } else if (
            code >= 0x0080
            || code === 0x002D
            || code === 0x005F
            || (code >= 0x0030 && code <= 0x0039)
            || (code >= 0x0041 && code <= 0x005A)
            || (code >= 0x0061 && code <= 0x007A)
        ) {
            out += value[i];
        } else {
            out += `\\${value[i]}`;
        }
    }
    return out;
}

function escapeCssString(value: string): string {
    let out = '';
    for (let i = 0; i < value.length; i++) {
        const ch = value[i];
        if (ch === '\\' || ch === '"') out += `\\${ch}`;
        else if (ch === '\n') out += '\\a ';
        else if (ch === '\r') out += '\\d ';
        else if (ch === '\f') out += '\\c ';
        else if (ch === '\0') out += '\uFFFD';
        else out += ch;
    }
    return out;
}

function rewriteUrlFragmentsWithStatus(
    value: string,
    renameMap: ReadonlyMap<string, string>
): { value: string; unrewritable: boolean } {
    let unrewritable = false;
    const rewritten = value.replace(/url\(\s*(?:"((?:\\[\s\S]|[^"\\])*)"|'((?:\\[\s\S]|[^'\\])*)'|#([^\s)'"]+))\s*\)/gi, (match, dq?: string, sq?: string, bare?: string) => {
        if (dq !== undefined || sq !== undefined) {
            const quote = dq !== undefined ? '"' : "'";
            const rawInner = dq !== undefined ? dq : sq!;
            const unescaped = unescapeCssStringContent(rawInner);
            if (unescaped.invalid) {
                unrewritable = true;
                return match;
            }
            const trimmed = unescaped.decoded.trim();
            if (!trimmed.startsWith('#')) return match;
            const rawId = trimmed.slice(1);
            let lookup = rawId;
            try { lookup = decodeURIComponent(rawId); } catch { /* keep raw */ }
            const mapped = renameMap.get(lookup) ?? renameMap.get(rawId);
            if (!mapped) return match;
            const escaped = quote === '"' ? escapeCssString(mapped) : escapeCssString(mapped).replace(/'/g, "\\'");
            return `url(${quote}#${escaped}${quote})`;
        }
        const rawId = bare ?? '';
        if (rawId.includes('\\')) {
            const parsed = readCssEscapedIdent(rawId, 0);
            if (parsed.invalid || parsed.nextPos !== rawId.length) {
                unrewritable = true;
                return match;
            }
            const mapped = renameMap.get(parsed.decoded);
            return mapped ? `url(#${escapeCssIdent(mapped)})` : match;
        }
        let lookup = rawId;
        try { lookup = decodeURIComponent(rawId); } catch { /* keep raw */ }
        const mapped = renameMap.get(lookup) ?? renameMap.get(rawId);
        return mapped ? `url(#${mapped})` : match;
    });
    return { value: rewritten, unrewritable };
}

function rewriteUrlFragments(value: string, renameMap: ReadonlyMap<string, string>): string {
    return rewriteUrlFragmentsWithStatus(value, renameMap).value;
}

const CSS_GROUP_AT_RULES = new Set([
    'media', 'supports', 'layer', 'container', 'document', '-moz-document', 'scope', 'starting-style',
]);
const CSS_KEYFRAMES_AT_RULES = new Set([
    'keyframes', '-webkit-keyframes', '-moz-keyframes',
]);

function readCssEscapedIdent(css: string, start: number): { decoded: string; nextPos: number; invalid: boolean } {
    const len = css.length;
    let i = start;
    let decoded = '';
    while (i < len) {
        const ch = css[i];
        if (ch === '\\') {
            if (i + 1 >= len || css[i + 1] === '\n' || css[i + 1] === '\r' || css[i + 1] === '\f') {
                return { decoded, nextPos: i, invalid: true };
            }
            const hexMatch = /^([0-9a-fA-F]{1,6})(?:\r\n|[ \t\r\n\f])?/.exec(css.slice(i + 1));
            if (hexMatch) {
                const cp = parseInt(hexMatch[1], 16);
                if (!Number.isFinite(cp) || cp === 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
                    return { decoded, nextPos: i + 1 + hexMatch[0].length, invalid: true };
                }
                decoded += String.fromCodePoint(cp);
                i += 1 + hexMatch[0].length;
                continue;
            }
            const cp = css.codePointAt(i + 1)!;
            const sym = String.fromCodePoint(cp);
            decoded += sym;
            i += 1 + sym.length;
            continue;
        }
        const cp = css.codePointAt(i)!;
        if (
            (cp >= 0x30 && cp <= 0x39)
            || (cp >= 0x41 && cp <= 0x5A)
            || (cp >= 0x61 && cp <= 0x7A)
            || cp === 0x2D
            || cp === 0x5F
            || cp >= 0x80
        ) {
            const sym = String.fromCodePoint(cp);
            decoded += sym;
            i += sym.length;
            continue;
        }
        break;
    }
    return { decoded, nextPos: i, invalid: false };
}

function unescapeCssStringContent(raw: string): { decoded: string; invalid: boolean } {
    let decoded = '';
    for (let i = 0; i < raw.length;) {
        if (raw[i] !== '\\') {
            decoded += raw[i++];
            continue;
        }
        if (i + 1 >= raw.length) return { decoded, invalid: true };
        if (raw[i + 1] === '\n' || raw[i + 1] === '\f') {
            i += 2;
            continue;
        }
        if (raw[i + 1] === '\r') {
            i += (raw[i + 2] === '\n') ? 3 : 2;
            continue;
        }
        const hexMatch = /^([0-9a-fA-F]{1,6})(?:\r\n|[ \t\r\n\f])?/.exec(raw.slice(i + 1));
        if (hexMatch) {
            const cp = parseInt(hexMatch[1], 16);
            if (!Number.isFinite(cp) || cp === 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
                return { decoded, invalid: true };
            }
            decoded += String.fromCodePoint(cp);
            i += 1 + hexMatch[0].length;
            continue;
        }
        const cp = raw.codePointAt(i + 1)!;
        const sym = String.fromCodePoint(cp);
        decoded += sym;
        i += 1 + sym.length;
    }
    return { decoded, invalid: false };
}

/**
 * Rewrites SVG `<style>` CSS `#id` selectors, `[id="..."]` attribute selectors, and local
 * `url(#id)` references according to `renameMap` without mutating `#hex` color literals inside
 * declaration blocks. Reports `unrewritable: true` when an ID selector/attribute rule or CSS
 * construct cannot be rewritten faithfully (R61 W-F09).
 */
export function rewriteSvgStylesheetIds(
    css: string,
    renameMap: ReadonlyMap<string, string>
): { css: string; unrewritable: boolean } {
    if (!css || renameMap.size === 0) return { css, unrewritable: false };
    const len = css.length;
    const out: string[] = [];
    const blockStack: Array<'group' | 'keyframes' | 'decl'> = [];
    let currentAtRule = '';
    let unrewritable = false;
    let i = 0;

    const inSelectorContext = (): boolean =>
        blockStack.length === 0 || blockStack[blockStack.length - 1] === 'group';
    const inKeyframesContext = (): boolean =>
        blockStack.length > 0 && blockStack[blockStack.length - 1] === 'keyframes';

    const skipCssWsAndComments = (src: string, startPos: number): { pos: number; invalid: boolean } => {
        let p = startPos;
        while (p < src.length) {
            if (/\s/.test(src[p])) { p++; continue; }
            if (src[p] === '/' && src[p + 1] === '*') {
                const close = src.indexOf('*/', p + 2);
                if (close < 0) return { pos: src.length, invalid: true };
                p = close + 2;
                continue;
            }
            break;
        }
        return { pos: p, invalid: false };
    };

    const matchesRenamedAttrOp = (op: string, val: string, caseInsensitive: boolean): boolean => {
        const needle = caseInsensitive ? val.toLowerCase() : val;
        for (const oldId of renameMap.keys()) {
            const hay = caseInsensitive ? oldId.toLowerCase() : oldId;
            if (op === '=' && hay === needle) return true;
            if (op === '^=' && needle.length > 0 && hay.startsWith(needle)) return true;
            if (op === '$=' && needle.length > 0 && hay.endsWith(needle)) return true;
            if (op === '*=' && needle.length > 0 && hay.includes(needle)) return true;
            if (op === '~=' && needle.length > 0 && hay.split(/\s+/).includes(needle)) return true;
            if (op === '|=' && (hay === needle || hay.startsWith(`${needle}-`))) return true;
        }
        return false;
    };

    while (i < len) {
        const ch = css[i];
        // CSS comments
        if (ch === '/' && css[i + 1] === '*') {
            const end = css.indexOf('*/', i + 2);
            if (end < 0) {
                unrewritable = true;
                out.push(css.slice(i));
                break;
            }
            out.push(css.slice(i, end + 2));
            i = end + 2;
            continue;
        }
        // CSS quoted strings
        if (ch === '"' || ch === "'") {
            let j = i + 1;
            let closed = false;
            while (j < len) {
                if (css[j] === '\\') { j += 2; continue; }
                if (css[j] === ch) { j++; closed = true; break; }
                j++;
            }
            if (!closed) unrewritable = true;
            out.push(css.slice(i, j));
            i = j;
            continue;
        }
        if (ch === '{') {
            if (inSelectorContext()) {
                if (CSS_KEYFRAMES_AT_RULES.has(currentAtRule)) {
                    blockStack.push('keyframes');
                } else if (CSS_GROUP_AT_RULES.has(currentAtRule)) {
                    blockStack.push('group');
                } else {
                    blockStack.push('decl');
                }
            } else if (inKeyframesContext()) {
                // Individual keyframe blocks (`from { ... }`, `50% { ... }`, `to { ... }`)
                // contain ordinary declarations (`fill`, `filter: url(#...)`), not CSS nesting.
                blockStack.push('decl');
            } else {
                // Nested rule block inside a declaration block (CSS nesting): cannot safely
                // guarantee `#id` selectors inside nested rules were rewritten.
                unrewritable = true;
                blockStack.push('decl');
            }
            currentAtRule = '';
            out.push(ch);
            i++;
            continue;
        }
        if (ch === '}') {
            if (blockStack.length > 0) blockStack.pop();
            currentAtRule = '';
            out.push(ch);
            i++;
            continue;
        }
        if (ch === ';') {
            currentAtRule = '';
            out.push(ch);
            i++;
            continue;
        }
        if (inSelectorContext()) {
            if (ch === '@') {
                const ident = readCssEscapedIdent(css, i + 1);
                currentAtRule = ident.decoded.toLowerCase();
                out.push(css.slice(i, ident.nextPos));
                i = ident.nextPos;
                continue;
            }
            if (ch === '#') {
                const ident = readCssEscapedIdent(css, i + 1);
                if (ident.invalid) {
                    unrewritable = true;
                    out.push(css.slice(i, Math.max(i + 1, ident.nextPos)));
                    i = Math.max(i + 1, ident.nextPos);
                    continue;
                }
                const mapped = ident.decoded ? renameMap.get(ident.decoded) : undefined;
                if (mapped) {
                    out.push(`#${escapeCssIdent(mapped)}`);
                } else {
                    out.push(css.slice(i, ident.nextPos));
                }
                i = ident.nextPos;
                continue;
            }
            if (ch === '[') {
                // Parse attribute selector `[ ... ]` in selector context, skipping CSS comments
                // and backslash escapes accurately (R63 WH-F07).
                let j = i + 1;
                let strQuote: '"' | "'" | '' = '';
                let unclosedInAttr = false;
                while (j < len) {
                    const c = css[j];
                    if (strQuote) {
                        if (c === '\\') { j += 2; continue; }
                        if (c === strQuote) strQuote = '';
                        j++;
                        continue;
                    }
                    if (c === '/' && css[j + 1] === '*') {
                        const commentEnd = css.indexOf('*/', j + 2);
                        if (commentEnd < 0) { unclosedInAttr = true; j = len; break; }
                        j = commentEnd + 2;
                        continue;
                    }
                    if (c === '\\') { j += 2; continue; }
                    if (c === '"' || c === "'") { strQuote = c; j++; continue; }
                    if (c === ']') break;
                    j++;
                }
                if (j >= len || unclosedInAttr) {
                    unrewritable = true;
                    out.push(css.slice(i));
                    break;
                }
                const rawAttrSelector = css.slice(i, j + 1);
                const inner = css.slice(i + 1, j);
                let p = 0;
                const s0 = skipCssWsAndComments(inner, p);
                if (s0.invalid) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                p = s0.pos;
                let nsPrefix = '';
                if (inner[p] === '|') {
                    nsPrefix = '|';
                    p++;
                } else if (inner[p] === '*' && inner[p + 1] === '|') {
                    nsPrefix = '*|';
                    p += 2;
                } else {
                    const firstIdent = readCssEscapedIdent(inner, p);
                    if (!firstIdent.invalid && firstIdent.nextPos > p && inner[firstIdent.nextPos] === '|' && inner[firstIdent.nextPos + 1] !== '=') {
                        nsPrefix = `${inner.slice(p, firstIdent.nextPos)}|`;
                        p = firstIdent.nextPos + 1;
                    }
                }
                const nameTok = readCssEscapedIdent(inner, p);
                if (nameTok.invalid || nameTok.nextPos === p) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                p = nameTok.nextPos;
                const attrNameLower = nameTok.decoded.toLowerCase();
                if (attrNameLower !== 'id') {
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                const s1 = skipCssWsAndComments(inner, p);
                if (s1.invalid) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                p = s1.pos;
                if (p >= inner.length) {
                    // Presence selector `[id]` does not match specific ID value.
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                let op = '';
                if (inner[p] === '=') {
                    op = '=';
                    p += 1;
                } else if ('~|^$*'.includes(inner[p]) && inner[p + 1] === '=') {
                    op = inner.slice(p, p + 2);
                    p += 2;
                } else {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                const s2 = skipCssWsAndComments(inner, p);
                if (s2.invalid) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                p = s2.pos;
                let parsedVal: { decoded: string; invalid: boolean };
                let isQuoted = false;
                if (inner[p] === '"' || inner[p] === "'") {
                    isQuoted = true;
                    const q = inner[p];
                    let k = p + 1;
                    let closedQ = false;
                    while (k < inner.length) {
                        if (inner[k] === '\\') { k += 2; continue; }
                        if (inner[k] === q) { closedQ = true; break; }
                        k++;
                    }
                    if (!closedQ) {
                        unrewritable = true;
                        out.push(rawAttrSelector);
                        i = j + 1;
                        continue;
                    }
                    parsedVal = unescapeCssStringContent(inner.slice(p + 1, k));
                    p = k + 1;
                } else {
                    const valTok = readCssEscapedIdent(inner, p);
                    if (valTok.invalid || valTok.nextPos === p) {
                        // Malformed unquoted attribute value (e.g. `[id=body!]`) — check remainder.
                        parsedVal = { decoded: '', invalid: true };
                    } else {
                        parsedVal = { decoded: valTok.decoded, invalid: false };
                    }
                    p = valTok.nextPos;
                }
                const s3 = skipCssWsAndComments(inner, p);
                if (s3.invalid) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                    i = j + 1;
                    continue;
                }
                const hadSpaceBeforeFlag = s3.pos > p;
                p = s3.pos;
                let caseInsensitive = false;
                let trailingGarbage = false;
                if (p < inner.length) {
                    const flagCh = inner[p];
                    if ((flagCh === 'i' || flagCh === 'I' || flagCh === 's' || flagCh === 'S') && (isQuoted || hadSpaceBeforeFlag)) {
                        caseInsensitive = flagCh === 'i' || flagCh === 'I';
                        p++;
                        const s4 = skipCssWsAndComments(inner, p);
                        if (s4.invalid || s4.pos < inner.length) trailingGarbage = true;
                    } else {
                        trailingGarbage = true;
                    }
                }
                if (trailingGarbage) {
                    // Invalid selector syntax such as `[id=body!]` never matches in CSS; leave unchanged without rewriting.
                    out.push(rawAttrSelector);
                } else if (parsedVal.invalid) {
                    unrewritable = true;
                    out.push(rawAttrSelector);
                } else if (op === '=' && !caseInsensitive) {
                    const mapped = renameMap.get(parsedVal.decoded);
                    out.push(mapped ? `[${nsPrefix}id="${escapeCssString(mapped)}"]` : rawAttrSelector);
                } else {
                    if (matchesRenamedAttrOp(op, parsedVal.decoded, caseInsensitive)) {
                        unrewritable = true;
                    }
                    out.push(rawAttrSelector);
                }
                i = j + 1;
                continue;
            }
            out.push(ch);
            i++;
            continue;
        }
        if (inKeyframesContext()) {
            out.push(ch);
            i++;
            continue;
        }
        // Declaration context: rewrite `url(#...)` references while preserving `#hex` color literals.
        if ((ch === 'u' || ch === 'U') && /^url\s*\(/i.test(css.slice(i, i + 12))) {
            const openParen = css.indexOf('(', i);
            let j = openParen + 1;
            let strQuote: '"' | "'" | '' = '';
            let closedParen = false;
            while (j < len) {
                const c = css[j];
                if (strQuote) {
                    if (c === '\\') { j += 2; continue; }
                    if (c === strQuote) strQuote = '';
                    j++;
                    continue;
                }
                if (c === '"' || c === "'") { strQuote = c; j++; continue; }
                if (c === ')') { j++; closedParen = true; break; }
                j++;
            }
            if (!closedParen) {
                unrewritable = true;
                out.push(css.slice(i));
                break;
            }
            const urlExpr = css.slice(i, j);
            const urlRes = rewriteUrlFragmentsWithStatus(urlExpr, renameMap);
            if (urlRes.unrewritable) unrewritable = true;
            out.push(urlRes.value);
            i = j;
            continue;
        }
        out.push(ch);
        i++;
    }
    return { css: out.join(''), unrewritable };
}

/**
 * Renames unique SVG-local IDs that collide with DOMPurify's DOM-clobbering blocklist (such as
 * `id="title"` or `id="body"`) to safe, collision-free local IDs and updates matching in-SVG
 * `href`/`xlink:href`, `url(#...)`, `<style>` CSS selectors/URLs, and ARIA ID-reference lists
 * before DOMPurify runs (R60 W-F03, R61 W-F09, R61 W-F10).
 */
function rewriteClobberingLocalSVGIds(
    root: ParentNode,
    viewIdMap?: Map<string, string>
): { rewritten: boolean; unrewritableIdReferences: boolean } {
    let rewritten = false;
    let unrewritableIdReferences = false;
    const svgs = Array.from(root.querySelectorAll('svg'));
    for (const svg of svgs) {
        if (svg.parentElement?.closest('svg')) continue;
        const idCounts = new Map<string, number>();
        const existingIds = new Set<string>();
        const elementsById = new Map<string, Element>();
        const idNodes = [...(svg.hasAttribute('id') ? [svg] : []), ...Array.from(svg.querySelectorAll('[id]'))];
        for (const el of idNodes) {
            const id = el.getAttribute('id');
            if (!id) continue;
            existingIds.add(id);
            idCounts.set(id, (idCounts.get(id) ?? 0) + 1);
            elementsById.set(id, el);
        }
        const renameMap = new Map<string, string>();
        for (const [id, count] of idCounts) {
            if (count !== 1 || !isDomClobberingSVGId(id)) continue;
            let candidate = `flux-svg-id-${++svgSafeIdCounter}`;
            while (existingIds.has(candidate) || isDomClobberingSVGId(candidate)) {
                candidate = `flux-svg-id-${++svgSafeIdCounter}`;
            }
            existingIds.add(candidate);
            renameMap.set(id, candidate);
            const targetEl = elementsById.get(id)!;
            targetEl.setAttribute('id', candidate);
            if (viewIdMap && targetEl.localName.toLowerCase() === 'view') {
                viewIdMap.set(id, candidate);
            }
        }
        if (renameMap.size === 0) continue;
        rewritten = true;
        const allNodes = [svg, ...Array.from(svg.querySelectorAll('*'))];
        for (const el of allNodes) {
            if (el.localName.toLowerCase() === 'style' && el.textContent) {
                const res = rewriteSvgStylesheetIds(el.textContent, renameMap);
                if (res.unrewritable) unrewritableIdReferences = true;
                if (res.css !== el.textContent) {
                    el.textContent = res.css;
                }
            }
            for (const attr of Array.from(el.attributes)) {
                const lname = attr.localName.toLowerCase();
                if (lname === 'href') {
                    const val = attr.value.trim();
                    const decoded = decodeLocalSVGFragmentId(val);
                    const mapped = decoded !== null ? renameMap.get(decoded) : undefined;
                    if (mapped) {
                        if (attr.namespaceURI === XLINK_NS) {
                            el.setAttributeNS(XLINK_NS, attr.name, `#${mapped}`);
                        } else {
                            el.setAttribute(attr.name, `#${mapped}`);
                        }
                    }
                } else if (SVG_ARIA_IDREF_ATTRS.has(lname)) {
                    const tokens = attr.value.split(/(\s+)/);
                    let changed = false;
                    const updated = tokens.map(tok => {
                        if (!tok || /^\s+$/.test(tok)) return tok;
                        const mapped = renameMap.get(tok);
                        if (mapped) {
                            changed = true;
                            return mapped;
                        }
                        return tok;
                    }).join('');
                    if (changed) el.setAttribute(attr.name, updated);
                } else if (lname === 'style' || SVG_URL_REF_ATTRS.includes(lname)) {
                    if (attr.value.includes('#')) {
                        const updated = rewriteUrlFragments(attr.value, renameMap);
                        if (updated !== attr.value) {
                            el.setAttribute(attr.name, updated);
                        }
                    }
                } else if (lname === 'begin' || lname === 'end') {
                    for (const oldId of renameMap.keys()) {
                        const escaped = oldId.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                        if (new RegExp(`(?:^|[;\\s])${escaped}\\.`, 'i').test(attr.value)) {
                            unrewritableIdReferences = true;
                            break;
                        }
                    }
                }
            }
        }
    }
    return { rewritten, unrewritableIdReferences };
}

function preprocessSVGClobberingIdsInHTML(html: string): string {
    if (typeof document === 'undefined' || !/<svg\b/i.test(html) || !/\bid\s*=/i.test(html)) {
        return html;
    }
    const tpl = document.createElement('template');
    tpl.innerHTML = html;
    return rewriteClobberingLocalSVGIds(tpl.content).rewritten ? tpl.innerHTML : html;
}

const documentPolicy = {
    USE_PROFILES: { html: true, svg: true, mathMl: true },
    ADD_TAGS: ['use'],
    FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'button', 'textarea', 'select', 'base', 'link', 'meta', 'foreignObject', 'template'],
    FORBID_ATTR: ['srcdoc', 'name', 'autofocus', 'data-flux-ui-control', 'data-invalid-image-source'],
    ADD_ATTR: ['data-heading-slug', 'data-heading-unicode-slug'],
    ADD_URI_SAFE_ATTR: ['data-source-line', 'data-source-line-end', 'data-heading-slug', 'data-heading-unicode-slug'],
    // `notes.md:12` is an editor-style line reference, not a scheme. Keep relative
    // references clickable while still rejecting script-capable schemes.
    ALLOWED_URI_REGEXP: ALLOWED_DOCUMENT_URI_RE,
};

let documentSrcsetHookInstalled = false;
const invalidSrcsetStack: Array<WeakSet<Element>> = [];

function ensureDocumentSrcsetHook(): void {
    if (documentSrcsetHookInstalled) return;
    documentSrcsetHookInstalled = true;
    DOMPurify.addHook('uponSanitizeAttribute', (node, data) => {
        const activeInvalidSet = invalidSrcsetStack[invalidSrcsetStack.length - 1];
        if (!activeInvalidSet) return;
        if (data.attrName !== 'srcset') return;
        const tag = node.tagName?.toLowerCase();
        if (tag !== 'img' && tag !== 'source') return;
        const raw = (data.attrValue || '').trim();
        const sanitized = sanitizeSrcsetValue(raw);
        if (sanitized !== null) {
            data.attrValue = sanitized;
            data.forceKeepAttr = true;
        } else {
            data.keepAttr = false;
            if (raw.length > 0 && node instanceof Element) {
                activeInvalidSet.add(node);
            }
        }
    });
}

function enforceSanitizedSrcsets(
    fragment: DocumentFragment,
    invalidSet: WeakSet<Element>,
    options?: { tagInvalidImageSource?: boolean }
): void {
    fragment.querySelectorAll('img[srcset], source[srcset]').forEach(el => {
        const raw = (el.getAttribute('srcset') || '').trim();
        const sanitized = sanitizeSrcsetValue(raw);
        if (sanitized !== null) {
            el.setAttribute('srcset', sanitized);
        } else {
            el.removeAttribute('srcset');
            if (raw.length > 0) invalidSet.add(el);
        }
    });
    if (options?.tagInvalidImageSource === false) return;
    // Tag any `<img>` whose authored non-empty `srcset` (or enclosing `<picture>` `<source srcset>`)
    // was stripped to empty with no surviving `src`, `srcset`, or `<picture>` `<source srcset>` so
    // image preparation registers an owned error instead of silently passing export (W14-06, W18-13).
    fragment.querySelectorAll('img').forEach(img => {
        const pic = img.closest('picture');
        const activePicSources = pic ? eligiblePrecedingPictureSources(pic, img) : [];
        const hasInvalidPicSource = activePicSources.some(c => invalidSet.has(c));
        if (!invalidSet.has(img) && !hasInvalidPicSource) return;
        const hasSrc = Boolean(img.getAttribute('src')?.trim());
        const hasSrcset = Boolean(img.getAttribute('srcset')?.trim());
        const hasPicSource = activePicSources.some(c => Boolean(c.getAttribute('srcset')?.trim()));
        if (!hasSrc && !hasSrcset && !hasPicSource) {
            img.setAttribute('data-invalid-image-source', 'true');
        }
    });
}

function sanitizeFragmentWithSrcsetEnforcement(
    input: string,
    policy: Parameters<typeof DOMPurify.sanitize>[1],
    options?: { tagInvalidImageSource?: boolean }
): DocumentFragment {
    ensureDocumentSrcsetHook();
    const invalidSet = new WeakSet<Element>();
    invalidSrcsetStack.push(invalidSet);
    let fragment: DocumentFragment;
    try {
        fragment = (DOMPurify.sanitize(input, { ...(policy as Record<string, unknown>), RETURN_DOM_FRAGMENT: true }) as DocumentFragment | null)
            ?? document.createDocumentFragment();
    } finally {
        invalidSrcsetStack.pop();
    }
    // DOMPurify's `forceKeepAttr` branch skips re-writing a mutated `data.attrValue`,
    // so apply the validated candidate list explicitly on the inert fragment.
    enforceSanitizedSrcsets(fragment, invalidSet, options);
    return fragment;
}

/** Documents may contain presentation HTML, never executable page content. */
export function sanitizeDocumentHTML(html: string): string {
    const fragment = sanitizeDocumentFragment(html);
    const container = document.createElement('div');
    container.appendChild(fragment);
    return container.innerHTML;
}

/** Keep nodes inert until mathematical inputs have been extracted. */
export function sanitizeDocumentFragment(html: string): DocumentFragment {
    const safeInput = preprocessSVGClobberingIdsInHTML(html);
    const fragment = sanitizeFragmentWithSrcsetEnforcement(safeInput, documentPolicy);
    validateLocalSVGUseReferences(fragment);
    normalizeSVGAnchors(fragment);
    return fragment;
}

const diagramPolicy = {
    USE_PROFILES: { html: true, svg: true, svgFilters: true, mathMl: true },
    ADD_TAGS: ['foreignobject', 'use'],
    HTML_INTEGRATION_POINTS: { foreignobject: true, 'annotation-xml': true },
    FORBID_TAGS: ['script', 'iframe', 'object', 'embed', 'form', 'input', 'button', 'base', 'link', 'meta', 'template'],
    FORBID_ATTR: ['srcdoc', 'autofocus', 'data-flux-ui-control', 'data-invalid-image-source'],
    ALLOWED_URI_REGEXP: ALLOWED_DOCUMENT_URI_RE,
    RETURN_DOM_FRAGMENT: true as const,
};

/**
 * Sanitizes a detached XML SVG document (such as an embedded `data:image/svg+xml` image),
 * rewriting DOM-clobbering local IDs cleanly before DOMPurify and verifying that no required
 * local `<use>` reference lost its target afterward (R60 W-F03).
 */
export function sanitizeDetachedSVGDocument(xml: string): {
    svg: SVGSVGElement;
    viewIdMap: Map<string, string>;
    lostUseTargets: boolean;
    unrewritableIdReferences: boolean;
} | null {
    const xmlDoc = new DOMParser().parseFromString(xml, 'image/svg+xml');
    if (xmlDoc.querySelector('parsererror') || xmlDoc.documentElement.localName !== 'svg') {
        return null;
    }
    const viewIdMap = new Map<string, string>();
    const preUseCount = xmlDoc.querySelectorAll('use').length;
    const { unrewritableIdReferences } = rewriteClobberingLocalSVGIds(xmlDoc, viewIdMap);
    const serialized = new XMLSerializer().serializeToString(xmlDoc.documentElement);
    const fragment = sanitizeFragmentWithSrcsetEnforcement(serialized, diagramPolicy, { tagInvalidImageSource: false });
    const removedInvalidUse = validateLocalSVGUseReferences(fragment);
    normalizeSVGAnchors(fragment);
    const rootSvg = fragment.firstElementChild?.localName === 'svg'
        ? fragment.firstElementChild
        : fragment.querySelector('svg');
    if (!rootSvg || rootSvg.localName !== 'svg') return null;
    const postUseCount = rootSvg.querySelectorAll('use').length;
    return {
        svg: rootSvg as unknown as SVGSVGElement,
        viewIdMap,
        lostUseTargets: removedInvalidUse || (preUseCount > 0 && postUseCount < preUseCount),
        unrewritableIdReferences,
    };
}

/** Diagram engines also embed user-provided links; sanitize their SVG output into a live DOM fragment (W18-12). */
export function sanitizeDiagramFragment(html: string): DocumentFragment {
    const safeInput = preprocessSVGClobberingIdsInHTML(html);
    const fragment = sanitizeFragmentWithSrcsetEnforcement(safeInput, diagramPolicy);
    // Typst represents glyphs with local SVG use references. Never permit use
    // to load external SVG content or unresolved targets even when other links use https.
    validateLocalSVGUseReferences(fragment);
    normalizeSVGAnchors(fragment);
    return fragment;
}

/** Diagram engines also embed user-provided links; sanitize their SVG output. */
export function sanitizeDiagramHTML(html: string): string {
    const fragment = sanitizeDiagramFragment(html);
    const container = document.createElement('div');
    container.appendChild(fragment);
    return container.innerHTML;
}
