import { closeDiagramFocus } from './diagram-focus';
import { shellElementById } from './reading-controls';
import { buildCleanStaticSourceHTML, restoreDiffStyledElement } from './diff-animator';
import { originalDisplayForCollapsedQuote } from './blockquote-collapse';
import { escapeHtml, MAX_EXPORT_FRONTMATTER_YAML_CHARS } from './frontmatter';
import { FrontMatterTruncatedExportError } from './export-readiness';
import { isAuthorHiddenElement } from './authored-visibility';
import { createUnambiguousAnchorResolver } from './anchor-navigation';
import {
    eligiblePrecedingPictureSources,
    isProvablyInactivePictureSource,
    parseSrcset,
    precedingPictureSources,
    preservedSVGFragment,
    relativeImageSource,
    splitLocalImageSuffix,
    SUPPORTED_PICTURE_SOURCE_TYPES,
} from './image-source';
import { originalDiagramSource } from './diagram-source-store';
import { cloneWithOriginMap, isRendererOwned } from './renderer-owned';
import { rendererLabelsForLanguage } from './renderer-strings';
import { createTSVSourceNotice } from './tsv';
import type { ExportHTMLPackage, ExportImageCandidate, ExportImageSlot, RenderLifecycleStatus } from './render-types';

export interface ActiveSourceSnapshot {
    text: string;
    theme: string;
    format: 'markdown' | 'tsv';
    isTruncated: boolean;
    sourceLineStart?: number;
    sourceLineStartUnknown?: boolean;
}

export interface ExportRevisionState {
    generation: number;
    themeRevision: number;
    themePending?: boolean;
    status: RenderLifecycleStatus;
}

export interface ActiveFrontMatterSnapshot {
    generation: number;
    rawYaml: string;
    truncated: boolean;
}

let activeSourceSnapshot: ActiveSourceSnapshot | null = null;
let activeFrontMatterSnapshot: ActiveFrontMatterSnapshot | null = null;
let revisionProvider: (() => ExportRevisionState) | null = null;

export function setActiveSourceSnapshot(snapshot: ActiveSourceSnapshot | null): void {
    activeSourceSnapshot = snapshot;
}

export function setActiveFrontMatterSnapshot(snapshot: ActiveFrontMatterSnapshot | null): void {
    activeFrontMatterSnapshot = snapshot;
}

export function getActiveFrontMatterSnapshot(): ActiveFrontMatterSnapshot | null {
    return activeFrontMatterSnapshot;
}

export function setExportRevisionProvider(provider: (() => ExportRevisionState) | null): void {
    revisionProvider = provider;
}

export function getActiveSourceSnapshot(): ActiveSourceSnapshot | null {
    return activeSourceSnapshot;
}

/**
 * Shared TSV Source View snapshot builder used by BOTH HTML export and PDF beforeprint
 * so localized `.tsv-truncated` and `.tsv-empty` notices are always preserved without
 * leaking live search highlights (W23), and leading newlines survive HTML parsing (W19).
 */
export function buildTSVSourceFragment(_previewDiv: HTMLElement | null, snapshot: ActiveSourceSnapshot): DocumentFragment {
    const fragment = document.createDocumentFragment();
    // H35-08: Build TSV source notices strictly from byte-truncation / emptiness so complete
    // <500 KiB source exports with >1,000 rows never inject a limited-preview notice.
    const notice = createTSVSourceNotice(snapshot.text, snapshot.isTruncated);
    if (notice) {
        fragment.appendChild(notice);
    }
    const pre = document.createElement('pre');
    // Wrap text inside an inline span so HTML5 parsers never strip a leading LF right after `<pre>` (W19).
    const inner = document.createElement('span');
    inner.textContent = snapshot.text;
    pre.appendChild(inner);
    fragment.appendChild(pre);
    return fragment;
}

function escapeStyleContent(css: string): string {
    return css.replace(/<\/style/gi, '<\\/style');
}

const WOFF2_URL_RE = /url\((["']?)([^)"']+\.woff2(?:\?[^)"']*)?)\1\)/gi;
const cachedBundledFontDataURIs = new Map<string, string>();
let defaultExportResourceTimeoutMs = 8000;

export function setExportResourceTimeoutForTesting(ms: number | null): void {
    defaultExportResourceTimeoutMs = ms ?? 8000;
}

export function clearBundledFontCacheForTesting(): void {
    cachedBundledFontDataURIs.clear();
}

async function fetchArrayBufferWithDeadline(
    url: string,
    deadlineMs: number,
    timeoutCode: string,
    httpErrorCode: string
): Promise<{ ok: true; response: Response; buffer: ArrayBuffer } | { ok: false; error: string }> {
    const remaining = deadlineMs - Date.now();
    if (remaining <= 0) {
        return { ok: false, error: timeoutCode };
    }
    const controller = typeof AbortController === 'function' ? new AbortController() : null;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
        const timeoutPromise = new Promise<never>((_, reject) => {
            timer = setTimeout(() => {
                controller?.abort();
                reject(new Error(timeoutCode));
            }, remaining);
        });
        const workPromise = (async (): Promise<{ ok: true; response: Response; buffer: ArrayBuffer } | { ok: false; error: string }> => {
            const response = await fetch(url, controller ? { signal: controller.signal } : undefined);
            if (!response.ok) {
                return { ok: false, error: httpErrorCode };
            }
            const buffer = await response.arrayBuffer();
            return { ok: true, response, buffer };
        })();
        workPromise.catch(() => {});
        return await Promise.race([workPromise, timeoutPromise]);
    } catch (err) {
        const msg = err instanceof Error && err.message === timeoutCode ? timeoutCode : httpErrorCode;
        return { ok: false, error: msg };
    } finally {
        if (timer !== undefined) clearTimeout(timer);
    }
}

function isBundledWebFontURL(rawUrl: string): URL | null {
    if (!rawUrl || rawUrl.startsWith('data:')) return null;
    try {
        const resolved = new URL(rawUrl, window.location.href);
        if (resolved.origin === window.location.origin || resolved.protocol === 'flux-renderer:') {
            return resolved;
        }
    } catch {
        // Invalid URL handled by caller.
    }
    return null;
}

function resolveStylesheetFontUrls(cssRuleText: string, sheetBaseHref: string): string {
    return cssRuleText.replace(WOFF2_URL_RE, (full, _quote, rawUrl: string) => {
        if (!rawUrl || rawUrl.startsWith('data:')) return full;
        try {
            const resolved = new URL(rawUrl, sheetBaseHref);
            return `url("${resolved.href}")`;
        } catch {
            return full;
        }
    });
}

function substituteCachedWebFonts(cssText: string): { css: string; unresolvedBundledFonts: string[] } {
    const unresolvedBundledFonts: string[] = [];
    const updated = cssText.replace(WOFF2_URL_RE, (full, _quote, rawUrl: string) => {
        if (!rawUrl || rawUrl.startsWith('data:')) return full;
        const direct = cachedBundledFontDataURIs.get(rawUrl);
        if (direct) return `url("${direct}")`;
        const resolved = isBundledWebFontURL(rawUrl);
        if (resolved) {
            const cached = cachedBundledFontDataURIs.get(resolved.href);
            if (cached) return `url("${cached}")`;
            unresolvedBundledFonts.push(resolved.href);
        }
        return full;
    });
    return { css: updated, unresolvedBundledFonts };
}

function extractFontFaceFamily(cssText: string): string {
    const match = /font-family\s*:\s*(?:"([^"]+)"|'([^']+)'|([^;}]+))/i.exec(cssText);
    return (match?.[1] ?? match?.[2] ?? match?.[3] ?? '').trim().toLowerCase();
}

