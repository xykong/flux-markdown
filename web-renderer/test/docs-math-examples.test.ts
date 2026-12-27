import * as fs from 'fs';
import * as path from 'path';
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { renderMathSources } from '../src/math-engine';

describe('R40 F-13: documented block math examples render as displayed MathJax 4 formulas', () => {
    const repoRoot = path.resolve(__dirname, '../..');

    test('docs/user/HELP.md $$ and math-fence integral examples render as displayed integrals, not code blocks', async () => {
        const helpDoc = fs.readFileSync(path.join(repoRoot, 'docs/user/HELP.md'), 'utf8');
        expect(helpDoc).toContain('MathJax 4');
        expect(helpDoc).not.toContain('KaTeX');
        expect(helpDoc).not.toContain('```tex');

        const dollarBlock = helpDoc.match(/```markdown\n(\$\$\n[\s\S]*?\n\$\$)\n```/);
        const mathFenceBlock = helpDoc.match(/(```math\n[\s\S]*?\n```)/);
        expect(dollarBlock).not.toBeNull();
        expect(mathFenceBlock).not.toBeNull();

        for (const snippet of [dollarBlock![1], mathFenceBlock![1]]) {
            const md = new MarkdownIt({ html: true });
            const sources = installMathSyntax(md);
            const html = md.render(snippet);
            expect(html).not.toContain('language-tex');
            expect(sources).toHaveLength(1);
            expect(sources[0].display).toBe(true);

            const rendered = await renderMathSources(sources, 'help-integral');
            expect(rendered.errors).toEqual([]);
            const root = document.createElement('div');
            root.innerHTML = rendered.items.map(i => i.html).join('');
            const container = root.querySelector('mjx-container');
            expect(container).not.toBeNull();
            expect(container?.getAttribute('display')).toBe('true');
            expect(root.querySelectorAll('mjx-container svg path').length).toBeGreaterThan(0);
            const mmlText = root.querySelector('mjx-assistive-mml math')?.textContent || '';
            expect(mmlText).toContain('∫');
        }
    });

    test('docs/testing/TESTING.md quadratic formula renders as a displayed MathJax 4 fraction with single backslashes', async () => {
        const testingDoc = fs.readFileSync(path.join(repoRoot, 'docs/testing/TESTING.md'), 'utf8');
        expect(testingDoc).toContain('Math (MathJax 4)');
        expect(testingDoc).not.toContain('KaTeX');
        expect(testingDoc).not.toContain('\\\\frac');

        const quadBlock = testingDoc.match(/(\$\$\n\\frac\{[\s\S]*?\n\$\$)/);
        expect(quadBlock).not.toBeNull();

        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md);
        md.render(quadBlock![1]);
        expect(sources).toHaveLength(1);
        expect(sources[0].display).toBe(true);

        const rendered = await renderMathSources(sources, 'testing-quadratic');
        expect(rendered.errors).toEqual([]);
        const root = document.createElement('div');
        root.innerHTML = rendered.items.map(i => i.html).join('');
        expect(root.querySelector('mjx-container[display="true"] svg path')).not.toBeNull();
        expect(root.querySelector('mjx-assistive-mml math mfrac')).not.toBeNull();
        expect(root.querySelector('mjx-assistive-mml math msqrt')).not.toBeNull();
    });
});
