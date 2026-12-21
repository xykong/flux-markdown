/**
 * @jest-environment jsdom
 */

import { TextEncoder, TextDecoder } from 'util';

const mockRenderTypstBlock = jest.fn(async (source: string, _context?: string, _outputDiv?: HTMLElement, _isCurrent?: () => boolean) => {
    return `<div class="typst-math-block" data-received-len="${source.length}">RENDERED_TYPST</div>`;
});

jest.mock('../src/typst-renderer', () => {
    const actual = jest.requireActual('../src/typst-renderer');
    return {
        ...actual,
        renderTypstBlock: (source: string, context: string, outputDiv: HTMLElement, isCurrent: () => boolean) =>
            mockRenderTypstBlock(source, context, outputDiv, isCurrent),
    };
});

import { transpileTypstToLatex } from '../src/typst-renderer';

describe('Typst transpilation (QuickLook path)', () => {
    test('transpiles basic fraction', () => {
        const result = transpileTypstToLatex('a/b');
        expect(result).toContain('\\frac');
    });

    test('transpiles sum notation', () => {
        const result = transpileTypstToLatex('sum_(i=1)^n i');
        expect(result).toContain('\\sum');
    });

    test('transpiles Greek letters', () => {
        const result = transpileTypstToLatex('alpha + beta');
        expect(result).toContain('\\alpha');
        expect(result).toContain('\\beta');
    });

    test('transpiles sqrt', () => {
        const result = transpileTypstToLatex('sqrt(x)');
        expect(result).toContain('\\sqrt');
    });

    test('handles empty input gracefully', () => {
        expect(() => transpileTypstToLatex('')).not.toThrow();
    });
});

describe('Typst fence detection through production renderMarkdown (W34)', () => {
    beforeAll(async () => {
        if (typeof globalThis.TextEncoder === 'undefined') {
            (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
        }
        if (typeof globalThis.TextDecoder === 'undefined') {
            (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
        }
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        document.body.innerHTML = `
            <div id="reading-controls"><div id="reading-toolbar"></div><div id="collapse-btn-container"></div></div>
            <div id="reading-status"></div>
            <div id="toc-container"></div>
            <div id="search-container" style="display:none"></div>
            <div id="reading-layout"><div id="markdown-preview" class="markdown-body"></div></div>
            <div id="loading-status"></div>
        `;
        await import('../src/index');
    });

    beforeEach(() => {
        mockRenderTypstBlock.mockClear();
        document.getElementById('markdown-preview')!.innerHTML = '';
    });

    test('typst fence invokes production Typst compiler with exact source', async () => {
        await window.renderMarkdown('```typst\nsum_(i=1)^n i = (n(n+1))/2\n```', { context: 'app' });
        expect(mockRenderTypstBlock).toHaveBeenCalledTimes(1);
        expect(mockRenderTypstBlock.mock.calls[0][0]).toBe('sum_(i=1)^n i = (n(n+1))/2');
        expect(document.querySelector('#markdown-preview .typst-math-block')?.textContent).toBe('RENDERED_TYPST');
    });

    test('typst-math alias invokes production Typst compiler with exact source', async () => {
        await window.renderMarkdown('```typst-math\nalpha + beta\n```', { context: 'app' });
        expect(mockRenderTypstBlock).toHaveBeenCalledTimes(1);
        expect(mockRenderTypstBlock.mock.calls[0][0]).toBe('alpha + beta');
    });

    test('regular code blocks do not trigger Typst compilation', async () => {
        await window.renderMarkdown('```javascript\nconsole.log("hello")\n```', { context: 'app' });
        expect(mockRenderTypstBlock).not.toHaveBeenCalled();
        expect(document.querySelector('#markdown-preview .typst-placeholder')).toBeNull();
        expect(document.querySelector('#markdown-preview pre code')).not.toBeNull();
    });

    test('multiline Typst source preserves quotes, ampersands, angle brackets, and newlines verbatim', async () => {
        const rawSource = '"quoted" & <angle> > 0\nline2 & "more"';
        await window.renderMarkdown('```typst\n' + rawSource + '\n```', { context: 'app' });
        expect(mockRenderTypstBlock).toHaveBeenCalledTimes(1);
        expect(mockRenderTypstBlock.mock.calls[0][0]).toBe(rawSource);
    });

    test('enableTypst: false keeps typst fence as ordinary code block', async () => {
        await window.renderMarkdown('```typst\na / b\n```', { context: 'app', enableTypst: false });
        expect(mockRenderTypstBlock).not.toHaveBeenCalled();
        expect(document.querySelector('#markdown-preview pre code')).not.toBeNull();
    });
});