function collectSvgReferencedFontFamilies(svg: SVGSVGElement, matchedCssChunks: readonly string[]): Set<string> {
    const families = new Set<string>();
    const addList = (raw: string | null | undefined) => {
        if (!raw) return;
        for (const part of raw.split(',')) {
            const clean = part.trim().replace(/^["']|["']$/g, '').trim().toLowerCase();
            if (clean) families.add(clean);
        }
    };
    const nodes = [svg, ...Array.from(svg.querySelectorAll('*'))];
    for (const node of nodes) {
        addList((node as HTMLElement | SVGElement).style?.fontFamily);
        addList(node.getAttribute('font-family'));
        if (typeof getComputedStyle === 'function') {
            addList(getComputedStyle(node).fontFamily);
        }
    }
    for (const chunk of matchedCssChunks) {
        const re = /font-family\s*:\s*([^;}]+)/gi;
        let m: RegExpExecArray | null;
        while ((m = re.exec(chunk)) !== null) {
            addList(m[1]);
        }
    }
    return families;
}

/**
 * Collects scoped CSS rules required for standalone SVG `<foreignObject>` exports (KaTeX layout
 * rules and needed `@font-face` declarations with cached inlined WOFF2 data URIs, W22-19, W23-03),
 * reporting any bundled font URLs required by this SVG that were not yet embedded as data URIs.
 */
export function collectStandaloneForeignObjectStylesDetailed(
    svg: SVGSVGElement
): { css: string; unresolvedBundledFonts: string[] } {
    const hasKatex = !!svg.querySelector('.katex');
    const seen = new Set<string>();
    const styleChunks: string[] = [];
    const fontFaceCandidates: Array<{ resolved: string; family: string }> = [];

    for (const sheet of Array.from(document.styleSheets)) {
        try {
            if (!sheet.cssRules) continue;
            const sheetBaseHref = sheet.href || window.location.href;
            for (const rule of Array.from(sheet.cssRules)) {
                if (rule.type === CSSRule.FONT_FACE_RULE) {
                    const resolved = resolveStylesheetFontUrls(rule.cssText, sheetBaseHref);
                    fontFaceCandidates.push({
                        resolved,
                        family: extractFontFaceFamily(resolved),
                    });
                    continue;
                }
                const text = rule.cssText;
                if (hasKatex && text.includes('.katex')) {
                    if (!seen.has(text)) {
                        seen.add(text);
                        styleChunks.push(text);
                    }
                    continue;
                }
                if (rule.type === CSSRule.STYLE_RULE) {
                    const selector = (rule as CSSStyleRule).selectorText;
                    if (!selector) continue;
                    try {
                        if (svg.querySelector(selector)) {
                            if (!seen.has(text)) {
                                seen.add(text);
                                styleChunks.push(text);
                            }
                        }
                    } catch {
                        // Ignore non-queryable pseudo-element selectors unless KaTeX-scoped.
                    }
                }
            }
        } catch {
            // Skip cross-origin stylesheets safely.
        }
    }

    const fontChunks: string[] = [];
    const unresolvedSet = new Set<string>();
    let referencedFamilies: Set<string> | null = null;

    for (const candidate of fontFaceCandidates) {
        const isKatexFont = candidate.family.startsWith('katex');
        let needed = false;
        if (isKatexFont) {
            needed = hasKatex;
        } else if (candidate.family) {
            referencedFamilies ??= collectSvgReferencedFontFamilies(svg, styleChunks);
            needed = referencedFamilies.has(candidate.family);
        }
        if (!needed) continue;
        const { css, unresolvedBundledFonts } = substituteCachedWebFonts(candidate.resolved);
        for (const u of unresolvedBundledFonts) unresolvedSet.add(u);
        if (!seen.has(css)) {
            seen.add(css);
            fontChunks.push(css);
        }
    }

    return {
        css: escapeStyleContent([...fontChunks, ...styleChunks].join('\n')),
        unresolvedBundledFonts: Array.from(unresolvedSet),
    };
}

/**
 * Collects scoped CSS rules required for standalone SVG `<foreignObject>` exports (KaTeX layout
 * rules and `@font-face` declarations with cached inlined WOFF2 data URIs, W22-19).
 */
export function collectStandaloneForeignObjectStyles(svg: SVGSVGElement): string {
    return collectStandaloneForeignObjectStylesDetailed(svg).css;
}

/** Preloads and caches bundled WOFF2 fonts as data URIs when KaTeX CSS loads (W22-19, W22-20). */
export async function preloadBundledWebFonts(timeoutMs = 8000): Promise<boolean> {
    const cssText = collectStylesheetRules(true);
    const res = await inlineBundledWebFonts(cssText, timeoutMs);
    return res.ok;
}

export function clearBundledWebFontCacheForTesting(): void {
    cachedBundledFontDataURIs.clear();
}

export function collectStylesheetRules(includeWebFonts = true): string {
    const seen = new Set<string>();
    const chunks: string[] = [];
    for (const sheet of Array.from(document.styleSheets)) {
        try {
            if (!sheet.cssRules) continue;
            const sheetBaseHref = sheet.href || window.location.href;
            for (const rule of Array.from(sheet.cssRules)) {
                if (!includeWebFonts && rule.type === CSSRule.FONT_FACE_RULE) continue;
                const rawText = rule.cssText;
                const text = includeWebFonts && rule.type === CSSRule.FONT_FACE_RULE
                    ? resolveStylesheetFontUrls(rawText, sheetBaseHref)
                    : rawText;
                if (!seen.has(text)) {
                    seen.add(text);
                    chunks.push(text);
                }
            }
        } catch {
            // Cross-origin stylesheet access throws SecurityError; skip safely.
        }
    }
    return escapeStyleContent(chunks.join('\n'));
}

function uint8ToBase64(bytes: Uint8Array): string {
    let binary = '';
    const chunkSize = 0x8000;
    for (let i = 0; i < bytes.length; i += chunkSize) {
        binary += String.fromCharCode(...bytes.subarray(i, i + chunkSize));
    }
    return btoa(binary);
}

/**
 * Inlines bundled KaTeX WOFF2 fonts referenced by `@font-face` rules so standalone
 * HTML exports containing Mermaid math render self-contained glyphs offline.
 * Enforces a bounded deadline and reports failure if a bundled font cannot be fetched.
 */
async function inlineBundledWebFonts(
    cssText: string,
    timeoutMs = defaultExportResourceTimeoutMs
): Promise<{ css: string; ok: boolean; error?: string }> {
    if (typeof fetch !== 'function') return { css: cssText, ok: true };
    const matches = Array.from(cssText.matchAll(WOFF2_URL_RE));
    if (!matches.length) return { css: cssText, ok: true };

    const replacements = new Map<string, string>();
    const maxFontBytes = 2 * 1024 * 1024;
    let totalFontBytes = 0;
    const maxTotalFontBytes = 8 * 1024 * 1024;
    const deadline = Date.now() + timeoutMs;

    for (const match of matches) {
        const rawUrl = match[2];
        if (!rawUrl || rawUrl.startsWith('data:') || replacements.has(rawUrl)) continue;
        let resolved: URL;
        try {
            resolved = new URL(rawUrl, window.location.href);
        } catch {
            return { css: cssText, ok: false, error: 'font-url-invalid' };
        }
        // Only inline same-origin bundled renderer fonts (never arbitrary remote URLs).
        if (resolved.origin !== window.location.origin && resolved.protocol !== 'flux-renderer:') continue;

        const cached = cachedBundledFontDataURIs.get(resolved.href) ?? cachedBundledFontDataURIs.get(rawUrl);
        if (cached) {
            replacements.set(rawUrl, cached);
            continue;
        }

        const fetched = await fetchArrayBufferWithDeadline(
            resolved.href,
            deadline,
            'font-load-timeout',
            'font-load-failed'
        );
        if (!fetched.ok) {
            return { css: cssText, ok: false, error: fetched.error };
        }
        const { buffer } = fetched;
        if (buffer.byteLength === 0 || buffer.byteLength > maxFontBytes) {
            return { css: cssText, ok: false, error: 'font-size-invalid' };
        }
        if (totalFontBytes + buffer.byteLength > maxTotalFontBytes) {
            return { css: cssText, ok: false, error: 'font-budget-exceeded' };
        }
        totalFontBytes += buffer.byteLength;
        const dataUri = `data:font/woff2;base64,${uint8ToBase64(new Uint8Array(buffer))}`;
        cachedBundledFontDataURIs.set(resolved.href, dataUri);
        replacements.set(rawUrl, dataUri);
    }

    if (!replacements.size) return { css: cssText, ok: true };
    const updated = cssText.replace(WOFF2_URL_RE, (full, _quote, rawUrl: string) => {
        const inlined = replacements.get(rawUrl);
        return inlined ? `url("${inlined}")` : full;
    });
    return { css: updated, ok: true };
}

function isLocalExportURL(url: string): boolean {
    return /^(?:local-md|file):/i.test(url);
}

function generateUniqueExportNonce(existingContent: string): string {
    for (let attempt = 0; attempt < 8; attempt++) {
        let hex = '';
        if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') {
            const buf = new Uint32Array(4);
            crypto.getRandomValues(buf);
            hex = Array.from(buf).map(n => n.toString(16).padStart(8, '0')).join('');
        } else {
            hex = `${Date.now().toString(16)}${Math.random().toString(16).slice(2)}${Math.random().toString(16).slice(2)}`;
        }
        const prefix = `__FLUX_IMG_${hex}_`;
        if (!existingContent.includes(prefix)) return prefix;
    }
    return `__FLUX_IMG_${Date.now().toString(36)}_`;
}

