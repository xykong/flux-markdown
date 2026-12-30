jest.mock('mermaid', () => ({ __esModule: true, default: { initialize: jest.fn(), render: jest.fn(async (id: string) => ({ svg: `<svg data-id="${id}"></svg>` })) } }));
import '../src/index';
import {
    cleanPreviewHtml as clean,
    progressiveOptions as options,
    resetProgressiveDom,
} from './progressive-commit-helpers';

jest.setTimeout(90_000);

beforeEach(resetProgressiveDom);

test('W12-16: large eligible mixed-content fixture enters token batching in forward and tail-first order with exact output parity', async () => {
    let text = '---\ntitle: Log\n---\n\n# Session\n\n';
    for (let i = 0; i < 650; i++) {
        text += `## Turn ${i}\n\nReply ${i} ${'words '.repeat(80)}\n\n- item a\n\n- item b\n\n  continued\n\n1. one\n\n2. two\n\n` +
            `\`\`\`text\nlog ${i}\n\nWord after blank inside code\n\`\`\`\n\n| a | b |\n|---|---|\n| ${i} | x |\n\nTerm ${i}\n: definition\n\n> quote ${i}\nlazy line\n\n`;
    }
    text += 'MIXED-TAIL-MARKER\n';
    expect(text.length).toBeGreaterThan(400_000);

    const sanitizer = jest.spyOn(require('../src/safe-html'), 'sanitizeDocumentFragment');
    try {
        await window.renderMarkdown(text, {...options, progressive: false});
        const expected = clean();

        // Forward token batching: multiple sanitizer calls and identical DOM.
        sanitizer.mockClear();
        await window.renderMarkdown(text, {...options, documentGeneration: 'w12-16-forward'});
        expect(sanitizer.mock.calls.length).toBeGreaterThan(1);
        expect(clean()).toBe(expected);

        // Tail-first token batching (Follow active): multiple sanitizer calls and identical DOM.
        await window.renderMarkdown('start', {...options, documentGeneration: 'w12-16-tail-seed'});
        window.setQuickLookFollow(true);
        sanitizer.mockClear();
        await window.renderMarkdown(text, {...options, documentGeneration: 'w12-16-tail-seed'});
        expect(sanitizer.mock.calls.length).toBeGreaterThan(1);
        expect(clean()).toBe(expected);
    } finally {
        sanitizer.mockRestore();
    }
}, 90_000);
