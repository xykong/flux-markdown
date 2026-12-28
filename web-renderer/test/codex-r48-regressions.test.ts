/**
 * @jest-environment jsdom
 */
import { TextEncoder, TextDecoder } from 'util';

import '../src/index';
import { transpileTypstToLatex } from '../src/typst-renderer';

function setupShellDOM(): void {
    document.body.innerHTML = `
        <div id="reading-controls"></div>
        <div id="toc-sidebar"><ul id="toc-list"></ul></div>
        <div id="markdown-preview"></div>
        <div id="search-container" style="display:none"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-context');
}

describe('Web renderer audit regressions (eb18370e)', () => {
    beforeAll(() => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
        if (typeof Element.prototype.scrollTo !== 'function') {
            Element.prototype.scrollTo = jest.fn();
        }
        if (typeof Element.prototype.scrollIntoView !== 'function') {
            Element.prototype.scrollIntoView = jest.fn();
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
    });

    beforeEach(() => {
        jest.useRealTimers();
        setupShellDOM();
        window.resetDocumentSurface?.();
        setupShellDOM();
    });

    afterEach(() => {
        jest.useRealTimers();
        window.resetDocumentSurface?.();
    });

    test('F-01: Typst lr(...) supports bodies ending in function or custom calls without error or stray periods', async () => {
        expect(transpileTypstToLatex('lr(sin(x))')).toBe('{\\left. \\sin(x) \\right.}');
        expect(transpileTypstToLatex('lr(mat(1, 2))')).toBe('{\\left. \\begin{pmatrix} 1 & 2 \\end{pmatrix} \\right.}');
        expect(transpileTypstToLatex('lr(underbrace(x))')).toBe('{\\left. \\underbrace{x} \\right.}');
        expect(transpileTypstToLatex('lr(size: 20pt, mat(1, 2))')).toBe(
            '{\\left. \\vphantom{\\rule[-10pt]{0pt}{20pt}} \\begin{pmatrix} 1 & 2 \\end{pmatrix} \\right.}'
        );
        expect(transpileTypstToLatex('lr(size: 20pt, sin(x))')).toBe(
            '{\\left. \\vphantom{\\rule[-10pt]{0pt}{20pt}} \\sin(x) \\right.}'
        );
        expect(transpileTypstToLatex('lr(size: 20pt, underbrace(x, y))')).toBe(
            '{\\left. \\vphantom{\\rule[-10pt]{0pt}{20pt}} {\\underbrace{x}_{y}} \\right.}'
        );
        // Real outer delimiters wrapping a function call still stretch properly.
        expect(transpileTypstToLatex('lr((sin(x)))')).toBe('{\\left( \\sin(x) \\right)}');
        expect(transpileTypstToLatex('lr([a, sin(x)))')).toBe('{\\left[ a, \\sin(x) \\right)}');
        expect(transpileTypstToLatex('lr(| sin(x))')).toBe('{\\left| \\sin(x) \\right.}');
        // Unbalanced inner delimiters fail closed instead of leaking raw `lr(...)` into tex2typst.
        expect(() => transpileTypstToLatex('lr([a + [b + [c])')).toThrow(/unmatched delimiters in lr/i);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            [
                '```typst',
                'lr(sin(x))',
                '```',
                '',
                '```typst',
                'lr(mat(1, 2))',
                '```',
                '',
                '```typst',
                'lr(underbrace(x))',
                '```',
                '',
                '```typst',
                'lr(size: 20pt, mat(1, 2))',
                '```',
            ].join('\n'),
            {
                context: 'quicklook',
                documentId: 'r48-f01',
                documentGeneration: 'g1',
            }
        );

        expect(preview.querySelector('.typst-error')).toBeNull();
        const blocks = preview.querySelectorAll('.typst-transpiled');
        expect(blocks.length).toBe(4);
        for (const block of Array.from(blocks)) {
            expect(block.querySelector('svg')).not.toBeNull();
            // No literal visible period glyphs or raw `size:` text should leak into Assistive MathML.
            const mml = block.querySelector('mjx-assistive-mml')?.textContent ?? '';
            expect(mml).not.toContain('.');
            expect(mml).not.toContain('size:');
        }
        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });

    test('F-02: Typst lr(size: ...) evaluates full multi-term arithmetic across all supported units and percentages', async () => {
        expect(transpileTypstToLatex('lr(size: 20pt + 10pt, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-15pt]{0pt}{30pt}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 20pt - 5pt, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-7.5pt]{0pt}{15pt}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 1.5em + 0.5em, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-1em]{0pt}{2em}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 4ex + 2ex, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-3ex]{0pt}{6ex}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 10mm + 5mm, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-7.5mm]{0pt}{15mm}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 1cm - 0.2cm, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-0.4cm]{0pt}{0.8cm}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 0.5in + 0.25in, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-0.375in]{0pt}{0.75in}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 150% + 10%, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-0.96em]{0pt}{1.92em}} x \\right)}'
        );
        expect(transpileTypstToLatex('lr(size: 200% - 50%, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-0.9em]{0pt}{1.8em}} x \\right)}'
        );
        // Typst's documented default `100% + 0pt` yields natural delimiter height (no strut).
        expect(transpileTypstToLatex('lr(size: 100% + 0pt, (x))')).toBe('{\\left( x \\right)}');
        // Mixed relative expression `100% + 10pt` combines both terms (1.2em + 1em = 2.2em).
        expect(transpileTypstToLatex('lr(size: 100% + 10pt, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-1.1em]{0pt}{2.2em}} x \\right)}'
        );
        // Mixed physical units combine accurately in pt (`1cm + 10pt` = 38.346pt).
        expect(transpileTypstToLatex('lr(size: 1cm + 10pt, (x))')).toBe(
            '{\\left( \\vphantom{\\rule[-19.173pt]{0pt}{38.346pt}} x \\right)}'
        );
        // Non-positive sum produces no invalid negative strut.
        expect(transpileTypstToLatex('lr(size: 10pt - 20pt, (x))')).toBe('{\\left( x \\right)}');

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '```typst\nlr(size: 20pt + 10pt, (x))\n```\n\n```typst\nlr(size: 150% + 10%, [a / b])\n```\n\n```typst\nlr(size: 100% + 0pt, (x))\n```',
            {
                context: 'quicklook',
                documentId: 'r48-f02',
                documentGeneration: 'g1',
            }
        );
        expect(preview.querySelector('.typst-error')).toBeNull();
        expect(preview.querySelectorAll('.typst-transpiled mjx-container > svg').length).toBe(3);
    });

    test('F-03: Typst mat/vec translate align, gap, row-gap, column-gap, and augment options and reject unsupported options', async () => {
        expect(transpileTypstToLatex('mat(delim: "[", gap: 40pt, 1, 2; 3, 4)')).toBe(
            '{\\left[ \\begin{array}{c@{\\hspace{40pt}}c} 1 & 2 \\\\[40pt] 3 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", row-gap: 12pt, column-gap: 24pt, 1, 2; 3, 4)')).toBe(
            '{\\left[ \\begin{array}{c@{\\hspace{24pt}}c} 1 & 2 \\\\[12pt] 3 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", align: left, 1, 20; 300, 4)')).toBe(
            '{\\left[ \\begin{array}{ll} 1 & 20 \\\\ 300 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", align: right, 1, 20; 300, 4)')).toBe(
            '{\\left[ \\begin{array}{rr} 1 & 20 \\\\ 300 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", align: center, 1, 2; 3, 4)')).toBe(
            '{\\left[ \\begin{array}{cc} 1 & 2 \\\\ 3 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", augment: 1, 1, 2; 3, 4)')).toBe(
            '{\\left[ \\begin{array}{c|c} 1 & 2 \\\\ 3 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", augment: -1, 1, 2, 3; 4, 5, 6)')).toBe(
            '{\\left[ \\begin{array}{cc|c} 1 & 2 & 3 \\\\ 4 & 5 & 6 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: "[", augment: (vline: 1, hline: 1), 1, 2; 3, 4)')).toBe(
            '{\\left[ \\begin{array}{c|c} 1 & 2 \\\\ \\hline 3 & 4 \\end{array} \\right]}'
        );
        expect(transpileTypstToLatex('mat(delim: #none, augment: 1, 1, 2; 3, 4)')).toBe(
            '\\begin{array}{c|c} 1 & 2 \\\\ 3 & 4 \\end{array}'
        );
        expect(transpileTypstToLatex('vec(delim: "[", align: right, gap: 10pt, 1, 20)')).toBe(
            '{\\left[ \\begin{array}{r} 1 \\\\[10pt] 20 \\end{array} \\right]}'
        );

        // Unsupported option shapes fail closed with clear diagnostics instead of being silently dropped.
        expect(() => transpileTypstToLatex('mat(delim: "[", augment: (vline: 1, stroke: red), 1, 2; 3, 4)')).toThrow(/does not support mat augment option/i);
        expect(() => transpileTypstToLatex('mat(delim: "[", augment: 5, 1, 2; 3, 4)')).toThrow(/out of range/i);
        expect(() => transpileTypstToLatex('mat(delim: "[", align: top, 1, 2; 3, 4)')).toThrow(/does not support matrix align/i);
        expect(() => transpileTypstToLatex('mat(delim: "[", gap: -5pt, 1, 2; 3, 4)')).toThrow(/negative gap/i);
        expect(() => transpileTypstToLatex('vec(augment: 1, 1, 2)')).toThrow(/does not support augment/i);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            [
                '```typst',
                'mat(delim: "[", 1, 2; 3, 4)',
                '```',
                '',
                '```typst',
                'mat(delim: "[", gap: 40pt, 1, 2; 3, 4)',
                '```',
                '',
                '```typst',
                'mat(delim: "[", augment: (vline: 1, hline: 1), 1, 2; 3, 4)',
                '```',
            ].join('\n'),
            {
                context: 'quicklook',
                documentId: 'r48-f03',
                documentGeneration: 'g1',
            }
        );

        expect(preview.querySelector('.typst-error')).toBeNull();
        const svgs = Array.from(preview.querySelectorAll('.typst-transpiled mjx-container > svg'));
        expect(svgs.length).toBe(3);

        const parseEx = (svg: Element, attr: string): number =>
            parseFloat((svg.getAttribute(attr) ?? '0').replace(/ex$/, ''));
        // Gap matrix must visibly expand both width and height compared to the plain matrix.
        expect(parseEx(svgs[1], 'width')).toBeGreaterThan(parseEx(svgs[0], 'width') + 4);
        expect(parseEx(svgs[1], 'height')).toBeGreaterThan(parseEx(svgs[0], 'height') + 4);
        // Augmented matrix must emit vertical and horizontal rule geometry (<line>) absent from the plain matrix.
        expect(svgs[0].querySelectorAll('line').length).toBe(0);
        expect(svgs[2].querySelectorAll('line').length).toBe(2);

        const exportState = await window.prepareExport!();
        expect(exportState.status).toBe('ready');
    });
});