interface BlobImageRef {
    url: string;
    apply: (dataUri: string) => void;
}

function collectBlobImageRefs(
    clone: Element | null,
    slots: readonly ExportImageSlot[] = []
): BlobImageRef[] {
    const refs: BlobImageRef[] = [];
    if (clone) {
        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const entries = parseSrcset(rawSrcset);
            if (!entries.some(e => /^blob:/i.test(e.url))) return;
            const resolvedEntries = entries.map(e => ({ ...e }));
            for (const entry of resolvedEntries) {
                if (/^blob:/i.test(entry.url)) {
                    refs.push({
                        url: entry.url,
                        apply: (dataUri: string) => {
                            entry.url = dataUri;
                            el.setAttribute(
                                'srcset',
                                resolvedEntries.map(e => (e.descriptor ? `${e.url} ${e.descriptor}` : e.url)).join(', ')
                            );
                        },
                    });
                }
            }
        });
        clone.querySelectorAll<HTMLImageElement>('img[src]').forEach(img => {
            const src = (img.getAttribute('src') || '').trim();
            if (!/^blob:/i.test(src)) return;
            refs.push({
                url: src,
                apply: (dataUri: string) => img.setAttribute('src', dataUri),
            });
        });
        clone.querySelectorAll('svg image').forEach(svgImg => {
            const hasStandardHref = svgImg.hasAttribute('href');
            const rawHref = hasStandardHref
                ? (svgImg.getAttribute('href') ?? '').trim()
                : (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? svgImg.getAttribute('xlink:href') ?? '').trim();
            if (!/^blob:/i.test(rawHref)) return;
            refs.push({
                url: rawHref,
                apply: (dataUri: string) => {
                    if (hasStandardHref) svgImg.setAttribute('href', dataUri);
                    else svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', dataUri);
                },
            });
        });
    }
    // Also collect transient `blob:` URLs moved into tokenized `srcset` slots (mixed local + blob, W23-02).
    for (const slot of slots) {
        for (const candidate of slot.candidates) {
            const trimmed = candidate.url.trim();
            if (!/^blob:/i.test(trimmed)) continue;
            refs.push({
                url: trimmed,
                apply: (dataUri: string) => {
                    candidate.url = dataUri;
                },
            });
        }
    }
    return refs;
}

async function materializeBlobImageRefs(
    refs: BlobImageRef[],
    timeoutMs = defaultExportResourceTimeoutMs
): Promise<{ ok: boolean; error?: string }> {
    if (refs.length === 0) return { ok: true };
    if (typeof fetch !== 'function') {
        return { ok: false, error: 'blob-image-unavailable' };
    }
    const cache = new Map<string, string>();
    const maxSingleBytes = 10 * 1024 * 1024;
    const maxTotalBytes = 24 * 1024 * 1024;
    let totalBytes = 0;
    const deadline = Date.now() + timeoutMs;

    for (const ref of refs) {
        const baseUrl = ref.url.split('#')[0];
        const hashIdx = ref.url.indexOf('#');
        const fragment = hashIdx >= 0 ? ref.url.slice(hashIdx) : '';
        const cached = cache.get(baseUrl);
        if (cached) {
            ref.apply(cached + fragment);
            continue;
        }
        const fetched = await fetchArrayBufferWithDeadline(
            baseUrl,
            deadline,
            'blob-image-timeout',
            'blob-image-unavailable'
        );
        if (!fetched.ok) {
            return { ok: false, error: fetched.error };
        }
        const { response, buffer } = fetched;
        if (buffer.byteLength === 0 || buffer.byteLength > maxSingleBytes) {
            return { ok: false, error: 'blob-image-invalid' };
        }
        if (totalBytes + buffer.byteLength > maxTotalBytes) {
            return { ok: false, error: 'blob-image-budget-exceeded' };
        }
        totalBytes += buffer.byteLength;
        const rawMime = (response.headers?.get('content-type') || '').split(';')[0].trim().toLowerCase();
        const mime = rawMime.startsWith('image/') ? rawMime : 'application/octet-stream';
        if (!mime.startsWith('image/')) {
            return { ok: false, error: 'blob-image-unsupported' };
        }
        const dataUri = `data:${mime};base64,${uint8ToBase64(new Uint8Array(buffer))}`;
        cache.set(baseUrl, dataUri);
        ref.apply(dataUri + fragment);
    }
    return { ok: true };
}

