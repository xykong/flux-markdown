/**
 * Regression suite for all 12 web-renderer findings (W-F01..W-F12) from the 306da5c7 blind audit
 * plus Swift<->JS reading-state contracts (Q-F02, Q-F05, H-F03).
 */
import { TextEncoder, TextDecoder } from 'util';

if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
}
if (typeof globalThis.TextDecoder === 'undefined') {
    (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
}

jest.mock('@hpcc-js/wasm-graphviz', () => {
    const fs = jest.requireActual('fs') as typeof import('fs');
    const nodePath = jest.requireActual('path') as typeof import('path');
    const bundlePath = nodePath.resolve(__dirname, '../node_modules/@hpcc-js/wasm-graphviz/dist/index.js');
    const raw = fs.readFileSync(bundlePath, 'utf8');
    const body = raw.replace(
        /export\s*\{([^}]+)\}\s*;?\s*(?:\/\/#[^\n]*)?\s*$/,
        (_match, exportsList: string) => {
            const entries = exportsList.split(',').map(part => {
                const m = part.trim().match(/^(\S+)\s+as\s+(\S+)$/);
                return m ? `${JSON.stringify(m[2])}: ${m[1]}` : `${JSON.stringify(part.trim())}: ${part.trim()}`;
            });
            return `return { ${entries.join(', ')} };`;
        }
    );
    const mod = (new Function(body) as () => { Graphviz: { load: () => Promise<unknown> } })();
    return { Graphviz: mod.Graphviz };
});

import '../src/index';
import {
    analyzeGraphvizImageRefs,
    extractGraphvizImageRefs,
    renderGraphvizDiagrams,
    renderTypstDiagrams,
    resetGraphvizWorkerForTesting,
    setTypstStageTimeoutForTesting,
} from '../src/diagram-engines';
import { resetGraphvizWorkerFactoryForTesting } from '../src/graphviz-worker-factory';
import {
    setTypstNativeWorkerImporterForTesting,
    resetTypstNativeWorkerFactoryForTesting,
    type TypstNativeWorkerLike,
} from '../src/typst-native-worker-factory';
import {
    resetTypstNativeWorkerForTesting,
    setTypstNativeTimeoutForTesting,
} from '../src/typst-native';
import { setTypstMathEngineLoaderForTesting, setTypstNativeLoaderForTesting } from '../src/typst-renderer';
import {
    captureReadingState,
    resetReadingHistory,
    restoreLegacyScrollOffset,
    restoreReadingState,
    restoreReadingStateWithResult,
} from '../src/reading-state';
import {
    copySelectionWithFormat,
    rememberRenderedSource,
    selectedContent,
    type RelocatedFootnoteSpan,
} from '../src/selection-content';
import { SearchEngine } from '../src/search';
import { parseSVGLengthPx } from '../src/svg-image-layout';
import { rendererLabelsForLanguage, type SupportedLanguage } from '../src/renderer-strings';

const VALID_PNG_1X1 =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = '<div id="markdown-preview"></div><div id="link-status-bar"></div>';
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-file-backed');
    window.__fluxLang = 'en';
    return document.getElementById('markdown-preview')!;
}

function selectAllInRoot(root: HTMLElement): Range {
    const range = document.createRange();
    range.selectNodeContents(root);
    const sel = window.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);
    return range;
}

function copyMarkdownFromSelection(root: HTMLElement): string {
    let copied = '';
    const evt = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
    Object.defineProperty(evt, 'clipboardData', {
        value: { setData: (_t: string, v: string) => { copied = v; } },
    });
    expect(copySelectionWithFormat(evt, root, 'markdown')).toBe(true);
    return copied;
}

