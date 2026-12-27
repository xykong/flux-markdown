import type { RenderOptions } from './render-types';

const KNOWN_IMAGE_EXTENSION_RE = /\.(?:png|apng|jpe?g|jfif|gif|svg|webp|avif|heic|heif|bmp|ico|tiff?)$/i;
const SVG_EXTENSION_RE = /\.svg$/i;
const GITHUB_THEME_FRAGMENT_RE = /^#gh-(?:dark|light)-mode-only$/i;
const VALID_SRCSET_WIDTH_RE = /^[1-9]\d*w$/i;
const VALID_SRCSET_DENSITY_RE = /^((?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?)x$/i;

/**
 * Parses a validated HTML `srcset` pixel-density descriptor (`1x`, `1e0x`, `1.5x`, `.5x`, or
 * implicit empty descriptor -> `1`). Returns `null` for width descriptors or invalid/non-positive
 * density values so sanitization and image recovery share one exact numeric parser (W35-12).
 */
export function parseSrcsetDensityDescriptor(descriptor: string): number | null {
    const trimmed = descriptor.trim();
    if (!trimmed) return 1;
    const match = VALID_SRCSET_DENSITY_RE.exec(trimmed);
    if (!match) return null;
    const value = Number(match[1]);
    return Number.isFinite(value) && value > 0 ? value : null;
}

/** True when a `srcset` descriptor is a valid positive width descriptor (e.g. `400w`). */
export function isValidSrcsetWidthDescriptor(descriptor: string): boolean {
    return VALID_SRCSET_WIDTH_RE.test(descriptor.trim());
}

/** True when a `srcset` descriptor is empty or a single valid width or positive pixel-density descriptor. */
export function isValidSrcsetDescriptor(descriptor: string): boolean {
    const trimmed = descriptor.trim();
    if (!trimmed) return true;
    const tokens = trimmed.split(/[ \t\n\r\f]+/).filter(Boolean);
    if (tokens.length !== 1) return false;
    return isValidSrcsetWidthDescriptor(tokens[0]) || parseSrcsetDensityDescriptor(tokens[0]) !== null;
}

/** Only a document-relative source is suitable for replacing an embedded image. */
export function relativeImageSource(source: string | null): string | undefined {
    if (!source || source !== source.trim() || /^(?:[a-z][a-z\d+.-]*:|\/|#)/i.test(source)) return undefined;
    return source;
}

/** True only for local `file:` URLs with empty authority (`file:///...`) or `localhost` (`file://localhost/...`). */
export function isLocalFileURL(source: string): boolean {
    if (!/^file:/i.test(source)) return false;
    return /^file:\/\/(?:localhost)?\//i.test(source);
}

/** True when a source names an absolute local filesystem image (`/path` or local `file:///path`). */
export function isAbsoluteLocalImageSource(source: string): boolean {
    return /^\/(?!\/)/.test(source) || isLocalFileURL(source);
}

/** True when a source targets a remote HTTP(S) or protocol-relative resource. */
export function isRemoteImageSource(source: string): boolean {
    return /^https?:/i.test(source) || source.startsWith('//');
}

/** MIME types supported by `<picture><source type="...">` in WebKit / standalone HTML export. */
export const SUPPORTED_PICTURE_SOURCE_TYPES: ReadonlySet<string> = new Set([
    'image/png', 'image/jpeg', 'image/jpg', 'image/gif', 'image/webp',
    'image/svg+xml', 'image/avif', 'image/apng', 'image/bmp',
    'image/x-icon', 'image/vnd.microsoft.icon',
]);

/**
 * Returns direct `<source>` children of `picture` that precede `img` in document order.
 * Per HTML `<picture>` source selection, `<source>` elements after `<img>` are ignored (F-12).
 */
export function precedingPictureSources(picture: Element, img: HTMLImageElement): HTMLSourceElement[] {
    const sources: HTMLSourceElement[] = [];
    for (const child of Array.from(picture.children)) {
        if (child === img || child.contains(img)) break;
        if (child.tagName === 'SOURCE') {
            sources.push(child as HTMLSourceElement);
        }
    }
    return sources;
}

/**
 * Returns direct `<source>` children preceding `img` that are not provably inactive (unsupported
 * `type` or statically impossible `media`), shared across sanitization, registration, and export
 * readiness so ineligible sources never turn an alt-only `<img>` into a failure (R43 F-11).
 */
export function eligiblePrecedingPictureSources(picture: Element, img: HTMLImageElement): HTMLSourceElement[] {
    return precedingPictureSources(picture, img).filter(source => !isProvablyInactivePictureSource(source));
}

/**
 * Returns true when a `<source media="...">` attribute is statically impossible to match on any
 * viewport (e.g. `not all`, `only not all`, or a comma-separated list where every clause is `not all`) (F-05).
 */
export function isProvablyInactivePictureMedia(rawMedia: string): boolean {
    const trimmed = rawMedia.trim().toLowerCase();
    if (!trimmed) return false;
    const clauses = trimmed.split(',').map(part => part.trim().replace(/\s+/g, ' '));
    return clauses.length > 0 && clauses.every(clause =>
        clause === 'not all' || clause === 'only not all' || clause === 'not (all)'
    );
}

/**
 * Returns true when a `<picture><source>` element cannot be selected by the browser regardless of
 * viewport state (statically impossible `media` or unsupported `type`), so empty-`currentSrc`
 * failure classification does not treat it as an active competing candidate (F-05).
 */
export function isProvablyInactivePictureSource(source: Element): boolean {
    const rawType = (source.getAttribute('type') || '').trim().split(';')[0].trim().toLowerCase();
    if (rawType && !SUPPORTED_PICTURE_SOURCE_TYPES.has(rawType)) {
        return true;
    }
    const rawMedia = (source.getAttribute('media') || '').trim();
    if (rawMedia && isProvablyInactivePictureMedia(rawMedia)) {
        return true;
    }
    return false;
}

/**
 * Converts a raw POSIX directory path into a properly percent-encoded `file://.../` base URL.
 * Encodes `#`, `?`, `%`, spaces, and non-ASCII characters per segment so `new URL(rel, base)`
 * never truncates directories like `C# 100% notes`.
 */
export function filePathToBaseHref(basePath: string): string {
    const trimmed = basePath.replace(/\/+$/, '');
    if (!trimmed) return 'file:///';
    const encoded = trimmed
        .split('/')
        .map(segment => encodeURIComponent(segment))
        .join('/');
    return `file://${encoded.startsWith('/') ? encoded : '/' + encoded}/`;
}

function decodePercentEscapesForExtensionCheck(value: string): string {
    if (!value.includes('%')) return value;
    const normalized = value.replace(/%(?![0-9A-Fa-f]{2})/g, '%25');
    try {
        return decodeURIComponent(normalized);
    } catch {
        // If slicing the last 15 chars cut across a multi-byte UTF-8 escape, still decode
        // single-byte ASCII escapes (e.g. %2E, %73, %2F) so extension matching stays aligned.
        return normalized.replace(/%([0-7][0-9A-Fa-f])/g, (_, hex: string) =>
            String.fromCharCode(parseInt(hex, 16))
        );
    }
}

/**
 * Mirrors `MarkdownImageDataCollector.hasSupportedImageExtension`: checks the extension candidate
 * at the end of `prefix` using at most one bounded percent decode of the trailing segment (up to
 * 15 raw characters after the last literal `/`), without ever decoding `%23`/`%3F` as delimiters (Q26-16).
 */
function hasDecodedImageExtensionMatch(prefix: string, re: RegExp): boolean {
    if (!prefix) return false;
    const lastSlash = prefix.lastIndexOf('/');
    const segmentStart = Math.max(lastSlash + 1, prefix.length - 15);
    if (segmentStart >= prefix.length) return false;
    const rawTail = prefix.slice(segmentStart);
    const decodedTail = decodePercentEscapesForExtensionCheck(rawTail);
    const dotIdx = decodedTail.lastIndexOf('.');
    if (dotIdx < 0) return false;
    const afterDot = decodedTail.slice(dotIdx + 1);
    if (!afterDot || afterDot.includes('/')) return false;
    if (dotIdx === 0 && segmentStart === 0) return false;
    return re.test(`.${afterDot}`);
}

/**
 * Distinguishes trailing URL query/fragment suffixes (`plain.png?raw=true`,
 * `icon.svg#gh-dark-mode-only`, `graphic.svg#detail`, `map%2Esvg#detail`) from literal `#` or `?`
 * characters inside filenames (`screenshot #1.png`, `C# notes/icon.svg#gh-dark-mode-only`).
 */
export function splitLocalImageSuffix(source: string): { path: string; suffix: string } {
    for (let i = 0; i < source.length; i++) {
        const ch = source[i];
        if (ch === '?' || ch === '#') {
            const prefix = source.slice(0, i);
            if (hasDecodedImageExtensionMatch(prefix, KNOWN_IMAGE_EXTENSION_RE)) {
                return { path: prefix, suffix: source.slice(i) };
            }
        }
    }
    return { path: source, suffix: '' };
}

/**
 * Canonicalizes an SVG view fragment (`#detail`, `#svgView(viewBox(0, 0, 20, 10))`) for
 * transport by percent-encoding literal whitespace and attribute-unsafe delimiters without
 * double-encoding existing `%XX` escapes (W12-05).
 */
export function canonicalizeSVGFragment(fragment: string): string {
    if (!fragment || !fragment.startsWith('#') || fragment.length <= 1) return '';
    return '#' + fragment.slice(1).replace(/[\s"'<>]/g, ch =>
        ch === "'" ? '%27' : encodeURIComponent(ch)
    );
}

/**
 * Extracts a meaningful SVG view fragment (such as `#detail` or `#svgView(viewBox(...))`)
 * while discarding GitHub display markers (`#gh-dark-mode-only` / `#gh-light-mode-only`)
 * and non-SVG fragments.
 */
export function preservedSVGFragment(path: string, suffix: string): string {
    if (!suffix || !hasDecodedImageExtensionMatch(path, SVG_EXTENSION_RE)) return '';
    const hashIdx = suffix.indexOf('#');
    if (hashIdx < 0) return '';
    const fragment = suffix.slice(hashIdx);
    if (fragment.length <= 1 || GITHUB_THEME_FRAGMENT_RE.test(fragment)) return '';
    return canonicalizeSVGFragment(fragment);
}

function encodeLiteralPathDelimiters(path: string): string {
    return path
        .replace(/%(?![0-9A-Fa-f]{2})/g, '%25')
        .replace(/#/g, '%23')
        .replace(/\?/g, '%3F');
}

function safeDecodeURIComponent(value: string): string | undefined {
    try {
        const normalized = value.replace(/%(?![0-9A-Fa-f]{2})/g, '%25');
        const decoded = decodeURIComponent(normalized);
        return decoded !== value ? decoded : undefined;
    } catch {
        return undefined;
    }
}

function lookupAliasMap(
    rawCandidates: Set<string>,
    imageAssets?: Record<string, string>,
    imageAliases?: Record<string, string>
): string | undefined {
    if (!imageAssets || !imageAliases) return undefined;
    for (const key of rawCandidates) {
        if (Object.prototype.hasOwnProperty.call(imageAliases, key)) {
            const assetID = imageAliases[key];
            if (assetID && Object.prototype.hasOwnProperty.call(imageAssets, assetID) && imageAssets[assetID]) {
                return imageAssets[assetID];
            }
        }
    }
    return undefined;
}

function lookupImageDataMap(
    candidates: Set<string>,
    imageData?: Record<string, string>
): string | undefined {
    if (!imageData) return undefined;
    for (const key of candidates) {
        if (Object.prototype.hasOwnProperty.call(imageData, key) && imageData[key]) {
            return imageData[key];
        }
    }
    return undefined;
}

export function imageDataForSource(
    source: string,
    imageData?: Record<string, string>,
    imageAssets?: Record<string, string>,
    imageAliases?: Record<string, string>
): string | undefined {
    if (!imageData && !(imageAssets && imageAliases)) return undefined;

    const addVariants = (target: Set<string>, raw: string): void => {
        if (!raw) return;
        target.add(raw);
        const clean = raw.startsWith('./') ? raw.slice(2) : raw;
        target.add(clean);
        if (!raw.startsWith('/') && !/^[a-z][a-z0-9+.-]*:/i.test(raw)) {
            target.add(`./${clean}`);
        }
    };

    const rawCandidates = new Set<string>();
    const { path: stripped } = splitLocalImageSuffix(source);
    addVariants(rawCandidates, source);
    if (stripped !== source) addVariants(rawCandidates, stripped);

    // QS-06: Match Quick Look's raw-spelling `imageAliases` ONLY against raw source spellings and
    // equivalent relative spellings — NEVER percent-decoded strings — so missing `plot%2520A.png`
    // (which decodes to `plot%20A.png`) cannot collide with `plot%20A.png` (`plot A.png`).
    const aliasHit = lookupAliasMap(rawCandidates, imageAssets, imageAliases);
    if (aliasHit) return aliasHit;

    // For legacy `imageData` maps, prefer exact raw spellings first before falling back to
    // percent-decoded file-path keys.
    const rawDataHit = lookupImageDataMap(rawCandidates, imageData);
    if (rawDataHit) return rawDataHit;

    if (imageData) {
        const decodedCandidates = new Set<string>();
        const decodedSource = safeDecodeURIComponent(source);
        if (decodedSource) addVariants(decodedCandidates, decodedSource);
        const decodedStripped = safeDecodeURIComponent(stripped);
        if (decodedStripped) addVariants(decodedCandidates, decodedStripped);
        return lookupImageDataMap(decodedCandidates, imageData);
    }

    return undefined;
}

export function resolveImageSource(source: string, options: RenderOptions): string {
    if (!source || !source.trim()) return '';
    const { path: splitPath, suffix: splitSuffix } = splitLocalImageSuffix(source);
    const svgFragment = preservedSVGFragment(splitPath, splitSuffix);

    const inlinedSource = imageDataForSource(source, options.imageData, options.imageAssets, options.imageAliases);
    if (inlinedSource) {
        return svgFragment && !inlinedSource.includes('#') ? `${inlinedSource}${svgFragment}` : inlinedSource;
    }

    if (source.startsWith('//')) {
        return `https:${source}`;
    }

    const isRemoteOrEmbedded = /^(?:https?:|data:|blob:|local-md:)/i.test(source);
    const isFileScheme = /^file:/i.test(source);
    const hasUnsupportedScheme = /^[a-z][a-z0-9+.-]*:/i.test(source) && !isFileScheme;
    if (isRemoteOrEmbedded || hasUnsupportedScheme) return source;

    // Reject nonlocal `file://host/...` authorities so they never rewrite into local filesystem paths.
    if (isFileScheme && !isLocalFileURL(source)) return source;
    if (!isFileScheme && !options.baseUrl) return source;

    try {
        const cacheBust = options.renderVersion != null ? `?v=${options.renderVersion}` : '';
        if (isFileScheme) {
            const prefixMatch = splitPath.match(/^(file:\/\/(?:localhost)?)(.*)$/i);
            const safeFileURL = prefixMatch
                ? `${prefixMatch[1]}${encodeLiteralPathDelimiters(prefixMatch[2])}`
                : splitPath;
            const fileURL = new URL(safeFileURL);
            return `local-md://${fileURL.pathname}${cacheBust}${svgFragment}`;
        }

        const safePath = encodeLiteralPathDelimiters(splitPath);
        const baseHref = filePathToBaseHref(options.baseUrl!);
        const fileURL = new URL(safePath, baseHref);
        return `local-md://${fileURL.pathname}${cacheBust}${svgFragment}`;
    } catch {
        return source;
    }
}

export interface SrcsetCandidate {
    url: string;
    descriptor: string;
}

function isASCIIWhitespace(ch: string): boolean {
    return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '\f';
}

/**
 * Implements the WHATWG HTML `srcset` parsing algorithm:
 * https://html.spec.whatwg.org/multipage/images.html#parse-a-srcset-attribute
 * Preserves internal commas in URLs (`low,fi.png 1x, hi.png 2x`) and handles
 * descriptorless `data:` URIs followed by `, next.png 2x`.
 */
export function parseSrcset(srcset: string): SrcsetCandidate[] {
    const candidates: SrcsetCandidate[] = [];
    const len = srcset.length;
    let i = 0;

    while (i < len) {
        // 1. Skip leading ASCII whitespace and commas.
        while (i < len && (isASCIIWhitespace(srcset[i]) || srcset[i] === ',')) {
            i++;
        }
        if (i >= len) break;

        // 2. Collect non-ASCII-whitespace characters as URL.
        const urlStart = i;
        while (i < len && !isASCIIWhitespace(srcset[i])) {
            i++;
        }
        let rawUrl = srcset.slice(urlStart, i);

        // 3. If URL ends with comma(s), strip all trailing commas; descriptors are empty.
        if (rawUrl.endsWith(',')) {
            rawUrl = rawUrl.replace(/,+$/, '');
            if (rawUrl) candidates.push({ url: rawUrl, descriptor: '' });
            continue;
        }

        // 4. Parse descriptors (tracking parentheses) until unparenthesized comma or EOF.
        while (i < len && isASCIIWhitespace(srcset[i])) i++;
        const descStart = i;
        let inParens = false;
        while (i < len) {
            const ch = srcset[i];
            if (!inParens) {
                if (ch === ',') break;
                if (ch === '(') inParens = true;
            } else if (ch === ')') {
                inParens = false;
            }
            i++;
        }
        const descriptor = srcset.slice(descStart, i).trim();
        if (i < len && srcset[i] === ',') i++;

        if (rawUrl) {
            candidates.push({ url: rawUrl, descriptor });
        }
    }

    return candidates;
}

/**
 * Rewrites local candidate URLs in an HTML `srcset` attribute (`<source srcset>` / `<img srcset>`)
 * while preserving width (`480w`) and pixel-density (`2x`) descriptors and leaving `data:` URIs intact.
 */
export function rewriteSrcset(srcset: string, options: RenderOptions): string {
    return parseSrcset(srcset)
        .map(({ url, descriptor }) => {
            const resolved = resolveImageSource(url, options);
            return descriptor ? `${resolved} ${descriptor}` : resolved;
        })
        .join(', ');
}