function buildCleanPreviewCloneDom(
    previewDiv: HTMLElement | null,
    tokenizeLocalImages: boolean
): { clone: HTMLElement | null; staticHTML?: string; slots: ExportImageSlot[]; hasBlobImages: boolean; frontMatterTruncatedError?: boolean } {
    const slots: ExportImageSlot[] = [];
    if (!previewDiv) return { clone: null, staticHTML: '', slots, hasBlobImages: false };

    const isSourceMode = previewDiv.classList.contains('source-mode');

    // Clean static source export with zero deleted diff lines or transient marks.
    if (isSourceMode && activeSourceSnapshot) {
        if (activeSourceSnapshot.format === 'tsv') {
            const container = document.createElement('div');
            container.appendChild(buildTSVSourceFragment(previewDiv, activeSourceSnapshot));
            return { clone: null, staticHTML: container.innerHTML, slots, hasBlobImages: false };
        }
        return {
            clone: null,
            staticHTML: buildCleanStaticSourceHTML(
                activeSourceSnapshot.text,
                activeSourceSnapshot.theme,
                activeSourceSnapshot.sourceLineStart ?? 0,
                activeSourceSnapshot.sourceLineStartUnknown === true
            ),
            slots,
            hasBlobImages: false,
        };
    }

    const { clone, origins } = cloneWithOriginMap(previewDiv);

    const hasOwned = (el: Element, category: Parameters<typeof isRendererOwned>[1]): boolean => {
        const orig = origins.get(el);
        return !!orig && isRendererOwned(orig, category);
    };

    // Expand truncated preview YAML frontmatter to the complete escaped YAML within bounded
    // export limits, or fail export explicitly when YAML exceeds the export limit or when an
    // expected truncated frontmatter snapshot has no restorable owned preview node (W24-03, W26-03).
    let frontMatterTruncatedError = false;
    let expandedTruncatedFrontMatterCount = 0;
    const revForFm = revisionProvider ? revisionProvider() : null;
    const expectsTruncatedFrontMatter = activeFrontMatterSnapshot !== null
        && activeFrontMatterSnapshot.truncated
        && (revForFm === null || activeFrontMatterSnapshot.generation === revForFm.generation);
    for (const pre of Array.from(clone.querySelectorAll('pre[data-frontmatter-truncated="true"]'))) {
        if (!hasOwned(pre, 'frontmatter-truncated')) continue;
        if (!expectsTruncatedFrontMatter || activeFrontMatterSnapshot!.rawYaml.length > MAX_EXPORT_FRONTMATTER_YAML_CHARS) {
            frontMatterTruncatedError = true;
            break;
        }
        const codeEl = pre.querySelector('code.language-yaml') ?? pre.querySelector('code');
        if (!codeEl) {
            frontMatterTruncatedError = true;
            break;
        }
        codeEl.textContent = activeFrontMatterSnapshot!.rawYaml;
        pre.removeAttribute('data-frontmatter-truncated');
        pre.classList.remove('line-numbers');
        expandedTruncatedFrontMatterCount++;
    }
    if (!frontMatterTruncatedError && expectsTruncatedFrontMatter && expandedTruncatedFrontMatterCount === 0) {
        frontMatterTruncatedError = true;
    }
    if (frontMatterTruncatedError) {
        return { clone: null, staticHTML: '', slots: [], hasBlobImages: false, frontMatterTruncatedError: true };
    }

    // Strip ONLY renderer-owned controls, wrappers, highlights, placeholders and diff markers
    // so user-authored elements with colliding class names stay completely intact.
    const allCloned = Array.from(clone.querySelectorAll('*'));
    for (const el of allCloned) {
        if (!clone.contains(el)) continue;
        if (hasOwned(el, 'ui-control') || hasOwned(el, 'diff-marker')) {
            el.remove();
            continue;
        }
        if (hasOwned(el, 'blockquote-placeholder')) {
            el.remove();
            continue;
        }
        // Restore every renderer-collapsed blockquote directly via its registered live origin
        // rather than relying on sibling adjacency to the placeholder button (W11-01).
        if (el instanceof HTMLElement) {
            const origQuote = origins.get(el);
            const origDisplay = origQuote ? originalDisplayForCollapsedQuote(origQuote) : undefined;
            if (origDisplay !== undefined) {
                el.style.display = origDisplay;
                el.removeAttribute('data-flux-collapsed');
            }
        }
        if (hasOwned(el, 'ui-wrapper')) {
            el.replaceWith(...Array.from(el.childNodes));
            continue;
        }
        if (hasOwned(el, 'search-highlight')) {
            el.replaceWith(document.createTextNode(el.textContent || ''));
            continue;
        }
        if (hasOwned(el, 'math-search-highlight')) {
            el.classList.remove('math-search-highlight');
        }
        if (hasOwned(el, 'svg-search-highlight')) {
            el.classList.remove('svg-search-highlight');
        }
        if (hasOwned(el, 'search-active')) {
            el.classList.remove('search-highlight-active');
        }
        if (hasOwned(el, 'diff-char-added')) {
            el.replaceWith(...Array.from(el.childNodes));
            continue;
        }
        if (hasOwned(el, 'diff-styled') && (el instanceof HTMLElement || el instanceof SVGElement)) {
            const orig = origins.get(el);
            if (orig instanceof HTMLElement || orig instanceof SVGElement) {
                restoreDiffStyledElement(el, orig);
            }
        }
    }

    // Only apply source-diff fallback removal when actually in source-mode without an active snapshot.
    if (isSourceMode) {
        clone.querySelectorAll('.source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting, .diff-char-removed, .diff-gutter-badge').forEach(el => el.remove());
    }

    // Normalize Mermaid SVGs in static HTML exports so a diagram that was hidden inside a
    // collapsed blockquote or closed <details> never exports with a degenerate 1px width (W17),
    // restricting strictly to registered Mermaid hosts via their live origin (WR-06).
    clone.querySelectorAll<HTMLElement>('.mermaid').forEach(host => {
        const origHost = origins.get(host);
        if (!origHost || originalDiagramSource(origHost)?.language !== 'mermaid') return;
        const svg = host.querySelector<SVGSVGElement>(':scope > svg, :scope > .mermaid-viewport > svg');
        if (!svg) return;
        const vb = (svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(Number);
        if (vb.length === 4 && vb.every(Number.isFinite) && vb[2] > 0 && vb[3] > 0) {
            const currentW = parseFloat(svg.style.width || '');
            if (!Number.isFinite(currentW) || currentW <= 1) {
                svg.style.width = `${vb[2]}px`;
            }
            svg.style.maxWidth = '100%';
            svg.style.height = 'auto';
        }
    });

    // Rewrite internal `#fragment` links using a single pre-indexed O(H + L) unambiguous resolver
    // so large manuals with many missing/fuzzy links never rescan the clone per miss (W03, W8-16, W22-22, R52 W-02).
    const resolveAnchorId = createUnambiguousAnchorResolver(clone);
    const explicitIds = new Set<string>();
    const survivingIds = new Set<string>();
    const slugToId = new Map<string, string>();
    clone.querySelectorAll<HTMLElement>('[id]').forEach(el => {
        const id = el.getAttribute('id');
        const slug = el.getAttribute('data-heading-slug');
        if (id) {
            survivingIds.add(id);
            if (slug === null || slug === id) {
                explicitIds.add(id);
            }
        }
        if (slug && id && slug !== id && !slugToId.has(slug)) {
            slugToId.set(slug, id);
        }
    });
    clone.querySelectorAll('a').forEach(link => {
        const standardHref = link.getAttribute('href');
        const xlinkHref = link.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? link.getAttribute('xlink:href');
        const rawHref = standardHref !== null ? standardHref : (xlinkHref || '');
        if (!rawHref.startsWith('#')) return;
        const rawFrag = rawHref.slice(1);
        if (!rawFrag) return;
        let decoded = rawFrag;
        try { decoded = decodeURIComponent(rawFrag); } catch { /* keep raw */ }
        const setAnchorHref = (value: string) => {
            link.setAttribute('href', value);
            link.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
            link.removeAttribute('xlink:href');
        };
        if (explicitIds.has(decoded) || explicitIds.has(rawFrag)) {
            if (standardHref === null) setAnchorHref(rawHref);
            return;
        }
        const slugMapped = slugToId.get(decoded) ?? slugToId.get(rawFrag);
        if (slugMapped) {
            setAnchorHref(`#${slugMapped}`);
            return;
        }
        if (survivingIds.has(decoded) || survivingIds.has(rawFrag)) {
            if (standardHref === null) setAnchorHref(rawHref);
            return;
        }
        const canonicalId = resolveAnchorId(decoded);
        if (canonicalId) {
            setAnchorHref(`#${canonicalId}`);
        } else if (standardHref === null) {
            setAnchorHref(rawHref);
        }
    });
    clone.querySelectorAll('[data-heading-unicode-slug]').forEach(el => el.removeAttribute('data-heading-unicode-slug'));

    // Preserve safe relative originals before stripping internal preview metadata attributes.
    const relativeOriginals = new WeakMap<Element, string>();
    const relativeSrcsetOriginals = new WeakMap<Element, Array<{ url: string; descriptor: string }>>();
    clone.querySelectorAll('[data-original-image-source]').forEach(el => {
        const origAttr = el.getAttribute('data-original-image-source');
        const rel = relativeImageSource(origAttr);
        if (rel) relativeOriginals.set(el, rel);
    });
    clone.querySelectorAll('[data-original-image-srcset]').forEach(el => {
        const raw = el.getAttribute('data-original-image-srcset');
        if (!raw) return;
        const parsed = parseSrcset(raw);
        if (parsed.length > 0) relativeSrcsetOriginals.set(el, parsed);
    });

    // Strip internal preview metadata and any raw diagram source attributes so machine paths
    // or unpublished Vega data / Mermaid comments never leak into exported HTML.
    clone.querySelectorAll('[data-original-image-source], [data-original-image-srcset], [data-choose-image-folder], [data-vega-source], [data-mermaid-source], [data-typst-source], [data-typst-lang], [data-flux-collapsed], [data-flux-ui-control], [data-footnote-label], [data-footnote-inline]').forEach(el => {
        el.removeAttribute('data-original-image-source');
        el.removeAttribute('data-original-image-srcset');
        el.removeAttribute('data-choose-image-folder');
        el.removeAttribute('data-vega-source');
        el.removeAttribute('data-mermaid-source');
        el.removeAttribute('data-typst-source');
        el.removeAttribute('data-typst-lang');
        el.removeAttribute('data-flux-collapsed');
        el.removeAttribute('data-flux-ui-control');
        el.removeAttribute('data-footnote-label');
        el.removeAttribute('data-footnote-inline');
    });

    const matchesSelectedURL = (candidateURL: string, selectedURL: string): boolean => {
        if (!selectedURL) return false;
        if (candidateURL === selectedURL) return true;
        try {
            return new URL(candidateURL, window.location.href).href === selectedURL;
        } catch {
            return false;
        }
    };

    const matchesMediaQuery = (source: HTMLSourceElement): boolean => {
        const rawMedia = (source.getAttribute('media') || '').trim();
        if (!rawMedia) return true;
        if (typeof window.matchMedia !== 'function') return false;
        try {
            return window.matchMedia(rawMedia).matches;
        } catch {
            return false;
        }
    };

    const isUsablePictureSource = (
        source: HTMLSourceElement,
        selectedURL: string,
        selectedOwnedBySource?: Element | null
    ): boolean => {
        // R43 F-04: Exclude provably inactive `<source>` elements (impossible `media` or unsupported
        // `type`) BEFORE checking selected-URL equality so a shared URL inside an inactive `<source>`
        // never makes an inactive remote candidate appear usable or joins the fallback image's group.
        if (isProvablyInactivePictureSource(source)) return false;
        const ss = (source.getAttribute('srcset') || '').trim();
        if (!ss) return false;
        const parsed = parseSrcset(ss);
        if (parsed.length === 0) return false;
        const rawType = (source.getAttribute('type') || '').trim().split(';')[0].trim().toLowerCase();
        if (rawType && !SUPPORTED_PICTURE_SOURCE_TYPES.has(rawType)) {
            return false;
        }
        if (selectedOwnedBySource === source) {
            return true;
        }
        if (selectedOwnedBySource === undefined && selectedURL && parsed.some(c => matchesSelectedURL(c.url, selectedURL))) {
            return true;
        }
        return matchesMediaQuery(source);
    };

    /**
     * Resolves which element inside `picture` owns the live `selectedURL` strictly among eligible
     * preceding `<source>` elements (excluding provably inactive and trailing sources) and `img`
     * in HTML `<picture>` order (R43 F-04).
     */
    const resolvePictureSelectionOwner = (
        picture: Element,
        img: HTMLImageElement,
        selectedURL: string
    ): { eligibleSources: HTMLSourceElement[]; owner: Element | null; browserRejectedAllSources: boolean } => {
        const eligibleSources = eligiblePrecedingPictureSources(picture, img);
        if (!selectedURL) {
            return { eligibleSources, owner: null, browserRejectedAllSources: false };
        }
        const sourceContainsSelected = (source: HTMLSourceElement): boolean => {
            const ss = (source.getAttribute('srcset') || '').trim();
            return !!ss && parseSrcset(ss).some(c => matchesSelectedURL(c.url, selectedURL));
        };
        const imgAttrSrc = (img.getAttribute('src') || '').trim();
        const imgAttrSrcset = (img.getAttribute('srcset') || '').trim();
        const imgContainsSelected = (!!imgAttrSrc && matchesSelectedURL(imgAttrSrc, selectedURL))
            || (!!imgAttrSrcset && parseSrcset(imgAttrSrcset).some(c => matchesSelectedURL(c.url, selectedURL)));

        // First prefer an eligible preceding `<source>` whose `media` matches the current viewport.
        for (const source of eligibleSources) {
            if (matchesMediaQuery(source) && sourceContainsSelected(source)) {
                return { eligibleSources, owner: source, browserRejectedAllSources: false };
            }
        }
        // If `img` itself holds `selectedURL` and no media-matching eligible `<source>` matched it,
        // the browser fell through to `<img>`.
        if (imgContainsSelected) {
            return { eligibleSources, owner: img, browserRejectedAllSources: true };
        }
        // Otherwise (e.g. jsdom without full `matchMedia` support), credit the first eligible
        // preceding `<source>` containing `selectedURL`.
        for (const source of eligibleSources) {
            if (sourceContainsSelected(source)) {
                return { eligibleSources, owner: source, browserRejectedAllSources: false };
            }
        }
        return { eligibleSources, owner: null, browserRejectedAllSources: false };
    };

    if (tokenizeLocalImages) {
        // R44 F-02: Permanently author-hidden images (display:none, hidden, visibility:hidden
        // without visible override) are skipped by export readiness and must never emit required
        // slots or required responsive groups that block standalone HTML save when unavailable,
        // while revealable <details> and renderer-collapsed blockquotes stay eligible.
        const isAuthorHiddenClone = (el: Element): boolean => {
            const orig = origins.get(el);
            return !!orig && isAuthorHiddenElement(orig, previewDiv, { includeAriaHidden: false });
        };

        // Generate an unpredictable per-export token prefix verified absent from serialized document content.
        const tokenPrefix = generateUniqueExportNonce(clone.innerHTML);
        let slotIndex = 0;
        let pictureGroupIndex = 0;
        const nextToken = () => `${tokenPrefix}${slotIndex++}__`;

        // Model responsive `<picture>` AND standalone `<img srcset="...">` alternatives as one group
        // carrying the live image's selected `currentSrc` so an unavailable unused fallback never
        // blocks a loaded responsive image AND a responsive image whose only usable local candidate
        // disappears fails export cleanly even when an inactive `<source media="...">` exists (W14-05, W16-02, W19-03, R43 F-04).
        const responsiveGroupByEl = new WeakMap<Element, {
            id: string;
            selectedURL: string;
            selectedOwner?: Element | null;
            hasNonLocalFallback: boolean;
            authorHidden: boolean;
            usableSources?: WeakSet<HTMLSourceElement>;
        }>();
        clone.querySelectorAll<HTMLPictureElement>('picture').forEach(picture => {
            const img = Array.from(picture.children).find((c): c is HTMLImageElement => c.tagName === 'IMG') ?? picture.querySelector('img');
            if (!img) return;
            const origImg = origins.get(img);
            const authorHidden = isAuthorHiddenClone(img);
            const selectedURL = origImg instanceof HTMLImageElement ? (origImg.currentSrc || '').trim() : '';
            const { eligibleSources, owner, browserRejectedAllSources } = resolvePictureSelectionOwner(picture, img, selectedURL);
            const imgAttrSrc = (img.getAttribute('src') || '').trim();
            const imgAttrSrcset = (img.getAttribute('srcset') || '').trim();

            const usableSources = new WeakSet<HTMLSourceElement>();
            let hasNonLocalFallback = false;
            if (imgAttrSrc && (imgAttrSrc.startsWith('data:') || !isLocalExportURL(imgAttrSrc))) {
                hasNonLocalFallback = true;
            }
            if (!hasNonLocalFallback && imgAttrSrcset) {
                if (parseSrcset(imgAttrSrcset).some(c => c.url.startsWith('data:') || !isLocalExportURL(c.url))) {
                    hasNonLocalFallback = true;
                }
            }
            for (const child of eligibleSources) {
                if (browserRejectedAllSources) continue;
                if (!isUsablePictureSource(child, selectedURL, owner)) continue;
                usableSources.add(child);
                if (!hasNonLocalFallback) {
                    const ss = (child.getAttribute('srcset') || '').trim();
                    if (ss && parseSrcset(ss).some(c => c.url.startsWith('data:') || !isLocalExportURL(c.url))) {
                        hasNonLocalFallback = true;
                    }
                }
            }
            responsiveGroupByEl.set(picture, {
                id: `pic-${pictureGroupIndex++}`,
                selectedURL,
                selectedOwner: owner,
                hasNonLocalFallback,
                authorHidden,
                usableSources,
            });
        });

        clone.querySelectorAll<HTMLImageElement>('img[srcset]').forEach(img => {
            if (img.closest('picture')) return;
            const rawSrcset = (img.getAttribute('srcset') || '').trim();
            if (!rawSrcset) return;
            const parsedSrcset = parseSrcset(rawSrcset);
            if (parsedSrcset.length === 0) return;
            const origImg = origins.get(img);
            const authorHidden = isAuthorHiddenClone(img);
            const selectedURL = origImg instanceof HTMLImageElement ? (origImg.currentSrc || '').trim() : '';
            const imgAttrSrc = (img.getAttribute('src') || '').trim();
            let hasNonLocalFallback = false;
            if (imgAttrSrc && (imgAttrSrc.startsWith('data:') || !isLocalExportURL(imgAttrSrc))) {
                hasNonLocalFallback = true;
            }
            if (!hasNonLocalFallback && parsedSrcset.some(c => c.url.startsWith('data:') || !isLocalExportURL(c.url))) {
                hasNonLocalFallback = true;
            }
            responsiveGroupByEl.set(img, {
                id: `img-${pictureGroupIndex++}`,
                selectedURL,
                hasNonLocalFallback,
                authorHidden,
            });
        });

        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const picture = el.closest('picture');
            const group = (picture ? responsiveGroupByEl.get(picture) : undefined) ?? responsiveGroupByEl.get(el);
            const isInactiveSource = Boolean(
                group && el.tagName === 'SOURCE' && group.usableSources !== undefined && !group.usableSources.has(el as HTMLSourceElement)
            );
            const canOwnSelected = Boolean(
                group
                && !isInactiveSource
                && (group.selectedOwner === undefined || group.selectedOwner === null || group.selectedOwner === el)
            );
            const parsed = parseSrcset(rawSrcset);
            const candidates: ExportImageCandidate[] = parsed.map(({ url, descriptor }) => {
                const { path, suffix } = splitLocalImageSuffix(url);
                const fragment = preservedSVGFragment(path, suffix) || undefined;
                const selected = canOwnSelected && group ? (matchesSelectedURL(url, group.selectedURL) || undefined) : undefined;
                return {
                    url,
                    descriptor: descriptor || undefined,
                    isLocal: isLocalExportURL(url),
                    fragment,
                    selected,
                };
            });
            if (!candidates.some(c => c.isLocal)) return;
            const token = nextToken();
            if (group) {
                slots.push({
                    token,
                    attribute: 'srcset',
                    required: false,
                    groupId: (group.authorHidden || group.hasNonLocalFallback || isInactiveSource) ? undefined : group.id,
                    candidates,
                });
            } else {
                const isRequired = el.tagName === 'IMG' && !el.getAttribute('src') && !isAuthorHiddenClone(el);
                slots.push({ token, attribute: 'srcset', required: isRequired, candidates });
            }
            el.setAttribute('srcset', token);
        });

        clone.querySelectorAll<HTMLImageElement>('img[src]').forEach(img => {
            const attrSrc = img.getAttribute('src') || '';
            const resolved = (!attrSrc || attrSrc.startsWith('data:')) ? attrSrc : (isLocalExportURL(attrSrc) ? attrSrc : img.src || attrSrc);
            if (!resolved || resolved.startsWith('data:')) return;
            if (isLocalExportURL(resolved)) {
                const { path, suffix } = splitLocalImageSuffix(resolved);
                const fragment = preservedSVGFragment(path, suffix) || undefined;
                const token = nextToken();
                const picture = img.closest('picture');
                const group = (picture ? responsiveGroupByEl.get(picture) : undefined) ?? responsiveGroupByEl.get(img);
                if (group) {
                    const canOwnSelected = group.selectedOwner === undefined || group.selectedOwner === null || group.selectedOwner === img;
                    const selected = canOwnSelected ? (matchesSelectedURL(resolved, group.selectedURL) || undefined) : undefined;
                    slots.push({
                        token,
                        attribute: 'src',
                        required: false,
                        groupId: (group.authorHidden || group.hasNonLocalFallback) ? undefined : group.id,
                        candidates: [{ url: resolved, isLocal: true, fragment, selected }],
                    });
                } else {
                    slots.push({
                        token,
                        attribute: 'src',
                        required: !isAuthorHiddenClone(img),
                        candidates: [{ url: resolved, isLocal: true, fragment }],
                    });
                }
                img.setAttribute('src', token);
            } else {
                img.setAttribute('src', resolved);
            }
        });

        clone.querySelectorAll('svg image').forEach(svgImg => {
            // SVG 2 attribute-presence precedence matching native MarkdownImageDataCollector (W11-13, Q13-17).
            const hasStandardHrefAttr = svgImg.hasAttribute('href');
            const rawHref = hasStandardHrefAttr
                ? (svgImg.getAttribute('href') ?? '').trim()
                : (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? svgImg.getAttribute('xlink:href') ?? '').trim();
            if (hasStandardHrefAttr) {
                svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                svgImg.removeAttribute('xlink:href');
                if (!rawHref) {
                    svgImg.removeAttribute('href');
                    return;
                }
            }
            if (!rawHref || rawHref.startsWith('data:')) return;
            if (isLocalExportURL(rawHref)) {
                const { path, suffix } = splitLocalImageSuffix(rawHref);
                const fragment = preservedSVGFragment(path, suffix) || undefined;
                const token = nextToken();
                const attribute: 'href' | 'xlink:href' = hasStandardHrefAttr ? 'href' : 'xlink:href';
                slots.push({
                    token,
                    attribute,
                    required: !isAuthorHiddenClone(svgImg),
                    candidates: [{ url: rawHref, isLocal: true, fragment }],
                });
                if (hasStandardHrefAttr) svgImg.setAttribute('href', token);
                else svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', token);
            }
        });
    } else {
        const isAuthorHiddenClone = (el: Element): boolean => {
            const orig = origins.get(el);
            return !!orig && isAuthorHiddenElement(orig, previewDiv, { includeAriaHidden: false });
        };
        // Standalone synchronous JS export without native inliner: never leak local-md:// or file:// machine paths,
        // while preserving safe relative candidate originals and their descriptors (W32-10).
        // W34-01 & W35-04: Record which `<img>` groups originally had usable candidates before cleanup
        // and apply the same `<picture><source>` media/type eligibility check as packaging so
        // an inactive or unsupported `<source>` never masks a broken synchronous export.
        const imgsWithOriginalCandidates = new Set<HTMLImageElement>();
        const imgsWithDroppedLocal = new Set<HTMLImageElement>();
        const picturesWithDroppedLocal = new Set<Element>();
        const pictureSelectedMeta = new WeakMap<Element, { img: HTMLImageElement; selectedURL: string; selectedOwner: Element | null; browserRejectedAllSources: boolean }>();
        clone.querySelectorAll<HTMLPictureElement>('picture').forEach(picture => {
            const img = Array.from(picture.children).find((c): c is HTMLImageElement => c.tagName === 'IMG') ?? picture.querySelector('img');
            if (!img) return;
            const origImg = origins.get(img);
            const selectedURL = origImg instanceof HTMLImageElement ? (origImg.currentSrc || '').trim() : '';
            const { owner, browserRejectedAllSources } = resolvePictureSelectionOwner(picture, img, selectedURL);
            pictureSelectedMeta.set(picture, {
                img,
                selectedURL,
                selectedOwner: owner,
                browserRejectedAllSources,
            });
        });
        const pictureUsableSources = (pic: Element): HTMLSourceElement[] => {
            const meta = pictureSelectedMeta.get(pic);
            if (!meta || meta.browserRejectedAllSources) return [];
            return precedingPictureSources(pic, meta.img).filter(
                child => isUsablePictureSource(child, meta.selectedURL, meta.selectedOwner)
            );
        };

        clone.querySelectorAll<HTMLImageElement>('img').forEach(img => {
            const pic = img.closest('picture');
            const hasOwnCandidate = Boolean((img.getAttribute('src') || '').trim() || (img.getAttribute('srcset') || '').trim());
            const hasPictureSource = Boolean(pic && pictureUsableSources(pic).length > 0);
            if (hasOwnCandidate || hasPictureSource) {
                imgsWithOriginalCandidates.add(img);
            }
        });

        // WR-16: Standalone HTML enforces `img-src data: https: http:;` so any unembedded relative
        // or local image URL resolves to `file:` when opened from disk and is blocked by CSP.
        // Drop all local/relative candidates in synchronous export and direct callers to
        // `exportHTMLPackage()` whenever no CSP-allowed (`data:`/`https:`/`http:`) candidate remains.
        const isAllowedStandaloneImageURL = (rawUrl: string): boolean => {
            const trimmed = rawUrl.trim();
            if (!trimmed) return false;
            // Defer `blob:` URLs to the dedicated `hasBlobImages` check so callers receive the
            // specific transient-blob error message (W22-21).
            if (/^blob:/i.test(trimmed)) return true;
            return /^(?:data:|https?:)/i.test(trimmed) && !isLocalExportURL(trimmed);
        };

        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const currentCandidates = parseSrcset(rawSrcset);
            const kept: string[] = [];
            let droppedLocalCandidate = false;
            currentCandidates.forEach(({ url, descriptor }) => {
                if (isAllowedStandaloneImageURL(url)) {
                    kept.push(descriptor ? `${url} ${descriptor}` : url);
                } else {
                    droppedLocalCandidate = true;
                }
            });
            if (droppedLocalCandidate) {
                if (el.tagName === 'IMG') {
                    imgsWithDroppedLocal.add(el as HTMLImageElement);
                } else {
                    const pic = el.parentElement;
                    if (pic && pic.tagName === 'PICTURE') {
                        picturesWithDroppedLocal.add(pic);
                    }
                }
            }
            if (kept.length > 0) {
                el.setAttribute('srcset', kept.join(', '));
            } else {
                el.removeAttribute('srcset');
            }
        });
        clone.querySelectorAll<HTMLImageElement>('img').forEach(img => {
            const attr = img.getAttribute('src');
            if (!attr || attr.startsWith('data:')) return;
            if (!isAllowedStandaloneImageURL(attr)) {
                img.removeAttribute('src');
                imgsWithDroppedLocal.add(img);
            } else {
                img.setAttribute('src', img.src || attr);
            }
        });
        for (const img of imgsWithOriginalCandidates) {
            if (isAuthorHiddenClone(img)) continue;
            const pic = img.closest('picture');
            const hadLocalDrop = imgsWithDroppedLocal.has(img) || (pic !== null && picturesWithDroppedLocal.has(pic));
            if (!hadLocalDrop) continue;
            const hasRemainingSrc = Boolean((img.getAttribute('src') || '').trim());
            const hasRemainingSrcset = Boolean((img.getAttribute('srcset') || '').trim());
            const hasRemainingPictureSource = Boolean(pic && pictureUsableSources(pic).length > 0);
            if (!hasRemainingSrc && !hasRemainingSrcset && !hasRemainingPictureSource) {
                throw new Error('Cannot export local image with synchronous exportHTML(); use exportHTMLPackage() instead.');
            }
        }
        clone.querySelectorAll('svg image').forEach(svgImg => {
            const hasStandardHrefAttr = svgImg.hasAttribute('href');
            const rawHref = hasStandardHrefAttr
                ? (svgImg.getAttribute('href') ?? '').trim()
                : (svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ?? svgImg.getAttribute('xlink:href') ?? '').trim();
            if (hasStandardHrefAttr) {
                svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                svgImg.removeAttribute('xlink:href');
                if (!rawHref) {
                    svgImg.removeAttribute('href');
                    return;
                }
            }
            if (rawHref && !isAllowedStandaloneImageURL(rawHref)) {
                if (isAuthorHiddenClone(svgImg)) {
                    svgImg.removeAttribute('href');
                    svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                    svgImg.removeAttribute('xlink:href');
                    return;
                }
                // W35-03 & WR-16: Never emit CSP-blocked relative/local SVG `<image>` URLs or
                // silently strip an essential local source during synchronous `exportHTML()`.
                throw new Error('Cannot export local image with synchronous exportHTML(); use exportHTMLPackage() instead.');
            }
        });
    }

    // Protect a direct leading LF/CR text node immediately inside raw `<pre>` elements so HTML5
    // re-parsing of exported standalone HTML never strips the first blank line (W17-10).
    // Leaves `<pre><code>` untouched because its `firstChild` is a `CODE` element, not a text node.
    clone.querySelectorAll('pre').forEach(pre => {
        const first = pre.firstChild;
        if (first && first.nodeType === Node.TEXT_NODE && /^(?:\r?\n|\r)/.test(first.nodeValue || '')) {
            const wrapper = document.createElement('span');
            pre.insertBefore(wrapper, first);
            wrapper.appendChild(first);
        }
    });

    const hasBlobImages = collectBlobImageRefs(clone, slots).length > 0;
    return { clone, slots, hasBlobImages };
}

