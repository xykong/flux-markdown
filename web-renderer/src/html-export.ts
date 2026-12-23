import { closeDiagramFocus } from './diagram-focus';
import { shellElementById } from './reading-controls';
import { buildCleanStaticSourceHTML, restoreDiffStyledElement } from './diff-animator';
import { originalDisplayForCollapsedQuote } from './blockquote-collapse';
import { escapeHtml } from './frontmatter';
import { findElementByAnchorInRoot } from './anchor-navigation';
import { parseSrcset, preservedSVGFragment, relativeImageSource, splitLocalImageSuffix } from './image-source';
import { cloneWithOriginMap, isRendererOwned } from './renderer-owned';
import { renderTSVTable } from './tsv';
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

let activeSourceSnapshot: ActiveSourceSnapshot | null = null;
let revisionProvider: (() => ExportRevisionState) | null = null;

export function setActiveSourceSnapshot(snapshot: ActiveSourceSnapshot | null): void {
    activeSourceSnapshot = snapshot;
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
export function buildTSVSourceFragment(previewDiv: HTMLElement | null, snapshot: ActiveSourceSnapshot): DocumentFragment {
    const fragment = document.createDocumentFragment();
    const synthesized = renderTSVTable(snapshot.text, snapshot.isTruncated);
    const synthesizedNotice = synthesized.element.querySelector('.tsv-truncated, .tsv-empty');
    if (synthesizedNotice) {
        fragment.appendChild(synthesizedNotice);
    } else {
        const existingNotice = previewDiv?.querySelector('.tsv-truncated, .tsv-empty');
        if (existingNotice) {
            const cleanNotice = document.createElement(existingNotice.tagName.toLowerCase());
            cleanNotice.className = existingNotice.className;
            cleanNotice.textContent = existingNotice.textContent || '';
            fragment.appendChild(cleanNotice);
        }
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
    timeoutMs = 8000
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

        const remaining = deadline - Date.now();
        if (remaining <= 0) {
            return { css: cssText, ok: false, error: 'font-load-timeout' };
        }
        const controller = typeof AbortController === 'function' ? new AbortController() : null;
        let timer: ReturnType<typeof setTimeout> | undefined;
        try {
            const response = await Promise.race([
                fetch(resolved.href, controller ? { signal: controller.signal } : undefined),
                new Promise<never>((_, reject) => {
                    timer = setTimeout(() => {
                        controller?.abort();
                        reject(new Error('font-load-timeout'));
                    }, remaining);
                }),
            ]);
            if (!response.ok) {
                return { css: cssText, ok: false, error: 'font-load-failed' };
            }
            const buffer = await response.arrayBuffer();
            if (buffer.byteLength === 0 || buffer.byteLength > maxFontBytes) {
                return { css: cssText, ok: false, error: 'font-size-invalid' };
            }
            if (totalFontBytes + buffer.byteLength > maxTotalFontBytes) {
                return { css: cssText, ok: false, error: 'font-budget-exceeded' };
            }
            totalFontBytes += buffer.byteLength;
            replacements.set(rawUrl, `data:font/woff2;base64,${uint8ToBase64(new Uint8Array(buffer))}`);
        } catch (err) {
            const msg = err instanceof Error && err.message === 'font-load-timeout' ? 'font-load-timeout' : 'font-load-failed';
            return { css: cssText, ok: false, error: msg };
        } finally {
            if (timer !== undefined) clearTimeout(timer);
        }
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

function buildCleanPreviewClone(
    previewDiv: HTMLElement | null,
    tokenizeLocalImages: boolean
): { innerHTML: string; slots: ExportImageSlot[] } {
    const slots: ExportImageSlot[] = [];
    if (!previewDiv) return { innerHTML: '', slots };

    const isSourceMode = previewDiv.classList.contains('source-mode');

    // Clean static source export with zero deleted diff lines or transient marks.
    if (isSourceMode && activeSourceSnapshot) {
        if (activeSourceSnapshot.format === 'tsv') {
            const container = document.createElement('div');
            container.appendChild(buildTSVSourceFragment(previewDiv, activeSourceSnapshot));
            return { innerHTML: container.innerHTML, slots };
        }
        return {
            innerHTML: buildCleanStaticSourceHTML(
                activeSourceSnapshot.text,
                activeSourceSnapshot.theme,
                activeSourceSnapshot.sourceLineStart ?? 0,
                activeSourceSnapshot.sourceLineStartUnknown === true
            ),
            slots,
        };
    }

    const { clone, origins } = cloneWithOriginMap(previewDiv);

    const hasOwned = (el: Element, category: Parameters<typeof isRendererOwned>[1]): boolean => {
        const orig = origins.get(el);
        return !!orig && isRendererOwned(orig, category);
    };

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
    // collapsed blockquote or closed <details> never exports with a degenerate 1px width (W17).
    clone.querySelectorAll<SVGSVGElement>('.mermaid svg').forEach(svg => {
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

    // Rewrite internal `#fragment` links using the same root-scoped anchor resolver as live navigation:
    // preserve exact surviving IDs, remap DOMPurify/shell-prefixed `data-heading-slug` targets (W03),
    // and rewrite unambiguous fuzzy spelling variants (e.g. `#Quick-Start` / `#quick_start` -> `#quick-start`) (W8-16).
    const survivingIds = new Set<string>();
    const slugToId = new Map<string, string>();
    clone.querySelectorAll<HTMLElement>('[id]').forEach(el => {
        const id = el.getAttribute('id');
        if (id) survivingIds.add(id);
        const slug = el.getAttribute('data-heading-slug');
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
        const slugMapped = slugToId.get(decoded) ?? slugToId.get(rawFrag);
        if (slugMapped) {
            setAnchorHref(`#${slugMapped}`);
            return;
        }
        if (survivingIds.has(decoded) || survivingIds.has(rawFrag)) {
            if (standardHref === null) setAnchorHref(rawHref);
            return;
        }
        const resolved = findElementByAnchorInRoot(decoded, clone, { unambiguousOnly: true });
        const canonicalId = resolved?.getAttribute('id');
        if (canonicalId) {
            setAnchorHref(`#${canonicalId}`);
        } else if (standardHref === null) {
            setAnchorHref(rawHref);
        }
    });

    // Preserve safe relative originals before stripping internal preview metadata attributes.
    const relativeOriginals = new WeakMap<Element, string>();
    clone.querySelectorAll('[data-original-image-source]').forEach(el => {
        const origAttr = el.getAttribute('data-original-image-source');
        const rel = relativeImageSource(origAttr);
        if (rel) relativeOriginals.set(el, rel);
    });

    // Strip internal preview metadata and any raw diagram source attributes so machine paths
    // or unpublished Vega data / Mermaid comments never leak into exported HTML.
    clone.querySelectorAll('[data-original-image-source], [data-choose-image-folder], [data-vega-source], [data-mermaid-source], [data-typst-source], [data-typst-lang], [data-flux-collapsed], [data-footnote-label], [data-footnote-inline]').forEach(el => {
        el.removeAttribute('data-original-image-source');
        el.removeAttribute('data-choose-image-folder');
        el.removeAttribute('data-vega-source');
        el.removeAttribute('data-mermaid-source');
        el.removeAttribute('data-typst-source');
        el.removeAttribute('data-typst-lang');
        el.removeAttribute('data-flux-collapsed');
        el.removeAttribute('data-footnote-label');
        el.removeAttribute('data-footnote-inline');
    });

    if (tokenizeLocalImages) {
        // Generate an unpredictable per-export token prefix verified absent from serialized document content.
        const tokenPrefix = generateUniqueExportNonce(clone.innerHTML);
        let slotIndex = 0;
        let pictureGroupIndex = 0;
        const nextToken = () => `${tokenPrefix}${slotIndex++}__`;

        const matchesSelectedURL = (candidateURL: string, selectedURL: string): boolean => {
            if (!selectedURL) return false;
            if (candidateURL === selectedURL) return true;
            try {
                return new URL(candidateURL, window.location.href).href === selectedURL;
            } catch {
                return false;
            }
        };

        const SUPPORTED_PICTURE_SOURCE_TYPES = new Set([
            'image/png', 'image/jpeg', 'image/jpg', 'image/gif', 'image/webp',
            'image/svg+xml', 'image/avif', 'image/apng', 'image/bmp',
            'image/x-icon', 'image/vnd.microsoft.icon',
        ]);

        const isUsablePictureSource = (source: HTMLSourceElement, selectedURL: string): boolean => {
            const ss = (source.getAttribute('srcset') || '').trim();
            if (!ss) return false;
            const parsed = parseSrcset(ss);
            if (parsed.length === 0) return false;
            if (selectedURL && parsed.some(c => matchesSelectedURL(c.url, selectedURL))) {
                return true;
            }
            const rawType = (source.getAttribute('type') || '').trim().split(';')[0].trim().toLowerCase();
            if (rawType && !SUPPORTED_PICTURE_SOURCE_TYPES.has(rawType)) {
                return false;
            }
            const rawMedia = (source.getAttribute('media') || '').trim();
            if (rawMedia) {
                if (typeof window.matchMedia !== 'function') return false;
                try {
                    if (!window.matchMedia(rawMedia).matches) return false;
                } catch {
                    return false;
                }
            }
            return true;
        };

        // Model responsive `<picture>` AND standalone `<img srcset="...">` alternatives as one group
        // carrying the live image's selected `currentSrc` so an unavailable unused fallback never
        // blocks a loaded responsive image AND a responsive image whose only usable local candidate
        // disappears fails export cleanly even when an inactive `<source media="...">` exists (W14-05, W16-02, W19-03).
        const responsiveGroupByEl = new WeakMap<Element, { id: string; selectedURL: string; hasNonLocalFallback: boolean; usableSources?: WeakSet<HTMLSourceElement> }>();
        clone.querySelectorAll<HTMLPictureElement>('picture').forEach(picture => {
            const img = Array.from(picture.children).find((c): c is HTMLImageElement => c.tagName === 'IMG') ?? picture.querySelector('img');
            if (!img) return;
            const origImg = origins.get(img);
            const selectedURL = origImg instanceof HTMLImageElement ? (origImg.currentSrc || '').trim() : '';
            const sourceChildren = Array.from(picture.children).filter((c): c is HTMLSourceElement => c.tagName === 'SOURCE');
            const selectedMatchesAnySource = !!selectedURL && sourceChildren.some(child => {
                const ss = (child.getAttribute('srcset') || '').trim();
                return !!ss && parseSrcset(ss).some(c => matchesSelectedURL(c.url, selectedURL));
            });
            const imgAttrSrc = (img.getAttribute('src') || '').trim();
            const imgAttrSrcset = (img.getAttribute('srcset') || '').trim();
            const selectedMatchesImg = !!selectedURL && (
                (!!imgAttrSrc && matchesSelectedURL(imgAttrSrc, selectedURL)) ||
                (!!imgAttrSrcset && parseSrcset(imgAttrSrcset).some(c => matchesSelectedURL(c.url, selectedURL)))
            );
            const browserRejectedAllSources = selectedMatchesImg && !selectedMatchesAnySource;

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
            for (const child of sourceChildren) {
                if (browserRejectedAllSources) continue;
                if (!isUsablePictureSource(child, selectedURL)) continue;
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
                hasNonLocalFallback,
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
            });
        });

        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const picture = el.closest('picture');
            const group = (picture ? responsiveGroupByEl.get(picture) : undefined) ?? responsiveGroupByEl.get(el);
            const parsed = parseSrcset(rawSrcset);
            const candidates: ExportImageCandidate[] = parsed.map(({ url, descriptor }) => {
                const { path, suffix } = splitLocalImageSuffix(url);
                const fragment = preservedSVGFragment(path, suffix) || undefined;
                const selected = group ? (matchesSelectedURL(url, group.selectedURL) || undefined) : undefined;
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
                const isInactiveSource = el.tagName === 'SOURCE' && group.usableSources !== undefined && !group.usableSources.has(el as HTMLSourceElement);
                slots.push({
                    token,
                    attribute: 'srcset',
                    required: false,
                    groupId: (group.hasNonLocalFallback || isInactiveSource) ? undefined : group.id,
                    candidates,
                });
            } else {
                const isRequired = el.tagName === 'IMG' && !el.getAttribute('src');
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
                    const selected = matchesSelectedURL(resolved, group.selectedURL) || undefined;
                    slots.push({
                        token,
                        attribute: 'src',
                        required: false,
                        groupId: group.hasNonLocalFallback ? undefined : group.id,
                        candidates: [{ url: resolved, isLocal: true, fragment, selected }],
                    });
                } else {
                    slots.push({
                        token,
                        attribute: 'src',
                        required: true,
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
                    required: true,
                    candidates: [{ url: rawHref, isLocal: true, fragment }],
                });
                if (hasStandardHrefAttr) svgImg.setAttribute('href', token);
                else svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', token);
            }
        });
    } else {
        // Standalone synchronous JS export without native inliner: never leak local-md:// or file:// machine paths.
        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const kept = parseSrcset(rawSrcset)
                .filter(({ url }) => !isLocalExportURL(url))
                .map(({ url, descriptor }) => (descriptor ? `${url} ${descriptor}` : url));
            if (kept.length > 0) el.setAttribute('srcset', kept.join(', '));
            else el.removeAttribute('srcset');
        });
        clone.querySelectorAll<HTMLImageElement>('img').forEach(img => {
            const attr = img.getAttribute('src');
            if (!attr || attr.startsWith('data:')) return;
            if (isLocalExportURL(attr)) {
                const rel = relativeOriginals.get(img);
                if (rel) img.setAttribute('src', rel);
                else img.removeAttribute('src');
            } else {
                img.setAttribute('src', img.src || attr);
            }
        });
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
            if (rawHref && isLocalExportURL(rawHref)) {
                const rel = relativeOriginals.get(svgImg);
                if (hasStandardHrefAttr) {
                    if (rel) svgImg.setAttribute('href', rel);
                    else svgImg.removeAttribute('href');
                } else {
                    if (rel) svgImg.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', rel);
                    else {
                        svgImg.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
                        svgImg.removeAttribute('xlink:href');
                    }
                }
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

    return { innerHTML: clone.innerHTML, slots };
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

    return `<!DOCTYPE html>
<html ${htmlAttrs}>
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta name="referrer" content="no-referrer">
    <meta http-equiv="Content-Security-Policy" content="${staticCSP}">
    <title>Exported Markdown</title>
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
            :root:not([data-theme="default"]) body {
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
    closeDiagramFocus();
    const previewDiv = shellElementById('markdown-preview');
    const hasKaTeX = !!previewDiv?.querySelector('.katex');
    const cssText = collectStylesheetRules(hasKaTeX);
    const meta = captureDocumentExportMetadata(previewDiv);
    const { innerHTML } = buildCleanPreviewClone(previewDiv, false);
    return assembleStandaloneHTML(cssText, meta, innerHTML);
}

/**
 * Structured async HTML export for the Host App: captures an immutable DOM/style/theme
 * snapshot before awaiting bundled KaTeX WOFF2 fonts, rejects concurrent render/theme
 * changes across awaits, and replaces ONLY local image `src`/`srcset`/`href` attributes
 * with per-export nonce tokens so Swift never runs regexes over prose, code, or links.
 */
export async function exportDocumentHTMLPackage(): Promise<ExportHTMLPackage> {
    closeDiagramFocus();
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

    // Capture immutable markup, slots, metadata, and stylesheet rules BEFORE any await.
    const hasKaTeX = !!previewDiv.querySelector('.katex');
    let cssText = collectStylesheetRules(hasKaTeX);
    const meta = captureDocumentExportMetadata(previewDiv);
    const { innerHTML, slots } = buildCleanPreviewClone(previewDiv, true);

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
