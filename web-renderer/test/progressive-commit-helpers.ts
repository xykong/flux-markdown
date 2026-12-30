export const progressiveOptions = {
    context: 'quicklook' as const,
    followFile: true,
    showCopyButtons: true,
};

export const previewRoot = () => document.getElementById('markdown-preview')!;

export const cleanPreviewHtml = () => {
    window.clearDiffMarks?.();
    return previewRoot().innerHTML
        .replace(/mermaid-\d+-\d+/g, 'mermaid-id')
        .replace(/ class=""/g, '')
        .replace(/ style="(animation-delay: \d+ms;)?"/g, '');
};

/** About 600 KB of transcript-shaped text: headings, prose, code, tables, quotes. */
export function buildProgressiveStream(turns = 400): string {
    let text = '# Session\n\n';
    for (let i = 0; i < turns; i++) {
        text += `## Turn ${i}\n\n> prompt ${i}\n\nReply ${i} ` + 'words '.repeat(120) +
            `\n\n\`\`\`text\nlog ${i}\n${'output '.repeat(60)}\n\`\`\`\n\n| a | b |\n|---|---|\n| ${i} | x |\n\n`;
    }
    return text + 'FINAL-MARKER\n';
}

/** Element children of the preview at the first DOM commit of the next render. */
export function waitForFirstCommit(): Promise<string[]> {
    return new Promise(resolve => {
        const observer = new MutationObserver(() => {
            if (!previewRoot().querySelector('[data-source-line]')) return;
            observer.disconnect();
            resolve(Array.from(previewRoot().children).map(child => child.textContent || ''));
        });
        observer.observe(previewRoot(), { childList: true });
    });
}

export function resetProgressiveDom(): void {
    window.setQuickLookFollow(false);
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="toc-container"></div><div id="search-container"></div>';
    window.scrollTo = jest.fn();
}