function buildCleanPreviewClone(
    previewDiv: HTMLElement | null,
    tokenizeLocalImages: boolean
): { innerHTML: string; slots: ExportImageSlot[]; hasBlobImages: boolean; frontMatterTruncatedError?: boolean } {
    const res = buildCleanPreviewCloneDom(previewDiv, tokenizeLocalImages);
    return {
        innerHTML: res.clone ? res.clone.innerHTML : (res.staticHTML ?? ''),
        slots: res.slots,
        hasBlobImages: res.hasBlobImages,
        frontMatterTruncatedError: res.frontMatterTruncatedError,
    };
}

interface DocumentExportMetadata {
    docLang: string;
    docDir: string | null;
    docTheme: string | null;
    docCodeTheme: string | null;
    lineNumbers: string | null;
    lineNumbersRelative: string | null;
    previewDir: string | null;
    previewClass: string;
}

function captureDocumentExportMetadata(previewDiv: HTMLElement | null): DocumentExportMetadata {
    return {
        docLang: document.documentElement.getAttribute('lang') || 'en',
        docDir: document.documentElement.getAttribute('dir'),
        docTheme: document.documentElement.getAttribute('data-theme'),
        docCodeTheme: document.documentElement.getAttribute('data-code-theme'),
        lineNumbers: document.documentElement.getAttribute('data-line-numbers'),
        lineNumbersRelative: document.documentElement.getAttribute('data-line-numbers-relative'),
        previewDir: previewDiv?.getAttribute('dir') ?? null,
        previewClass: previewDiv?.className || 'markdown-body',
    };
}

