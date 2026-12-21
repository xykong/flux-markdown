/**
 * @jest-environment jsdom
 */

import fs from 'fs';
import path from 'path';
import { renderTypstBlock, renderTypstViaTranspilation } from '../src/typst-renderer';

describe('Epic 2: Typst transpilation via MathJax 4 & bundle optimization', () => {
    beforeEach(() => {
        document.head.innerHTML = '';
        document.body.innerHTML = '<div id="markdown-preview"></div>';
    });

    test('QuickLook Typst transpilation renders with MathJax 4 SVG and installs math styles', async () => {
        const html = await renderTypstViaTranspilation('sum_(i=1)^n i = (n(n+1))/2');
        expect(html).toContain('mjx-container');
        expect(html).toContain('<svg');
        expect(html).not.toContain('class="katex"');

        const block = await renderTypstBlock('a/b', 'quicklook');
        expect(block).toContain('typst-transpiled');
        expect(block).toContain('mjx-container');
    });

    test('built dist/ does not eagerly modulepreload mermaid or ship legacy KaTeX .ttf/.woff fonts', () => {
        const distDir = path.resolve(__dirname, '../dist');
        const indexPath = path.join(distDir, 'index.html');
        expect(fs.existsSync(indexPath)).toBe(true);
        const indexHtml = fs.readFileSync(indexPath, 'utf8');
        expect(indexHtml).not.toMatch(/modulepreload[^>]*mermaid/i);

        const assetsDir = path.join(distDir, 'assets');
        const assets = fs.readdirSync(assetsDir);
        expect(assets.filter(name => /\.(?:ttf|woff)$/i.test(name))).toEqual([]);
    });
});
