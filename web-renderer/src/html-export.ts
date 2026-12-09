import { closeDiagramFocus } from './diagram-focus';
import { escapeHtml } from './frontmatter';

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
    return chunks.join('\n');
}

export function exportDocumentHTML(): string {
    closeDiagramFocus();
    // SVG mathematics contains its glyph definitions. Unused application font
    // faces otherwise leave broken app-relative requests in standalone HTML.
    const cssText = collectStylesheetRules(!!document.querySelector('#markdown-preview .katex'));

    const previewDiv = document.getElementById('markdown-preview');
    const clone = previewDiv ? (previewDiv.cloneNode(true) as HTMLElement) : document.createElement('div');

    clone.querySelectorAll('.selection-copy-tools, .block-copy-tools, .mermaid-tools, .diagram-tools').forEach(control => control.remove());
    clone.querySelectorAll('.block-copy-host').forEach(host => host.replaceWith(...Array.from(host.childNodes)));
    clone.querySelectorAll('.error-feedback-controls').forEach(control => control.remove());
    clone.querySelectorAll('.error-feedback-region').forEach(region => region.replaceWith(...Array.from(region.childNodes)));
    clone.querySelectorAll('.search-highlight').forEach(mark => mark.replaceWith(document.createTextNode(mark.textContent || '')));
    clone.querySelectorAll('.math-search-highlight, .search-highlight-active').forEach(node => node.classList.remove('math-search-highlight', 'search-highlight-active'));
    clone.querySelectorAll<HTMLElement>('.blockquote-placeholder').forEach(placeholder => {
        const quote = placeholder.nextElementSibling as HTMLElement | null;
        if (quote?.matches('blockquote, .markdown-alert')) quote.style.display = '';
        placeholder.remove();
    });

    // Force all relative image srcs to absolute file:// or local-md:// URIs so Swift can inline them.
    clone.querySelectorAll('img').forEach(img => {
        if (img.src && !img.src.startsWith('data:')) {
            img.setAttribute('src', img.src);
        }
    });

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

    return `<!DOCTYPE html>
<html ${htmlAttrs}>
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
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
${clone.innerHTML}
    </div>
</body>
</html>`;
}
