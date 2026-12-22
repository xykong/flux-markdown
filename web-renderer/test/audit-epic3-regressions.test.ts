/**
 * @jest-environment jsdom
 */

import fs from 'fs';
import path from 'path';

jest.mock('mermaid', () => ({
    default: {
        initialize: jest.fn(),
        render: jest.fn().mockResolvedValue({
            svg: '<svg viewBox="0 0 200 100" width="200" height="100"><rect width="200" height="100"/></svg>',
        }),
    },
    initialize: jest.fn(),
    render: jest.fn().mockResolvedValue({
        svg: '<svg viewBox="0 0 200 100" width="200" height="100"><rect width="200" height="100"/></svg>',
    }),
}));

import '../src/index';
import { DiffAnimator } from '../src/diff-animator';
import { HelpOverlay } from '../src/help-overlay';
import { readingLabels } from '../src/reading-controls';
import { renderTypstBlock } from '../src/typst-renderer';

describe('Epic 3 TDD regressions', () => {
    beforeEach(() => {
        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="loading-status"></div>
            <div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="collapse-btn-container"></div><div id="toc-button-container"></div></div></div>
            <div id="search-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="toc-container"></div>
            <div id="link-status-bar"></div>
        `;
        window.__fluxLang = undefined;
        window.__fluxContext = 'app';
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('dir');
        document.documentElement.removeAttribute('lang');
    });

    test('incremental Follow append without new Mermaid preserves existing Mermaid layout controls', async () => {
        const doc1 = '```mermaid\nflowchart LR\nA-->B\n```\n\nFirst paragraph.';
        await window.renderMarkdown(doc1, { context: 'quicklook', followFile: true, documentGeneration: 'follow-mermaid' });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(doc1, { context: 'quicklook', followFile: true, documentGeneration: 'follow-mermaid' });
        expect(document.querySelector('.mermaid .diagram-tools')).not.toBeNull();

        await window.renderMarkdown('\n\nAppended plain paragraph.', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: doc1.length,
            documentGeneration: 'follow-mermaid',
        });
        expect(document.querySelector('.mermaid .diagram-tools')).not.toBeNull();
    });

    test('DiffAnimator adds diff-modified class to modified source content lines so freeze color uses --diff-mod-bg', () => {
        const animator = new DiffAnimator();
        const html = animator.buildSourceHTML([
            { type: 'modified', oldLineNumber: 1, newLineNumber: 1, oldContent: 'foo', newContent: 'bar' },
        ], 'light');
        const container = document.createElement('div');
        container.innerHTML = html;
        const line = container.querySelector('.source-diff-line');
        expect(line?.classList.contains('diff-entering')).toBe(true);
        expect(line?.classList.contains('diff-modified')).toBe(true);
    });

    test('exportHTML preserves #markdown-preview id, dir, lang, and data-theme for RTL/dark docs', async () => {
        const arabic = '# مرحبا بالعالم\n\nهذا نص عربي للاختبار مع تنسيق كامل.';
        await window.renderMarkdown(arabic, { theme: 'dark', uiLanguage: 'ar', context: 'app' });
        const exported = window.exportHTML();
        expect(exported).toContain('id="markdown-preview"');
        expect(exported).toContain('dir="rtl"');
        expect(exported).toContain('data-theme="dark"');
        expect(exported).toContain('lang="ar"');
    });

    test('Typst source containing entities and angle brackets is not double-decoded', async () => {
        const typstMod = await import('../src/typst-renderer');
        const spy = jest.spyOn(typstMod, 'renderTypstBlock');
        try {
            const md = '```typst\na &amp; b < c\nd > e\n```';
            await window.renderMarkdown(md, { context: 'quicklook', enableTypst: true });
            // Verify raw fence source passed to renderTypstBlock preserves literal `&amp;`, `<`, and line breaks (W10-28).
            expect(spy).toHaveBeenCalledTimes(1);
            expect(spy.mock.calls[0][0]).toContain('a &amp; b < c\nd > e');
            expect(spy.mock.calls[0][0]).not.toContain('a & b');

            spy.mockClear();
            await window.renderMarkdown('```typst\nx + y\n```', { context: 'quicklook', enableTypst: true });
            const preview = document.getElementById('markdown-preview')!;
            expect(preview.querySelector('.typst-math-block.typst-transpiled')).not.toBeNull();
            expect(preview.querySelector('.typst-error')).toBeNull();
        } finally {
            spy.mockRestore();
        }
    });

    test('switching from math Markdown to non-math Markdown or TSV clears stale #flux-math-styles', async () => {
        await window.renderMarkdown('$$E = mc^2$$', { context: 'app' });
        expect(document.getElementById('flux-math-styles')).not.toBeNull();

        await window.renderMarkdown('# Plain heading without math', { context: 'app' });
        expect(document.getElementById('flux-math-styles')).toBeNull();

        await window.renderMarkdown('$$x^2$$', { context: 'app' });
        expect(document.getElementById('flux-math-styles')).not.toBeNull();

        await window.renderMarkdown('A\tB\n1\t2', { context: 'app', format: 'tsv' });
        expect(document.getElementById('flux-math-styles')).toBeNull();
    });

    test('Spanish (es) and zh-Hans work in readingLabels and HelpOverlay, and window.blur cancels Cmd-hold timer', () => {
        window.__fluxLang = 'es';
        expect(readingLabels().contents).toBe('Índice');

        const overlay = new HelpOverlay();
        overlay.show();
        expect(document.getElementById('help-overlay')?.textContent).toContain('Guía de funciones');
        overlay.hide();

        window.__fluxLang = 'zh-Hans';
        overlay.show();
        expect(document.getElementById('help-overlay')?.textContent).toContain('功能指南');
        overlay.hide();

        // Cmd-hold timer cancelled by window.blur
        jest.useFakeTimers();
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Meta' }));
        window.dispatchEvent(new Event('blur'));
        jest.advanceTimersByTime(2500);
        expect(document.getElementById('help-overlay')?.classList.contains('help-overlay-visible')).toBe(false);
        jest.useRealTimers();
        overlay.dispose();
    });

    test('CSS has no Safari 15.4+ :has() selector, no hardcoded Chinese image fallback, and accurate print diagram classes', () => {
        const stylesDir = path.resolve(__dirname, '../src/styles');
        const sourceViewCss = fs.readFileSync(path.join(stylesDir, 'source-view.css'), 'utf8');
        expect(sourceViewCss).not.toContain(':has(');

        const imageFallbackCss = fs.readFileSync(path.join(stylesDir, 'image-fallback.css'), 'utf8');
        expect(imageFallbackCss).not.toContain('图片未找到');

        const diffCss = fs.readFileSync(path.join(stylesDir, 'diff-animations.css'), 'utf8');
        expect(diffCss).not.toMatch(/content:\s*'deleted'/);

        const printCss = fs.readFileSync(path.join(stylesDir, 'print.css'), 'utf8');
        expect(printCss).toContain('.vega-diagram');
        expect(printCss).toContain('.graphviz-diagram');
        expect(printCss).toContain('#help-overlay');
        expect(printCss).toContain('#link-status-bar');
        expect(printCss).toContain('[data-theme="dark"] .markdown-body');

        const calloutsCss = fs.readFileSync(path.join(stylesDir, 'callouts.css'), 'utf8');
        expect(calloutsCss).toContain('.markdown-body .mermaid-error-message');
        expect(calloutsCss).toContain('.markdown-body .mermaid-error-source');

        const typstCss = fs.readFileSync(path.join(stylesDir, 'typst.css'), 'utf8');
        expect(typstCss).toContain('@media print');
        expect(typstCss).toContain('filter: none !important');
        expect(typstCss).toContain('.markdown-body .typst-error-source');
    });

    test('QuickLook Typst transpilation renders :=, =:, ::= and cancel(x) via MathJax 4 mathtools/cancel without errors', async () => {
        for (const expr of ['x := y', 'a =: b', 'x ::= y', 'cancel(x) + 1']) {
            const html = await renderTypstBlock(expr, 'quicklook');
            expect(html).not.toContain('typst-error');
            expect(html).toContain('typst-transpiled');
            expect(html).toContain('<svg');
        }
    });

    test('exported HTML locks both dark and light .markdown-body theme tokens independently of viewing browser color scheme', async () => {
        await window.renderMarkdown('# Dark Export', { context: 'app', theme: 'dark' });
        const exported = window.exportHTML();
        expect(exported).toContain('data-theme="dark"');
        expect(exported).toContain('[data-theme="dark"] .markdown-body');
        expect(exported).toContain('[data-theme="default"] .markdown-body');
    });
});
