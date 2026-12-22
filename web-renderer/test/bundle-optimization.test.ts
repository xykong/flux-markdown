/**
 * @jest-environment jsdom
 */

import { renderTypstBlock, renderTypstViaTranspilation } from '../src/typst-renderer';

describe('Epic 2: Typst transpilation via MathJax 4', () => {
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
});