function assembleStandaloneHTML(cssText: string, meta: DocumentExportMetadata, innerHTML: string): string {
    const htmlAttrs = [
        `lang="${escapeHtml(meta.docLang)}"`,
        meta.docDir ? `dir="${escapeHtml(meta.docDir)}"` : '',
        meta.docTheme ? `data-theme="${escapeHtml(meta.docTheme)}"` : '',
        meta.docCodeTheme ? `data-code-theme="${escapeHtml(meta.docCodeTheme)}"` : '',
        meta.lineNumbers ? `data-line-numbers="${escapeHtml(meta.lineNumbers)}"` : '',
        meta.lineNumbersRelative ? `data-line-numbers-relative="${escapeHtml(meta.lineNumbersRelative)}"` : '',
    ].filter(Boolean).join(' ');

    const previewAttrs = [
        'id="markdown-preview"',
        `class="${escapeHtml(meta.previewClass)}"`,
        meta.previewDir ? `dir="${escapeHtml(meta.previewDir)}"` : '',
    ].filter(Boolean).join(' ');

    const staticCSP = "default-src 'none'; script-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; connect-src 'none'; style-src 'unsafe-inline'; font-src data:; img-src data: https: http:;";
    const docTitle = escapeHtml(rendererLabelsForLanguage(meta.docLang).exportedMarkdownTitle);

    return `<!DOCTYPE html>
<html ${htmlAttrs}>
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta name="referrer" content="no-referrer">
    <meta http-equiv="Content-Security-Policy" content="${staticCSP}">
    <title>${docTitle}</title>
    <style>
        /* Base document styles */
        body {
            margin: 0;
            padding: 20px;
            background-color: #ffffff;
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif, "Apple Color Emoji", "Segoe UI Emoji";
        }
        [data-theme="dark"] body {
            background-color: #0d1117;
            color: #c9d1d9;
        }
        @media (prefers-color-scheme: dark) {
            :root:not([data-theme="default"]):not([data-theme="light"]) body {
                background-color: #0d1117;
                color: #c9d1d9;
            }
        }
        .markdown-body {
            box-sizing: border-box;
            min-width: 200px;
            max-width: none;
            margin: 0 auto;
            padding: 45px;
        }
        @media (max-width: 767px) {
            .markdown-body {
                padding: 15px;
            }
        }

        /* Extracted application styles */
${cssText}

        /* Lock exported document theme variables independently of the viewing browser's OS color scheme */
        [data-theme="dark"] .markdown-body {
            color-scheme: dark;
            --fgColor-accent: #4493f8;
            --bgColor-attention-muted: #bb800926;
            --bgColor-default: #0d1117;
            --bgColor-muted: #151b23;
            --bgColor-neutral-muted: #656c7633;
            --borderColor-accent-emphasis: #1f6feb;
            --borderColor-attention-emphasis: #9e6a03;
            --borderColor-danger-emphasis: #da3633;
            --borderColor-default: #3d444d;
            --borderColor-done-emphasis: #8957e5;
            --borderColor-success-emphasis: #238636;
            --fgColor-attention: #d29922;
            --fgColor-danger: #f85149;
            --fgColor-default: #f0f6fc;
            --fgColor-done: #ab7df8;
            --fgColor-muted: #9198a1;
            --fgColor-success: #3fb950;
            --borderColor-muted: #3d444db3;
            --borderColor-neutral-muted: var(--borderColor-muted);
        }
        [data-theme="default"] .markdown-body {
            color-scheme: light;
            --fgColor-accent: #0969da;
            --bgColor-attention-muted: #fff8c5;
            --bgColor-default: #ffffff;
            --bgColor-muted: #f6f8fa;
            --bgColor-neutral-muted: #818b981f;
            --borderColor-accent-emphasis: #0969da;
            --borderColor-attention-emphasis: #9a6700;
            --borderColor-danger-emphasis: #cf222e;
            --borderColor-default: #d1d9e0;
            --borderColor-done-emphasis: #8250df;
            --borderColor-success-emphasis: #1a7f37;
            --fgColor-attention: #9a6700;
            --fgColor-danger: #d1242f;
            --fgColor-default: #1f2328;
            --fgColor-done: #8250df;
            --fgColor-muted: #59636e;
            --fgColor-success: #1a7f37;
            --borderColor-muted: #d1d9e0b3;
            --borderColor-neutral-muted: var(--borderColor-muted);
        }
    </style>
</head>
<body>
    <div ${previewAttrs}>
${innerHTML}
    </div>
</body>
</html>`;
}

