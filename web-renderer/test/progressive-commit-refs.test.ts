jest.mock('mermaid', () => ({ __esModule: true, default: { initialize: jest.fn(), render: jest.fn(async (id: string) => ({ svg: `<svg data-id="${id}"></svg>` })) } }));
import '../src/index';
import {
    buildProgressiveStream as stream,
    cleanPreviewHtml as clean,
    progressiveOptions as options,
    resetProgressiveDom,
} from './progressive-commit-helpers';

jest.setTimeout(60_000);

beforeEach(resetProgressiveDom);

test('the first batch is sanitized on its own with whole-window references resolved', async () => {
    const sanitizer = jest.spyOn(require('../src/safe-html'), 'sanitizeDocumentFragment');
    try {
        const text = '[guide topic]\n\n' + stream() + '\n[guide\ntopic]: https://example.com/guide\n';
        await window.renderMarkdown(text, {...options, progressive: false});
        const expected = clean();
        sanitizer.mockClear();
        await window.renderMarkdown(text, options);
        const inputs = sanitizer.mock.calls.map(([html]) => String(html));
        expect(inputs.length).toBeGreaterThan(1);
        expect(inputs[0]).toContain('href="https://example.com/guide"');
        expect(inputs[0]).not.toContain('FINAL-MARKER');
        expect(clean()).toBe(expected);
    } finally {
        sanitizer.mockRestore();
    }
}, 60_000);
