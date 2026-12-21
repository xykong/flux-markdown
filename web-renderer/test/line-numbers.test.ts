import fs from 'fs';
import path from 'path';
import '../src/index';

describe('Line numbers rendering across Preview and Source View (production renderer)', () => {
    beforeEach(() => {
        document.body.innerHTML = `
            <div id="reading-controls"><div id="reading-toolbar"></div><div id="collapse-btn-container"></div></div>
            <div id="reading-status"></div>
            <div id="toc-container"></div>
            <div id="search-container" style="display:none"></div>
            <div id="reading-layout"><div id="markdown-preview" class="markdown-body"></div></div>
        `;
        document.documentElement.removeAttribute('data-line-numbers');
    });

    it('renders block elements with accurate data-source-line attributes and toggles data-line-numbers in Preview', async () => {
        const md = '# Title\n\nParagraph text\n\n```js\nconst a = 1;\nconst b = 2;\n```';
        await window.renderMarkdown(md, { context: 'app', showLineNumbers: true });

        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('true');
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelector('h1')?.getAttribute('data-source-line')).toBe('1');
        expect(preview.querySelector('p')?.getAttribute('data-source-line')).toBe('3');
        const codeLines = preview.querySelectorAll('pre.line-numbers code .code-line');
        expect(codeLines).toHaveLength(2);
        expect(codeLines[0].getAttribute('data-line')).toBe('1');
        expect(codeLines[1].getAttribute('data-line')).toBe('2');

        await window.renderMarkdown(md, { context: 'app', showLineNumbers: false });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
        expect(preview.querySelectorAll('pre code .code-line')).toHaveLength(0);
    });

    it('renders real source gutter and line rows in Source View and respects showLineNumbers', () => {
        window.renderSource('line one\nline two\nline three', 'light', '', {
            context: 'app',
            showLineNumbers: true,
        });

        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('true');
        const preview = document.getElementById('markdown-preview')!;
        const gutter = preview.querySelector('.source-diff-gutter');
        expect(gutter).not.toBeNull();
        const nums = Array.from(preview.querySelectorAll('.source-diff-line-num')).map(el => el.textContent);
        expect(nums).toEqual(['1', '2', '3']);
        const rows = Array.from(preview.querySelectorAll('.source-diff-line'));
        expect(rows.map(el => el.getAttribute('data-source-line'))).toEqual(['1', '2', '3']);
        expect(rows.map(el => el.textContent)).toEqual(['line one', 'line two', 'line three']);

        window.renderSource('line one\nline two', 'light', '', {
            context: 'app',
            showLineNumbers: false,
        });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
    });

    it('keeps .code-line inline in highlight-adaptive.css so numbered code does not add blank lines', () => {
        const css = fs.readFileSync(path.resolve(__dirname, '../src/styles/highlight-adaptive.css'), 'utf8');
        const ruleMatch = css.match(/\.code-line\s*\{[^}]*\}/);
        expect(ruleMatch).not.toBeNull();
        expect(ruleMatch![0]).toContain('display: inline');
        expect(ruleMatch![0]).not.toContain('display: block');
    });
});