export function exportDocumentHTML(): string {
    const rev = revisionProvider ? revisionProvider() : null;
    if (rev) {
        // Permit standalone idle-fixture DOM (generation 0, never rendered) while strictly rejecting
        // pending, failed, invalidated, or theme-unreconciled generations (W23-01).
        const isStandaloneIdle = rev.status === 'idle' && rev.generation === 0 && !rev.themePending;
        if (!isStandaloneIdle) {
            if (rev.status !== 'completed') {
                throw new Error('Cannot export HTML synchronously: render is not completed; await render readiness before exporting');
            }
            if (rev.themePending) {
                throw new Error('Cannot export HTML synchronously: theme refresh is pending; await render readiness before exporting');
            }
        }
    }
    closeDiagramFocus();
    const previewDiv = shellElementById('markdown-preview');
    const hasKaTeX = !!previewDiv?.querySelector('.katex');
    let cssText = collectStylesheetRules(hasKaTeX);
    if (hasKaTeX) {
        // Embed preloaded KaTeX font bytes synchronously, or fail explicitly rather than
        // writing CSP-blocked external font URLs into standalone HTML (W22-20).
        const sub = substituteCachedWebFonts(cssText);
        if (sub.unresolvedBundledFonts.length > 0) {
            throw new Error('Cannot export HTML synchronously: bundled web fonts are not embedded; use exportHTMLPackage()');
        }
        cssText = sub.css;
    }
    const meta = captureDocumentExportMetadata(previewDiv);
    const { innerHTML, hasBlobImages, frontMatterTruncatedError } = buildCleanPreviewClone(previewDiv, false);
    if (frontMatterTruncatedError) {
        throw new FrontMatterTruncatedExportError('Cannot export HTML: YAML front matter exceeds export size limit');
    }
    if (hasBlobImages) {
        // Transient blob: URLs cannot load in a standalone HTML file (W22-21).
        throw new Error('Cannot export HTML synchronously: transient blob images require exportHTMLPackage()');
    }
    return assembleStandaloneHTML(cssText, meta, innerHTML);
}

