import fs from 'fs';
import path from 'path';
import '../src/index';

describe('GitHub Alerts / Callouts (real markdown-it-github-alerts plugin)', () => {
    beforeEach(() => {
        document.body.innerHTML = `
            <div id="markdown-preview"></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
        `;
    });

    test.each([
        ['NOTE', 'note', 'Note'],
        ['TIP', 'tip', 'Tip'],
        ['IMPORTANT', 'important', 'Important'],
        ['WARNING', 'warning', 'Warning'],
        ['CAUTION', 'caution', 'Caution'],
    ])('renders > [!%s] with real markdown-alert-%s class, title, icon, and stripped marker', async (type, expectedType, expectedTitle) => {
        const markdown = `> [!${type}]\n> This is a ${type} callout.`;
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const alert = preview.querySelector(`.markdown-alert.markdown-alert-${expectedType}`);
        expect(alert).not.toBeNull();
        expect(alert!.tagName).toBe('DIV');

        const title = alert!.querySelector('.markdown-alert-title');
        expect(title).not.toBeNull();
        expect(title!.textContent?.trim()).toBe(expectedTitle);
        expect(title!.querySelector('svg')).not.toBeNull();

        expect(alert!.textContent).toContain(`This is a ${type} callout.`);
        expect(alert!.textContent).not.toContain(`[!${type}]`);
    });

    test('unknown callout type falls back to normal blockquote', async () => {
        const markdown = `> [!CUSTOM]\n> This is a custom type.`;
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.markdown-alert')).toBeNull();
        const blockquote = preview.querySelector('blockquote');
        expect(blockquote).not.toBeNull();
        expect(blockquote!.textContent).toContain('[!CUSTOM]');
    });

    test('callout content renders nested markdown correctly', async () => {
        const markdown = `> [!NOTE]\n> **Bold text** and \`inline code\` inside callout.`;
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        const alert = preview.querySelector('.markdown-alert.markdown-alert-note');
        expect(alert).not.toBeNull();
        expect(alert!.querySelector('strong')?.textContent).toBe('Bold text');
        expect(alert!.querySelector('code')?.textContent).toBe('inline code');
    });

    test('normal blockquote without [!TYPE] is unaffected', async () => {
        const markdown = `> This is a normal blockquote.`;
        await window.renderMarkdown(markdown);
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('.markdown-alert')).toBeNull();
        const blockquote = preview.querySelector('blockquote');
        expect(blockquote).not.toBeNull();
        expect(blockquote!.textContent).toContain('normal blockquote');
    });

    test('callouts.css matches real .markdown-alert-<type> selectors for all five alert types', () => {
        const css = fs.readFileSync(path.resolve(__dirname, '../src/styles/callouts.css'), 'utf8');
        expect(css).toContain('.markdown-alert');
        expect(css).toContain('.markdown-alert-title');
        for (const type of ['note', 'tip', 'important', 'warning', 'caution']) {
            expect(css).toContain(`.markdown-alert.markdown-alert-${type}`);
            expect(css).toContain(`[data-theme="dark"] .markdown-alert.markdown-alert-${type}`);
        }
    });
});
