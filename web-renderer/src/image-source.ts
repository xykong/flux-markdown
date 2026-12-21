import type { RenderOptions } from './render-types';

const KNOWN_IMAGE_EXTENSION_RE = /\.(?:png|apng|jpe?g|jfif|gif|svg|webp|avif|heic|heif|bmp|ico|tiff?)$/i;

/** Only a document-relative source is suitable for replacing an embedded image. */
export function relativeImageSource(source: string | null): string | undefined {
    if (!source || source !== source.trim() || /^(?:[a-z][a-z\d+.-]*:|\/|#)/i.test(source)) return undefined;
    return source;
}

/** True when a source names an absolute local filesystem image (`/path` or `file:///path`). */
export function isAbsoluteLocalImageSource(source: string): boolean {
    return /^\/(?!\/)/.test(source) || /^file:\/\//i.test(source);
}

/** True when a source targets a remote HTTP(S) or protocol-relative resource. */
export function isRemoteImageSource(source: string): boolean {
    return /^https?:/i.test(source) || source.startsWith('//');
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

/**
 * Distinguishes trailing URL query/fragment suffixes (`plain.png?raw=true`,
 * `icon.svg#gh-dark-mode-only`) from literal `#` or `?` characters inside filenames
 * (`screenshot #1.png`, `C# notes/icon.svg#gh-dark-mode-only`).
 */
export function splitLocalImageSuffix(source: string): { path: string; suffix: string } {
    for (let i = 0; i < source.length; i++) {
        const ch = source[i];
        if (ch === '?' || ch === '#') {
            const prefix = source.slice(0, i);
            if (KNOWN_IMAGE_EXTENSION_RE.test(prefix)) {
                return { path: prefix, suffix: source.slice(i) };
            }
        }
    }
    return { path: source, suffix: '' };
}

function encodeLiteralPathDelimiters(path: string): string {
    return path
        .replace(/%(?![0-9A-Fa-f]{2})/g, '%25')
        .replace(/#/g, '%23')
        .replace(/\?/g, '%3F');
}

function safeDecodeURIComponent(value: string): string | undefined {
    try {
        const decoded = decodeURIComponent(value);
        return decoded !== value ? decoded : undefined;
    } catch {
        return undefined;
    }
}

export function imageDataForSource(source: string, imageData?: Record<string, string>): string | undefined {
    if (!imageData) return undefined;

    const candidates = new Set<string>();
    const addVariants = (raw: string): void => {
        if (!raw) return;
        candidates.add(raw);
        const clean = raw.startsWith('./') ? raw.slice(2) : raw;
        candidates.add(clean);
        if (!raw.startsWith('/') && !/^[a-z][a-z0-9+.-]*:/i.test(raw)) {
            candidates.add(`./${clean}`);
        }
    };

    const { path: stripped } = splitLocalImageSuffix(source);
    addVariants(source);
    if (stripped !== source) addVariants(stripped);

    const decodedSource = safeDecodeURIComponent(source);
    if (decodedSource) addVariants(decodedSource);
    const decodedStripped = safeDecodeURIComponent(stripped);
    if (decodedStripped) addVariants(decodedStripped);

    for (const key of candidates) {
        if (Object.prototype.hasOwnProperty.call(imageData, key) && imageData[key]) {
            return imageData[key];
        }
    }
    return undefined;
}

export function resolveImageSource(source: string, options: RenderOptions): string {
    const inlinedSource = imageDataForSource(source, options.imageData);
    if (inlinedSource) return inlinedSource;

    if (source.startsWith('//')) {
        return `https:${source}`;
    }

    const isRemoteOrEmbedded = /^(?:https?:|data:|blob:|local-md:)/i.test(source);
    const hasUnsupportedScheme = /^[a-z][a-z0-9+.-]*:/i.test(source) && !/^file:/i.test(source);
    if (isRemoteOrEmbedded || hasUnsupportedScheme) return source;

    const isFileScheme = /^file:/i.test(source);
    if (!isFileScheme && !options.baseUrl) return source;

    try {
        const cacheBust = options.renderVersion != null ? `?v=${options.renderVersion}` : '';
        if (isFileScheme) {
            const { path } = splitLocalImageSuffix(source);
            const prefixMatch = path.match(/^(file:\/\/(?:localhost)?)(.*)$/i);
            const safeFileURL = prefixMatch
                ? `${prefixMatch[1]}${encodeLiteralPathDelimiters(prefixMatch[2])}`
                : path;
            const fileURL = new URL(safeFileURL);
            return `local-md://${fileURL.pathname}${cacheBust}`;
        }

        const { path } = splitLocalImageSuffix(source);
        const safePath = encodeLiteralPathDelimiters(path);
        const baseHref = filePathToBaseHref(options.baseUrl!);
        const fileURL = new URL(safePath, baseHref);
        return `local-md://${fileURL.pathname}${cacheBust}`;
    } catch {
        return source;
    }
}

/**
 * Rewrites local candidate URLs in an HTML `srcset` attribute (`<source srcset>` / `<img srcset>`)
 * while preserving width (`480w`) and pixel-density (`2x`) descriptors and leaving `data:` URIs intact.
 */
export function rewriteSrcset(srcset: string, options: RenderOptions): string {
    const entries: string[] = [];
    let i = 0;
    const len = srcset.length;

    while (i < len) {
        while (i < len && (srcset[i] === ' ' || srcset[i] === '\t' || srcset[i] === '\n' || srcset[i] === '\r' || srcset[i] === ',')) {
            i++;
        }
        if (i >= len) break;

        const urlStart = i;
        while (i < len && srcset[i] !== ' ' && srcset[i] !== '\t' && srcset[i] !== '\n' && srcset[i] !== '\r') {
            if (srcset[i] === ',') {
                // Allow commas inside `data:...` URIs; otherwise comma terminates a descriptorless URL.
                if (!/^data:/i.test(srcset.slice(urlStart, i + 1))) break;
            }
            i++;
        }
        let rawUrl = srcset.slice(urlStart, i);
        let descriptor = '';

        if (i < len && srcset[i] === ',') {
            i++;
        } else {
            while (i < len && (srcset[i] === ' ' || srcset[i] === '\t' || srcset[i] === '\n' || srcset[i] === '\r')) {
                i++;
            }
            const descStart = i;
            let parenDepth = 0;
            while (i < len) {
                const ch = srcset[i];
                if (ch === '(') parenDepth++;
                else if (ch === ')' && parenDepth > 0) parenDepth--;
                else if (ch === ',' && parenDepth === 0) break;
                i++;
            }
            descriptor = srcset.slice(descStart, i).trim();
            if (i < len && srcset[i] === ',') i++;
        }

        if (!rawUrl) continue;
        // Strip trailing commas if a malformed candidate ended with one.
        if (!/^data:/i.test(rawUrl)) rawUrl = rawUrl.replace(/,+$/, '');
        const resolved = resolveImageSource(rawUrl, options);
        entries.push(descriptor ? `${resolved} ${descriptor}` : resolved);
    }

    return entries.join(', ');
}