/**
 * Structured async HTML export for the Host App: captures an immutable DOM/style/theme
 * snapshot before awaiting bundled KaTeX WOFF2 fonts and blob image materialization,
 * rejects concurrent render/theme changes across awaits, and replaces ONLY local image
 * `src`/`srcset`/`href` attributes with per-export nonce tokens so Swift never runs regexes
 * over prose, code, or links (W22-21).
 */
export async function exportDocumentHTMLPackage(): Promise<ExportHTMLPackage> {
    const previewDiv = shellElementById('markdown-preview');
    if (!previewDiv || !previewDiv.isConnected) {
        return { html: '', slots: [], status: 'failed', error: 'preview-root-missing' };
    }
    const startRev = revisionProvider ? revisionProvider() : null;
    if (startRev && startRev.status !== 'completed') {
        return { html: '', slots: [], status: 'failed', error: 'render-not-completed' };
    }
    if (startRev && startRev.themePending) {
        return { html: '', slots: [], status: 'failed', error: 'theme-refresh-pending' };
    }
    closeDiagramFocus();

    // Capture immutable markup, slots, metadata, and stylesheet rules BEFORE any await.
    const hasKaTeX = !!previewDiv.querySelector('.katex');
    let cssText = collectStylesheetRules(hasKaTeX);
    const meta = captureDocumentExportMetadata(previewDiv);
    const built = buildCleanPreviewCloneDom(previewDiv, true);
    if (built.frontMatterTruncatedError) {
        return { html: '', slots: [], status: 'failed', error: 'frontmatter-truncated' };
    }
    const { slots } = built;
    const blobRefs = collectBlobImageRefs(built.clone, slots);

    if (blobRefs.length > 0) {
        const blobResult = await materializeBlobImageRefs(blobRefs);
        if (!blobResult.ok) {
            return { html: '', slots: [], status: 'failed', error: blobResult.error || 'blob-image-unavailable' };
        }
        const midRev = revisionProvider ? revisionProvider() : null;
        if (startRev && midRev && (
            midRev.generation !== startRev.generation ||
            midRev.themeRevision !== startRev.themeRevision ||
            midRev.themePending === true ||
            midRev.status !== 'completed'
        )) {
            return { html: '', slots: [], status: 'failed', error: 'render-changed' };
        }
    }

    if (collectBlobImageRefs(built.clone, slots).length > 0) {
        return { html: '', slots: [], status: 'failed', error: 'blob-image-unavailable' };
    }
    const innerHTML = built.clone ? built.clone.innerHTML : (built.staticHTML ?? '');

    if (hasKaTeX) {
        const fontResult = await inlineBundledWebFonts(cssText);
        if (!fontResult.ok) {
            return { html: '', slots: [], status: 'failed', error: fontResult.error || 'font-load-failed' };
        }
        cssText = fontResult.css;
        const endRev = revisionProvider ? revisionProvider() : null;
        if (startRev && endRev && (
            endRev.generation !== startRev.generation ||
            endRev.themeRevision !== startRev.themeRevision ||
            endRev.themePending === true ||
            endRev.status !== 'completed'
        )) {
            return { html: '', slots: [], status: 'failed', error: 'render-changed' };
        }
    }

    return {
        html: assembleStandaloneHTML(cssText, meta, innerHTML),
        slots,
        status: 'ok',
    };
}
