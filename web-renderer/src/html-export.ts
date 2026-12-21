import { closeDiagramFocus } from './diagram-focus';
import { buildCleanStaticSourceHTML } from './diff-animator';
import { escapeHtml } from './frontmatter';
import { parseSrcset, preservedSVGFragment, splitLocalImageSuffix } from './image-source';
import { cloneWithOriginMap, isRendererOwned } from './renderer-owned';
import type { ExportHTMLPackage, ExportImageCandidate, ExportImageSlot } from './render-types';

export interface ActiveSourceSnapshot {
    text: string;
    theme: string;
    format: 'markdown' | 'tsv';
    isTruncated: boolean;
}

let activeSourceSnapshot: ActiveSourceSnapshot | null = null;

export function setActiveSourceSnapshot(snapshot: ActiveSourceSnapshot | null): void {
    activeSourceSnapshot = snapshot;
}

function escapeStyleContent(css: string): string {
    return css.replace(/<\/style/gi, '<\\/style');
}

export function collectStylesheetRules(includeWebFonts = true): string {
    const seen = new Set<string>();
    const chunks: string[] = [];
    for (const sheet of Array.from(document.styleSheets)) {
        try {
            if (!sheet.cssRules) continue;
            for (const rule of Array.from(sheet.cssRules)) {
                if (!includeWebFonts && rule.type === CSSRule.FONT_FACE_RULE) continue;
                const text = rule.cssText;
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
 */
async function inlineBundledWebFonts(cssText: string): Promise<string> {
    if (typeof fetch !== 'function') return cssText;
    const urlPattern = /url\((["']?)([^)"']+\.woff2(?:\?[^)"']*)?)\1\)/gi;
    const matches = Array.from(cssText.matchAll(urlPattern));
    if (!matches.length) return cssText;

    const replacements = new Map<string, string>();
    const maxFontBytes = 2 * 1024 * 1024;
    let totalFontBytes = 0;
    const maxTotalFontBytes = 8 * 1024 * 1024;

    for (const match of matches) {
        const rawUrl = match[2];
        if (!rawUrl || rawUrl.startsWith('data:') || replacements.has(rawUrl)) continue;
        try {
            const resolved = new URL(rawUrl, window.location.href);
            // Only inline same-origin bundled renderer fonts (never arbitrary remote URLs).
            if (resolved.origin !== window.location.origin && resolved.protocol !== 'flux-renderer:') continue;
            const response = await fetch(resolved.href);
            if (!response.ok) continue;
            const buffer = await response.arrayBuffer();
            if (buffer.byteLength === 0 || buffer.byteLength > maxFontBytes) continue;
            if (totalFontBytes + buffer.byteLength > maxTotalFontBytes) continue;
            totalFontBytes += buffer.byteLength;
            replacements.set(rawUrl, `data:font/woff2;base64,${uint8ToBase64(new Uint8Array(buffer))}`);
        } catch {
            // Skip unavailable font face rather than crashing export.
        }
    }

    if (!replacements.size) return cssText;
    return cssText.replace(urlPattern, (full, _quote, rawUrl: string) => {
        const inlined = replacements.get(rawUrl);
        return inlined ? `url("${inlined}")` : full;
    });
}

function isLocalExportURL(url: string): boolean {
    return /^(?:local-md|file):/i.test(url);
}

function buildCleanPreviewClone(
    previewDiv: HTMLElement | null,
    tokenizeLocalImages: boolean
): { innerHTML: string; slots: ExportImageSlot[] } {
    const slots: ExportImageSlot[] = [];
    if (!previewDiv) return { innerHTML: '', slots };

    // Clean static source export with zero deleted diff lines or transient marks.
    if (previewDiv.classList.contains('source-mode') && activeSourceSnapshot) {
        if (activeSourceSnapshot.format === 'tsv') {
            const container = document.createElement('div');
            const notice = previewDiv.querySelector('.tsv-truncated, .tsv-empty');
            if (notice) container.appendChild(notice.cloneNode(true));
            const pre = document.createElement('pre');
            pre.textContent = activeSourceSnapshot.text;
            container.appendChild(pre);
            return { innerHTML: container.innerHTML, slots };
        }
        return {
            innerHTML: buildCleanStaticSourceHTML(activeSourceSnapshot.text, activeSourceSnapshot.theme),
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
            const quote = el.nextElementSibling as HTMLElement | null;
            if (quote?.matches('blockquote, .markdown-alert')) quote.style.display = '';
            el.remove();
            continue;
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
        if (hasOwned(el, 'search-active')) {
            el.classList.remove('search-highlight-active');
        }
    }

    // Also strip any residual source-diff removal nodes if source-mode had no snapshot.
    clone.querySelectorAll('.source-diff-line.diff-exiting, .source-diff-line-num.diff-exiting, .diff-char-removed, .diff-gutter-badge').forEach(el => el.remove());

    // Strip internal preview metadata attributes so machine paths never leak into exported HTML.
    clone.querySelectorAll('[data-original-image-source], [data-choose-image-folder]').forEach(el => {
        el.removeAttribute('data-original-image-source');
        el.removeAttribute('data-choose-image-folder');
    });

    if (tokenizeLocalImages) {
        let slotIndex = 0;
        const nextToken = () => `__FLUX_EXPORT_IMG_SLOT_${slotIndex++}__`;

        clone.querySelectorAll<HTMLSourceElement | HTMLImageElement>('source[srcset], img[srcset]').forEach(el => {
            const rawSrcset = el.getAttribute('srcset');
            if (!rawSrcset) return;
            const parsed = parseSrcset(rawSrcset);
            const candidates: ExportImageCandidate[] = parsed.map(({ url, descriptor }) => {
                const { path, suffix } = splitLocalImageSuffix(url);
                const fragment = preservedSVGFragment(path, suffix) || undefined;
                return {
                    url,
                    descriptor: descriptor || undefined,
                    isLocal: isLocalExportURL(url),
                    fragment,
                };
            });
            if (!candidates.some(c => c.isLocal)) return;
            const token = nextToken();
            const isRequired = el.tagName === 'IMG' && !el.getAttribute('src');
            slots.push({ token, attribute: 'srcset', required: isRequired, candidates });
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
                slots.push({
                    token,
                    attribute: 'src',
                    required: true,
                    candidates: [{ url: resolved, isLocal: true, fragment }],
                });
                img.setAttribute('src', token);
            } else {
                img.setAttribute('src', resolved);
            }
        });
    } else {
        // Standalone JS export without native inliner: preserve non-local URLs and
        // never leak local-md:// or file:// machine paths into standalone output.
        clone.querySelectorAll<HTMLImageElement>('img').forEach(img => {
            const attr = img.getAttribute('src');
            if (attr && !attr.startsWith('data:') && !isLocalExportURL(attr)) {
                img.setAttribute('src', img.src || attr);
            }
        });
    }

    return { innerHTML: clone.innerHTML, slots };
}

function assembleStandaloneHTML(cssText: string, previewDiv: HTMLElement | null, innerHTML: string): string {
    const docLang = document.documentElement.getAttribute('lang') || 'en';
    const docDir = document.documentElement.getAttribute('dir');
    const docTheme = document.documentElement.getAttribute('data-theme');
    const previewDir = previewDiv?.getAttribute('dir');
    const previewClass = previewDiv?.className || 'markdown-body';

    const htmlAttrs = [
        `lang="${escapeHtml(docLang)}"`,
        docDir ? `dir="${escapeHtml(docDir)}"` : '',
        docTheme ? `data-theme="${escapeHtml(docTheme)}"` : '',
    ].filter(Boolean).join(' ');

    const previewAttrs = [
        'id="markdown-preview"',
        `class="${escapeHtml(previewClass)}"`,
        previewDir ? `dir="${escapeHtml(previewDir)}"` : '',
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
    const hasKaTeX = !!document.querySelector('#markdown-preview .katex');
    const cssText = collectStylesheetRules(hasKaTeX);
    const previewDiv = document.getElementById('markdown-preview');
    const { innerHTML } = buildCleanPreviewClone(previewDiv, false);
    return assembleStandaloneHTML(cssText, previewDiv, innerHTML);
}

/**
 * Structured async HTML export for the Host App: inlines bundled KaTeX WOFF2 fonts
 * when Mermaid math is present and replaces ONLY local image `src`/`srcset` attributes
 * with explicit slot tokens so Swift never runs regexes over prose, code, or links.
 */
export async function exportDocumentHTMLPackage(): Promise<ExportHTMLPackage> {
    closeDiagramFocus();
    const previewDiv = document.getElementById('markdown-preview');
    if (!previewDiv || !previewDiv.isConnected) {
        return { html: '', slots: [], status: 'failed', error: 'preview-root-missing' };
    }
    const hasKaTeX = !!previewDiv.querySelector('.katex');
    let cssText = collectStylesheetRules(hasKaTeX);
    if (hasKaTeX) {
        cssText = await inlineBundledWebFonts(cssText);
    }
    const { innerHTML, slots } = buildCleanPreviewClone(previewDiv, true);
    return {
        html: assembleStandaloneHTML(cssText, previewDiv, innerHTML),
        slots,
        status: 'ok',
    };
}
