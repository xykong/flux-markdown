jest.mock('mermaid', () => ({ __esModule: true, default: { initialize: jest.fn(), render: jest.fn(async (id: string) => ({ svg: `<svg data-id="${id}"></svg>` })) } }));
import '../src/index';
import {
    buildProgressiveStream as stream,
    cleanPreviewHtml as clean,
    previewRoot as root,
    progressiveOptions as options,
    resetProgressiveDom,
} from './progressive-commit-helpers';

jest.setTimeout(30_000);

beforeEach(resetProgressiveDom);

test('the contents column appears with the first slice even when that slice has no headings', async () => {
    const text = '# Start\n\n' + Array.from({ length: 400 }, (_, i) => `## Turn ${i}\n\ntext\n\n`).join('') + 'tail '.repeat(10_000) + '\n\nFINAL-MARKER\n';
    await window.renderMarkdown('start', options);
    window.setQuickLookFollow(true);
    let linksAtFirstCommit = -1;
    const observer = new MutationObserver(() => {
        if (linksAtFirstCommit >= 0 || !root().textContent?.includes('FINAL-MARKER')) return;
        linksAtFirstCommit = document.querySelectorAll('#toc-container .toc-link').length;
    });
    observer.observe(root(), { childList: true });
    await window.renderMarkdown(text, options);
    observer.disconnect();
    expect(linksAtFirstCommit).toBeGreaterThan(0);
});

test('whole-fragment DOM slicing with Mermaid fences gives the same page as one commit', async () => {
    let text = '---\ntitle: Log\n---\n\n# Session\n\n';
    for (let i = 0; i < 300; i++) {
        text += `## Turn\n\nReply ${i} ${'words '.repeat(80)}\n\n- item a\n\n- item b\n\n  continued\n\n1. one\n\n2. two\n\n` +
            `\`\`\`text\nlog ${i}\n\nWord after blank inside code\n\`\`\`\n\n| a | b |\n|---|---|\n| ${i} | x |\n\nTerm ${i}\n: definition\n\n> quote ${i}\nlazy line\n\n` +
            (i % 50 === 0 ? '```mermaid\ngraph TD; A-->B\n```\n\n' : '');
    }
    await window.renderMarkdown(text, {...options, progressive: false});
    const single = clean();
    await window.renderMarkdown(text, {...options, documentGeneration: 'segmented'});
    expect(clean()).toBe(single);
});

test.each(['app', 'quicklook', 'finder'] as const)('multiline reference definitions work throughout a large %s preview', async context => {
    const text = '[multi line]\n\n' + 'Padding '.repeat(9000) + '\n\n# Later\n\n[multi\nline]: https://example.com\n';
    await window.renderMarkdown(text, {context});
    expect(root().querySelector('a')?.getAttribute('href')).toBe('https://example.com');
});

test('raw HTML enclosing Markdown blocks keeps the same tree as a single commit', async () => {
    const text = '<section>\n\n' + stream() + '\n</section>\n';
    await window.renderMarkdown(text, {...options, progressive: false});
    const expected = clean();
    await window.renderMarkdown(text, options);
    expect(root().querySelector('section')?.textContent).toContain('FINAL-MARKER');
    expect(clean()).toBe(expected);
});