describe('Round 62 web-renderer regressions (W-F01..W-F12 + Swift<->JS reading hooks)', () => {
    let errorFeedbackPost: jest.Mock;
    let readingJourneyPost: jest.Mock;

    beforeEach(() => {
        jest.useRealTimers();
        jest.clearAllMocks();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setTypstMathEngineLoaderForTesting(null);
        setTypstNativeLoaderForTesting(null);
        setTypstStageTimeoutForTesting(null);
        setTypstNativeTimeoutForTesting(15_000);
        resetReadingHistory();
        setupShellDOM();
        Object.defineProperty(window, 'scrollY', { value: 0, writable: true, configurable: true });
        Object.defineProperty(window, 'scrollX', { value: 0, writable: true, configurable: true });
        window.scrollTo = jest.fn((arg1?: number | ScrollToOptions, arg2?: number) => {
            if (typeof arg1 === 'object' && arg1 !== null) {
                if (typeof arg1.top === 'number') (window as { scrollY: number }).scrollY = arg1.top;
                if (typeof arg1.left === 'number') (window as { scrollX: number }).scrollX = arg1.left;
            } else if (typeof arg1 === 'number' && typeof arg2 === 'number') {
                (window as { scrollX: number }).scrollX = arg1;
                (window as { scrollY: number }).scrollY = arg2;
            }
        }) as unknown as typeof window.scrollTo;
        window.scrollBy = jest.fn((arg1?: number | ScrollToOptions, arg2?: number) => {
            if (typeof arg1 === 'object' && arg1 !== null) {
                if (typeof arg1.top === 'number') (window as { scrollY: number }).scrollY += arg1.top;
                if (typeof arg1.left === 'number') (window as { scrollX: number }).scrollX += arg1.left;
            } else if (typeof arg1 === 'number' && typeof arg2 === 'number') {
                (window as { scrollX: number }).scrollX += arg1;
                (window as { scrollY: number }).scrollY += arg2;
            }
        }) as unknown as typeof window.scrollBy;
        errorFeedbackPost = jest.fn();
        readingJourneyPost = jest.fn();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: errorFeedbackPost },
                readingJourney: { postMessage: readingJourneyPost },
            },
        };
    });

    afterEach(() => {
        jest.useRealTimers();
        resetGraphvizWorkerForTesting();
        resetGraphvizWorkerFactoryForTesting();
        resetTypstNativeWorkerForTesting();
        resetTypstNativeWorkerFactoryForTesting();
        setTypstMathEngineLoaderForTesting(null);
        setTypstNativeLoaderForTesting(null);
        setTypstStageTimeoutForTesting(null);
        setTypstNativeTimeoutForTesting(15_000);
        resetReadingHistory();
        window.resetDocumentSurface?.();
    });

    // W-F01 (P1): DOT preserves ordinary backslashes in filenames and rejects incomplete image sets before export
    test('W-F01: Graphviz keeps ordinary backslashes in DOT image paths and flags any missing required image', async () => {
        const dot = [
            'digraph {',
            '  a [image="ok.svg" label="" shape=none]',
            '  b [image="assets\\logo.svg" label="" shape=none]',
            '}',
        ].join('\n');
        const analysis = analyzeGraphvizImageRefs(dot);
        expect(analysis.candidateRefs).toEqual(['ok.svg', 'assets\\logo.svg']);
        expect(analysis.requiredRefs).toEqual(['ok.svg', 'assets\\logo.svg']);
        expect(extractGraphvizImageRefs('digraph { a [image="q\\"u.svg"] }')).toEqual(['q"u.svg']);
        expect(extractGraphvizImageRefs('digraph { a [image="a\\\\b.svg"] }')).toEqual(['a\\\\b.svg']);

        const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" width="260" height="20"><rect width="260" height="20" fill="#2563eb"/></svg>';
        const svgDataUri = `data:image/svg+xml;base64,${Buffer.from(svgMarkup, 'utf8').toString('base64')}`;
        const preview = document.getElementById('markdown-preview')!;

        await window.renderMarkdown(`\`\`\`dot\n${dot}\n\`\`\``, {
            context: 'app',
            baseUrl: '/tmp/docs',
            imageData: {
                'ok.svg': svgDataUri,
                'assets\\logo.svg': svgDataUri,
            },
            documentId: 'r62-wf01-ok',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        const imgs = Array.from(preview.querySelectorAll('.graphviz-diagram svg image'));
        expect(imgs).toHaveLength(2);
        const w0 = parseSVGLengthPx(imgs[0].getAttribute('width'));
        const h0 = parseSVGLengthPx(imgs[0].getAttribute('height'));
        const w1 = parseSVGLengthPx(imgs[1].getAttribute('width'));
        const h1 = parseSVGLengthPx(imgs[1].getAttribute('height'));
        expect(w0).toBeCloseTo(w1!, 2);
        expect(h0).toBeCloseTo(h1!, 2);
        expect((await window.prepareExport()).status).toBe('ready');

        // Deliberately incomplete Graphviz layout omitting 1 of 2 required images must error and block export.
        preview.innerHTML = `<pre class="hljs"><code class="language-dot">${dot}</code></pre>`;
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            resolveImage: (src) => ({ resolved: src === 'ok.svg' || src === 'assets\\logo.svg' ? svgDataUri : src, isSupported: true }),
            dotExecutor: () => '<svg xmlns="http://www.w3.org/2000/svg" width="260" height="40"><image xlink:href="ok.svg" width="260" height="20"/></svg>',
        });
        expect(preview.querySelector('.graphviz-error')).not.toBeNull();
        expect(preview.querySelector('.graphviz-error-message')?.textContent).toContain('assets\\logo.svg');
        const gate = await window.prepareExport();
        expect(gate.status).toBe('diagram');
        if (gate.status === 'diagram') {
            expect(gate.engine).toBe('graphviz');
        }
    });

    // W-F02 (P1): Long table reading position survives Preview -> Source and Source -> Preview with unequal row heights
    test('W-F02: Long table captures and restores the active row across Preview <-> Source and same-view reloads', async () => {
        const rowsMd = Array.from({ length: 150 }, (_, idx) => `| Row ${idx + 1} | Val ${idx + 1} |`).join('\n');
        const doc = `| Name | Value |\n| --- | --- |\n${rowsMd}`;
        const preview = document.getElementById('markdown-preview')!;

        await window.renderMarkdown(doc, {
            context: 'app',
            documentId: 'r62-wf02',
            documentGeneration: 'g1',
        });

        const table = preview.querySelector('table')!;
        const trs = Array.from(table.querySelectorAll('tr'));
        // trs[0] is header (line 1); body row 49 (0-based index 48 in tbody, 49 overall) carries source line 51.
        const bodyRow49 = trs.find(tr => tr.getAttribute('data-source-line') === '51')!;
        expect(bodyRow49).toBeDefined();
        const cellInRow49 = bodyRow49.querySelector('td')!;

        const stubRect = (el: HTMLElement, fn: () => DOMRect) => {
            el.getBoundingClientRect = fn;
            el.getClientRects = (() => [fn()]) as unknown as typeof el.getClientRects;
        };

        (window as { scrollY: number }).scrollY = 1716;
        const tableStartDocY = 40;
        const previewRowH = 36;
        stubRect(preview, () => new DOMRect(0, -window.scrollY, 800, 6000));
        stubRect(table, () => new DOMRect(0, tableStartDocY - window.scrollY, 800, 151 * previewRowH));
        trs.forEach((tr, idx) => {
            const docTop = tableStartDocY + idx * previewRowH;
            stubRect(tr, () => new DOMRect(0, docTop - window.scrollY, 800, previewRowH));
        });
        const origElemFromPoint = document.elementFromPoint;
        document.elementFromPoint = jest.fn(() => cellInRow49);

        try {
            const capturedPreview = captureReadingState();
            expect(capturedPreview.sourceLine).toBe(51);
            expect(capturedPreview.top).toBeCloseTo(tableStartDocY + 49 * previewRowH - 1716, 2); // 88 px

            // Switch Preview -> Source with 20px source line height.
            window.renderSource(doc, 'light', '', {
                context: 'app',
                documentId: 'r62-wf02',
                documentGeneration: 'g2',
            });
            const sourceRows = Array.from(preview.querySelectorAll<HTMLElement>('.source-diff-line'));
            const sourceRowH = 20;
            (window as { scrollY: number }).scrollY = 0;
            stubRect(preview, () => new DOMRect(0, -window.scrollY, 800, sourceRows.length * sourceRowH));
            sourceRows.forEach((sr, idx) => {
                const docTop = idx * sourceRowH;
                stubRect(sr, () => new DOMRect(0, docTop - window.scrollY, 800, sourceRowH));
            });
            restoreReadingState(capturedPreview, { skipSave: true });
            const line51SourceRow = sourceRows.find(r => r.getAttribute('data-source-line') === '51')!;
            expect(line51SourceRow.getBoundingClientRect().top).toBeCloseTo(capturedPreview.top, 2);

            // Switch back Source -> Preview from row 51.
            document.elementFromPoint = jest.fn(() => line51SourceRow);
            const capturedSource = captureReadingState();
            expect(capturedSource.sourceLine).toBe(51);
            expect(capturedSource.top).toBeCloseTo(capturedPreview.top, 2);

            await window.renderMarkdown(doc, {
                context: 'app',
                documentId: 'r62-wf02',
                documentGeneration: 'g3',
            });
            const table2 = preview.querySelector('table')!;
            const trs2 = Array.from(table2.querySelectorAll('tr'));
            (window as { scrollY: number }).scrollY = 0;
            stubRect(preview, () => new DOMRect(0, -window.scrollY, 800, 6000));
            stubRect(table2, () => new DOMRect(0, tableStartDocY - window.scrollY, 800, 151 * previewRowH));
            trs2.forEach((tr, idx) => {
                const docTop = tableStartDocY + idx * previewRowH;
                stubRect(tr, () => new DOMRect(0, docTop - window.scrollY, 800, previewRowH));
            });
            restoreReadingState(capturedSource, { skipSave: true });
            const restoredRow51 = trs2.find(tr => tr.getAttribute('data-source-line') === '51')!;
            expect(restoredRow51.getBoundingClientRect().top).toBeCloseTo(capturedSource.top, 2);

            // Same-view Preview reload after inserting prose lines above the table still restores the exact row via fingerprint!
            const shiftedDoc = `Intro A\n\nIntro B\n\n${doc}`;
            await window.renderMarkdown(shiftedDoc, {
                context: 'app',
                documentId: 'r62-wf02',
                documentGeneration: 'g4',
            });
            const table3 = preview.querySelector('table')!;
            const trs3 = Array.from(table3.querySelectorAll('tr'));
            (window as { scrollY: number }).scrollY = 0;
            stubRect(preview, () => new DOMRect(0, -window.scrollY, 800, 6400));
            Array.from(preview.children).forEach((child, idx) => {
                stubRect(child as HTMLElement, () => new DOMRect(0, idx * 40 - window.scrollY, 800, 30));
            });
            stubRect(table3, () => new DOMRect(0, 160 - window.scrollY, 800, 151 * previewRowH));
            trs3.forEach((tr, idx) => {
                const docTop = 160 + idx * previewRowH;
                stubRect(tr, () => new DOMRect(0, docTop - window.scrollY, 800, previewRowH));
            });
            restoreReadingState(capturedPreview, { skipSave: true });
            const shiftedRow49 = trs3.find(tr => tr.textContent?.includes('Row 49'))!;
            expect(shiftedRow49.getBoundingClientRect().top).toBeCloseTo(capturedPreview.top, 2);
        } finally {
            document.elementFromPoint = origElemFromPoint;
        }
    });

    // W-F03 (P1): Copy as Markdown preserves named footnote headers when mixed with inline notes in definitions or tables
    test('W-F03: Copy as Markdown keeps named footnote definitions with inline notes inside definitions and tables', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // Case 1: Inline footnote inside named footnote definition
        const md1 = 'text[^a]\n\n[^a]: note ^[inline]';
        await window.renderMarkdown(md1, { context: 'app', defaultCopyFormat: 'markdown', documentId: 'r62-wf03-1' });
        selectAllInRoot(preview);
        const copied1 = copyMarkdownFromSelection(preview);
        expect(copied1).toContain('text[^a]');
        expect(copied1).toContain('[^a]: note ^[inline]');
        expect(copied1).not.toMatch(/^\s*1\.\s+note/m);
        await window.renderMarkdown(copied1, { context: 'app', documentId: 'r62-wf03-1-rt' });
        expect(preview.querySelectorAll('section.footnotes li.footnote-item')).toHaveLength(2);
        expect(preview.querySelector('p')?.textContent).not.toContain('[^a]');

        // Case 2: Inline footnote inside a table alongside an independent named footnote
        const md2 = [
            '| Col |',
            '| --- |',
            '| pay ^[inline] |',
            '',
            'Review[^a]',
            '',
            '[^a]: Note',
        ].join('\n');
        await window.renderMarkdown(md2, { context: 'app', defaultCopyFormat: 'markdown', documentId: 'r62-wf03-2' });
        selectAllInRoot(preview);
        const copied2 = copyMarkdownFromSelection(preview);
        expect(copied2).toContain('| pay ^[inline] |');
        expect(copied2).toContain('Review[^a]');
        expect(copied2).toContain('[^a]: Note');
        expect(copied2).not.toMatch(/^\s*1\.\s+inline/m);
        await window.renderMarkdown(copied2, { context: 'app', documentId: 'r62-wf03-2-rt' });
        expect(preview.querySelectorAll('section.footnotes li.footnote-item')).toHaveLength(2);
        expect(preview.querySelectorAll('sup.footnote-ref')).toHaveLength(2);

        // Case 3: Partial selection excluding the named definition keeps only the selected body
        await window.renderMarkdown(md2, { context: 'app', defaultCopyFormat: 'markdown', documentId: 'r62-wf03-3' });
        const reviewPara = Array.from(preview.querySelectorAll('p')).find(p => p.textContent?.includes('Review'))!;
        const partialRange = document.createRange();
        partialRange.selectNode(reviewPara);
        const partialCopied = selectedContent(preview, partialRange, 'markdown')!;
        expect(partialCopied).toBe('Review[^a]');
        expect(partialCopied).not.toContain('[^a]: Note');
    });

    // W-F04 (P2): Copying a table preserves 0..3 literal backslashes before a pipe inside inline code spans
    test('W-F04: Copy as Markdown round-trips 0..3 backslashes before pipe in table inline code alongside reference links', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // In GFM tables, N visible backslashes before `|` in inline code require N+1 backslashes in Markdown source.
        const cases = [
            { visible: 'x|y', sourceCode: '`x\\|y`' },
            { visible: 'x\\|y', sourceCode: '`x\\\\|y`' },
            { visible: 'x\\\\|y', sourceCode: '`x\\\\\\|y`' },
            { visible: 'x\\\\\\|y', sourceCode: '`x\\\\\\\\|y`' },
        ];
        const md = [
            '| A | B |',
            '| --- | --- |',
            ...cases.map(c => `| ${c.sourceCode} | [link][r] |`),
            '',
            '[r]: https://example.org/dest',
        ].join('\n');

        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'markdown', documentId: 'r62-wf04' });
        const initialCodes = Array.from(preview.querySelectorAll('tbody tr td:first-child code')).map(c => c.textContent);
        expect(initialCodes).toEqual(cases.map(c => c.visible));

        const table = preview.querySelector('table')!;
        const range = document.createRange();
        range.selectNode(table);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        const copied = copyMarkdownFromSelection(preview);
        expect(copied).toContain('[link](https://example.org/dest)');

        await window.renderMarkdown(copied, { context: 'app', documentId: 'r62-wf04-rt' });
        const rows = Array.from(preview.querySelectorAll('tbody tr'));
        expect(rows).toHaveLength(cases.length);
        rows.forEach((row, idx) => {
            expect(row.children).toHaveLength(2);
            expect(row.children[0].querySelector('code')?.textContent).toBe(cases[idx].visible);
            expect(row.children[1].querySelector('a')?.getAttribute('href')).toBe('https://example.org/dest');
        });
    });

    // W-F05 (P2): GFM task list accepts newline after marker and tab inside brackets, never turning [X] into a link
    test('W-F05: GFM task list matches newline-separated markers and bracketed tabs while rejecting missing whitespace', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '- [ ]',
            '  Read memo',
            '- [X]',
            '  File report',
            '- [\t] Pending',
            '- [ ]NoSpace',
            '',
            '[X]: /guide',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', documentId: 'r62-wf05' });
        const items = Array.from(preview.querySelectorAll('li'));
        expect(items).toHaveLength(4);

        const cb0 = items[0].querySelector<HTMLInputElement>('input.task-list-item-checkbox');
        expect(cb0).not.toBeNull();
        expect(cb0!.checked).toBe(false);
        expect(cb0!.disabled).toBe(true);
        expect(items[0].textContent).toContain('Read memo');

        const cb1 = items[1].querySelector<HTMLInputElement>('input.task-list-item-checkbox');
        expect(cb1).not.toBeNull();
        expect(cb1!.checked).toBe(true);
        expect(items[1].querySelector('a')).toBeNull();
        expect(items[1].textContent).toContain('File report');

        const cb2 = items[2].querySelector<HTMLInputElement>('input.task-list-item-checkbox');
        expect(cb2).not.toBeNull();
        expect(cb2!.checked).toBe(false);
        expect(items[2].textContent).toContain('Pending');

        // Negative control: no whitespace between `]` and text is NOT a task item.
        expect(items[3].querySelector('input.task-list-item-checkbox')).toBeNull();
        expect(items[3].textContent).toContain('[ ]NoSpace');
    });

    // W-F06 (P2): Quick Look Typst fallback handles Unicode large operators (∑, ∫, ∏, etc.) with limits
    test('W-F06: Quick Look Typst renders Unicode large operators with limits matching named controls', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '```typst',
            '∑_(i=0)^n i',
            '```',
            '',
            '```typst',
            'sum_(i=0)^n i',
            '```',
            '',
            '```typst',
            '∫_0^1 x dif x',
            '```',
            '',
            '```typst',
            'integral_0^1 x dif x',
            '```',
            '',
            '```typst',
            '"∑" + ∏_(k=1)^m k',
            '```',
        ].join('\n');
        await window.renderMarkdown(md, {
            context: 'quicklook',
            documentId: 'r62-wf06',
            documentGeneration: 'g1',
        });
        expect(preview.querySelector('.typst-error')).toBeNull();
        const blocks = Array.from(preview.querySelectorAll('.typst-math-block.typst-transpiled'));
        expect(blocks).toHaveLength(5);

        // Unicode ∑ and named sum produce identical MathML structure with limits (munderover).
        const mmlSumUnicode = blocks[0].querySelector('mjx-assistive-mml math')?.innerHTML;
        const mmlSumNamed = blocks[1].querySelector('mjx-assistive-mml math')?.innerHTML;
        expect(mmlSumUnicode).toBeTruthy();
        expect(mmlSumUnicode).toBe(mmlSumNamed);
        expect(blocks[0].querySelector('mjx-assistive-mml munderover')).not.toBeNull();

        // Unicode ∫ and named integral match too.
        const mmlIntUnicode = blocks[2].querySelector('mjx-assistive-mml math')?.innerHTML;
        const mmlIntNamed = blocks[3].querySelector('mjx-assistive-mml math')?.innerHTML;
        expect(mmlIntUnicode).toBeTruthy();
        expect(mmlIntUnicode).toBe(mmlIntNamed);

        // Quoted "∑" stays literal text while unquoted ∏ binds limits cleanly.
        expect(blocks[4].textContent).toContain('∑');
        expect((await window.prepareExport()).status).toBe('ready');
    });

    // W-F07 (P2): Typst timeouts emit localized timeout guidance and Retry for stalled and budget-expired blocks
    test('W-F07: Typst timeouts offer localized timeout guidance and Retry while preserving openDocument for compile errors and silent aborts', async () => {
        const preview = document.getElementById('markdown-preview')!;
        let terminations = 0;
        class StalledTypstWorker implements TypstNativeWorkerLike {
            postMessage(): void { /* never replies */ }
            terminate(): void { terminations++; }
            addEventListener(): void {}
            removeEventListener(): void {}
        }
        setTypstNativeWorkerImporterForTesting(async () => ({ default: StalledTypstWorker }));
        setTypstStageTimeoutForTesting(70);
        setTypstNativeTimeoutForTesting(70);

        const md = [
            '```typst',
            'a/b',
            '```',
            '',
            '```typst',
            'x+y',
            '```',
        ].join('\n');
        errorFeedbackPost.mockClear();
        await window.renderMarkdown(md, {
            context: 'app',
            isFileBacked: true,
            documentId: 'r62-wf07-timeout',
            documentGeneration: 'g1',
        });

        expect(terminations).toBe(1);
        const timeoutErrs = Array.from(preview.querySelectorAll('.typst-error.typst-timeout-error'));
        expect(timeoutErrs).toHaveLength(2);
        timeoutErrs.forEach(el => {
            expect(el.getAttribute('data-typst-failure')).toBe('timeout');
            expect(el.querySelector('.typst-error-title')?.textContent).toBe(rendererLabelsForLanguage('en').typstTimeoutError);
            expect(el.querySelector('.typst-error-guidance')?.textContent).toBe(rendererLabelsForLanguage('en').typstTimeoutGuidance);
        });
        await new Promise(r => setTimeout(r, 25));
        const recoverBtns = Array.from(preview.querySelectorAll<HTMLButtonElement>('[data-feedback-action="recover"]'));
        expect(recoverBtns).toHaveLength(2);
        recoverBtns.forEach(btn => {
            expect(btn.textContent).toMatch(/try again/i);
            btn.click();
        });
        const recoverCalls = errorFeedbackPost.mock.calls
            .map(c => c[0])
            .filter(p => p?.action === 'recover' && p?.kind === 'typst');
        expect(recoverCalls).toHaveLength(2);
        expect(recoverCalls[0].recoveryAction).toBe('retry');
        expect(recoverCalls[1].recoveryAction).toBe('retry');
        expect(recoverCalls[0].lineStart).toBe(1);
        expect(recoverCalls[1].lineStart).toBe(5);

        // Localized timeout labels exist for all 6 languages.
        for (const lang of ['en', 'zh', 'de', 'fr', 'es', 'ar'] as SupportedLanguage[]) {
            const lbl = rendererLabelsForLanguage(lang);
            expect(lbl.typstTimeoutError.length).toBeGreaterThan(0);
            expect(lbl.typstTimeoutGuidance.length).toBeGreaterThan(0);
        }

        // Control 1: Genuine Typst compile diagnostic keeps syntax guidance and `openDocument`.
        resetTypstNativeWorkerForTesting();
        setTypstStageTimeoutForTesting(5_000);
        setTypstNativeTimeoutForTesting(5_000);
        class CompileErrorTypstWorker implements TypstNativeWorkerLike {
            private listeners = new Map<string, Set<EventListener>>();
            postMessage(msg: unknown): void {
                const { id } = msg as { id: number };
                setTimeout(() => {
                    const evt = { data: { id, ok: false, errorKind: 'compile', error: 'unknown variable: foo' } } as MessageEvent;
                    this.listeners.get('message')?.forEach(fn => fn(evt));
                }, 0);
            }
            terminate(): void {}
            addEventListener(type: string, fn: EventListener): void {
                if (!this.listeners.has(type)) this.listeners.set(type, new Set());
                this.listeners.get(type)!.add(fn);
            }
            removeEventListener(type: string, fn: EventListener): void {
                this.listeners.get(type)?.delete(fn);
            }
        }
        setTypstNativeWorkerImporterForTesting(async () => ({ default: CompileErrorTypstWorker }));
        errorFeedbackPost.mockClear();
        await window.renderMarkdown('```typst\nfoo\n```', {
            context: 'app',
            isFileBacked: true,
            documentId: 'r62-wf07-compile',
            documentGeneration: 'g2',
        });
        expect(preview.querySelector('.typst-error')).not.toBeNull();
        expect(preview.querySelector('.typst-timeout-error')).toBeNull();
        await new Promise(r => setTimeout(r, 25));
        preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.click();
        const compileRecover = errorFeedbackPost.mock.calls
            .map(c => c[0])
            .find(p => p?.action === 'recover' && p?.kind === 'typst');
        expect(compileRecover?.recoveryAction).toBe('openDocument');

        // Control 2: Aborted generation stays silent (no error mounted).
        resetTypstNativeWorkerForTesting();
        setTypstNativeWorkerImporterForTesting(async () => ({ default: StalledTypstWorker }));
        preview.innerHTML = '<pre><code class="language-typst"><span class="typst-placeholder" data-typst-source="a/b"></span></code></pre>';
        const ac = new AbortController();
        setTimeout(() => ac.abort(), 15);
        await renderTypstDiagrams([preview], preview, 'app', false, () => true, () => {}, undefined, {
            signal: ac.signal,
            timeoutMs: 500,
        });
        expect(preview.querySelector('.typst-error')).toBeNull();
    });

    // W-F08 (P2): Graphviz allows cleared xlabel/headlabel/taillabel and style=invis while keeping inherited visible siblings required
    test('W-F08: Graphviz tracks per-label overrides and style=invis accurately', async () => {
        const gXlabelCleared = 'digraph { node [xlabel=<<TABLE><TR><TD><IMG SRC="x.png"/></TD></TR></TABLE>>]; a[xlabel=""]; }';
        const gHeadlabelCleared = 'digraph { edge [headlabel=<<TABLE><TR><TD><IMG SRC="x.png"/></TD></TR></TABLE>>]; a -> b [headlabel=""]; }';
        const gNodeInvis = 'digraph { a [image="x.png" style=invis]; b; a -> b }';
        const gSiblingInherits = 'digraph { node [xlabel=<<TABLE><TR><TD><IMG SRC="x.png"/></TD></TR></TABLE>>]; a[xlabel=""]; b; a -> b }';
        const gOneClearedOneActive = 'digraph { edge [headlabel=<<TABLE><TR><TD><IMG SRC="h.png"/></TD></TR></TABLE>> taillabel=<<TABLE><TR><TD><IMG SRC="t.png"/></TD></TR></TABLE>>]; a -> b [headlabel=""]; }';

        expect(analyzeGraphvizImageRefs(gXlabelCleared)).toEqual({ candidateRefs: ['x.png'], requiredRefs: [] });
        expect(analyzeGraphvizImageRefs(gHeadlabelCleared)).toEqual({ candidateRefs: ['x.png'], requiredRefs: [] });
        expect(analyzeGraphvizImageRefs(gNodeInvis)).toEqual({ candidateRefs: ['x.png'], requiredRefs: [] });
        expect(analyzeGraphvizImageRefs(gSiblingInherits)).toEqual({ candidateRefs: ['x.png'], requiredRefs: ['x.png'] });
        expect(analyzeGraphvizImageRefs(gOneClearedOneActive)).toEqual({ candidateRefs: ['h.png', 't.png'], requiredRefs: ['t.png'] });

        const preview = document.getElementById('markdown-preview')!;
        for (const [idx, dot] of [gXlabelCleared, gHeadlabelCleared, gNodeInvis].entries()) {
            await window.renderMarkdown(`\`\`\`dot\n${dot}\n\`\`\``, {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: { 'x.png': VALID_PNG_1X1 },
                documentId: `r62-wf08-${idx}`,
                documentGeneration: `g-${idx}`,
            });
            expect(preview.querySelector('.graphviz-error')).toBeNull();
            expect(preview.querySelectorAll('.graphviz-diagram svg')).toHaveLength(1);
            expect((await window.prepareExport()).status).toBe('ready');
        }

        // Visible sibling still inherits x.png and paints 1 image.
        await window.renderMarkdown(`\`\`\`dot\n${gSiblingInherits}\n\`\`\``, {
            context: 'app',
            baseUrl: '/tmp/docs',
            imageData: { 'x.png': VALID_PNG_1X1 },
            documentId: 'r62-wf08-sib',
            documentGeneration: 'g-sib',
        });
        expect(preview.querySelector('.graphviz-error')).toBeNull();
        expect(preview.querySelectorAll('.graphviz-diagram svg image')).toHaveLength(1);
        expect((await window.prepareExport()).status).toBe('ready');
    });

    // W-F09 (P2): Exact root SVG attribute parsing ignores stroke-width / data-height regardless of attribute order
    test('W-F09: Graphviz SVG dimension parser ignores suffixed attributes like stroke-width and data-height', async () => {
        const svgNarrow = '<svg xmlns="http://www.w3.org/2000/svg" stroke-width="2" data-height="4" width="260" height="20"><rect width="260" height="20" fill="blue"/></svg>';
        const svgWide = '<svg xmlns="http://www.w3.org/2000/svg" width="260" height="20" stroke-width="2" data-height="4"><rect width="260" height="20" fill="blue"/></svg>';
        const svgViewBoxOnly = '<svg xmlns="http://www.w3.org/2000/svg" stroke-width="2" viewBox="0 0 260 20"><rect width="260" height="20" fill="blue"/></svg>';
        const toB64 = (s: string) => `data:image/svg+xml;base64,${Buffer.from(s, 'utf8').toString('base64')}`;

        const preview = document.getElementById('markdown-preview')!;
        const captured: Array<Array<{ path: string; width: string; height: string }>> = [];
        preview.innerHTML = '<pre class="hljs"><code class="language-dot">digraph { a [image="narrow.svg" label="" shape=none]; b [image="wide.svg" label="" shape=none]; c [image="vb.svg" label="" shape=none]; }</code></pre>';
        const map: Record<string, string> = {
            'narrow.svg': toB64(svgNarrow),
            'wide.svg': toB64(svgWide),
            'vb.svg': toB64(svgViewBoxOnly),
        };
        await renderGraphvizDiagrams([preview], () => true, () => {}, preview, false, undefined, {
            resolveImage: src => ({ resolved: map[src] ?? src, isSupported: true }),
            dotExecutor: (_s, _f, opts) => {
                captured.push(opts?.images ?? []);
                return '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="80"><image href="narrow.svg"/><image href="wide.svg"/><image href="vb.svg"/></svg>';
            },
        });
        expect(captured[0]).toEqual([
            { path: 'narrow.svg', width: '260px', height: '20px' },
            { path: 'wide.svg', width: '260px', height: '20px' },
            { path: 'vb.svg', width: '260px', height: '20px' },
        ]);

        // Real WASM layout equality for narrow.svg vs wide.svg
        await window.renderMarkdown(
            '```dot\ndigraph { a [image="narrow.svg" label="" shape=none]; b [image="wide.svg" label="" shape=none]; }\n```',
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                imageData: { 'narrow.svg': toB64(svgNarrow), 'wide.svg': toB64(svgWide) },
                documentId: 'r62-wf09-wasm',
                documentGeneration: 'g1',
            }
        );
        const imgs = Array.from(preview.querySelectorAll('.graphviz-diagram svg image'));
        expect(imgs).toHaveLength(2);
        expect(parseSVGLengthPx(imgs[0].getAttribute('width'))).toBeCloseTo(parseSVGLengthPx(imgs[1].getAttribute('width'))!, 2);
        expect(parseSVGLengthPx(imgs[0].getAttribute('height'))).toBeCloseTo(parseSVGLengthPx(imgs[1].getAttribute('height'))!, 2);
    });

    // W-F10 (P2): Find decodes percent-encoded local SVG <use href> once without double-decoding
    test('W-F10: Find matches text via percent-encoded local SVG <use> fragments without double decoding', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const engine = new SearchEngine();

        const encodedSvg = '<svg width="100" height="40"><defs><text id="区">Berlin</text><text id="unused">Berlin</text></defs><use y="20" href="#%E5%8C%BA"/></svg>';
        await window.renderMarkdown(encodedSvg, { context: 'app', documentId: 'r62-wf10-enc' });
        expect(engine.search('Berlin', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);

        const literalSvg = '<svg width="100" height="40"><defs><text id="区">Berlin</text></defs><use y="20" href="#区"/></svg>';
        await window.renderMarkdown(literalSvg, { context: 'app', documentId: 'r62-wf10-lit' });
        expect(engine.search('Berlin', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);

        const percentLiteralSvg = '<svg width="100" height="40"><defs><text id="a%b">Munich</text><text id="a%25b">Wrong</text></defs><use y="20" href="#a%25b"/></svg>';
        await window.renderMarkdown(percentLiteralSvg, { context: 'app', documentId: 'r62-wf10-pct' });
        expect(engine.search('Munich', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(1);
        expect(engine.search('Wrong', { caseSensitive: false, wholeWord: false, useRegex: false }, { scroll: false })).toBe(0);
    });

    // W-F11 (P3): Copy as Markdown preserves explicit table column alignments when DOM conversion resolves reference links
    test('W-F11: Copy as Markdown retains left, center, and right header alignments alongside resolved reference links', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const md = [
            '| Left | Key | Value | Default |',
            '|:---|:---:|----:|---|',
            '| a | [docs][d] | 123 | plain |',
            '',
            '[d]: path/to/doc.md',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'markdown', documentId: 'r62-wf11' });
        const table = preview.querySelector('table')!;
        const range = document.createRange();
        range.selectNode(table);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        const copied = copyMarkdownFromSelection(preview);
        expect(copied).toContain('[docs](path/to/doc.md)');

        await window.renderMarkdown(copied, { context: 'app', documentId: 'r62-wf11-rt' });
        const ths = Array.from(preview.querySelectorAll<HTMLTableCellElement>('thead th'));
        expect(ths.map(th => th.style.textAlign)).toEqual(['left', 'center', 'right', '']);
        expect(preview.querySelector('tbody a')?.getAttribute('href')).toBe('path/to/doc.md');
    });

    // W-F12 (P3): Large footnote selections build an O(log K) interval index instead of scanning every span per block/definition
    test('W-F12: Footnote span reads scale linearly (not quadratically) when doubling N footnotes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const measureReads = async (n: number): Promise<{ startReads: number; nestedReads: number }> => {
            const body = Array.from({ length: n }, (_, i) => `Body ${i + 1}[^x${i + 1}]`).join('\n\n');
            const defs = Array.from({ length: n }, (_, i) => `[^x${i + 1}]: Description ${i + 1}`).join('\n\n');
            const md = `${body}\n\n${defs}`;
            await window.renderMarkdown(md, { context: 'app', documentId: `r62-wf12-${n}` });

            let startReads = 0;
            let nestedReads = 0;
            const totalBodyLines = 2 * n;
            const wrappedSpans: RelocatedFootnoteSpan[] = Array.from({ length: n }, (_, i) => {
                const line = totalBodyLines + 1 + 2 * i;
                return {
                    get start() { startReads++; return line; },
                    get end() { return line; },
                    get nestedInContainer() { nestedReads++; return false; },
                };
            });
            rememberRenderedSource(preview, md, 0, false, true, wrappedSpans);
            const range = selectAllInRoot(preview);
            const copied = selectedContent(preview, range, 'markdown')!;
            expect(copied).toContain(`[^x${n}]: Description ${n}`);
            return { startReads, nestedReads };
        };

        const r50 = await measureReads(50);
        const r100 = await measureReads(100);
        // Strictly linear: each parser span is read once to build the merged interval index.
        expect(r50.startReads).toBe(50);
        expect(r100.startReads).toBe(100);
        expect(r50.nestedReads).toBe(50);
        expect(r100.nestedReads).toBe(100);
    });

    // Cross-wave Swift<->JS contracts for Q-F02, Q-F05, and H-F03
    test('Swift<->JS reading hooks: restoreLegacyScrollOffset marks scroll automatic and yields to user scroll; bindReadingDocumentIdentityWithResult reports preservedUserViewport', async () => {
        jest.useFakeTimers();
        const preview = document.getElementById('markdown-preview')!;
        const longDoc = Array.from({ length: 40 }, (_, i) => `Paragraph ${i + 1}`).join('\n\n');

        // 1. Q-F02: restoreLegacyScrollOffset tags scroll as automatic so debounced save carries automatic: true
        await window.renderMarkdown(longDoc, {
            context: 'quicklook',
            documentId: 'doc-qf02',
            documentGeneration: 'gen-qf02',
        });
        readingJourneyPost.mockClear();
        const legacyRes = restoreLegacyScrollOffset(600, 'gen-qf02');
        expect(legacyRes).toEqual({ applied: true, skippedUserInput: false });
        expect(window.scrollY).toBe(600);
        window.dispatchEvent(new Event('scroll'));
        jest.advanceTimersByTime(250);
        const saveCalls = readingJourneyPost.mock.calls.map(c => c[0]).filter(p => p?.action === 'save');
        expect(saveCalls.length).toBeGreaterThanOrEqual(1);
        expect(saveCalls.every(p => p.automatic === true)).toBe(true);

        // 2. Q-F05: Real user scroll at 20 ms (before 200 ms debounce) cancels pending legacy scroll fallback
        await window.renderMarkdown(longDoc, {
            context: 'quicklook',
            documentId: 'doc-qf05',
            documentGeneration: 'gen-qf05',
        });
        (window as { scrollY: number }).scrollY = 250;
        window.dispatchEvent(new Event('scroll'));
        jest.advanceTimersByTime(80); // 100 ms mark, BEFORE 200 ms save debounce fires!
        const skippedRes = restoreLegacyScrollOffset(900, 'gen-qf05');
        expect(skippedRes).toEqual({ applied: false, skippedUserInput: true });
        expect(window.scrollY).toBe(250);

        // 3. H-F03: bindReadingDocumentIdentityWithResult & restoreReadingStateWithResult report preservedUserViewport
        await window.renderMarkdown(longDoc, {
            context: 'app',
            documentGeneration: 'gen-hf03',
        });
        (window as { scrollY: number }).scrollY = 480;
        window.dispatchEvent(new Event('scroll'));
        jest.advanceTimersByTime(250);
        const savedSnap = { id: '', hash: '', index: 0, top: 0, scrollY: 0, zoom: 1, mode: 'preview' as const };
        const bindRes = window.bindReadingDocumentIdentityWithResult('doc-hf03', 'gen-hf03', savedSnap);
        expect(bindRes).toEqual({
            bound: true,
            restoredPosition: false,
            appliedZoom: true,
            preservedUserViewport: true,
        });
        expect(window.scrollY).toBe(480);

        const deferredRes = restoreReadingStateWithResult(savedSnap, { preserveUserViewport: true });
        expect(deferredRes.restoredPosition).toBe(false);
        expect(deferredRes.preservedUserViewport).toBe(true);
        expect(window.scrollY).toBe(480);
    });
});
