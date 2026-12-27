import '../src/index';
import { transpileTypstToLatex, renderTypstBlock } from '../src/typst-renderer';
import { selectedContent, copySelectionWithFormat } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { exportDocumentHTML } from '../src/html-export';
import { rendererLabelsForLanguage, type SupportedLanguage } from '../src/renderer-strings';
import { findSourceLineTarget } from '../src/position-navigation';
import { extractVisibleHeadingText } from '../src/reading-status';

describe('Codex Round 38 Web Renderer Regressions (WR-01..WR-14)', () => {
    beforeEach(() => {
        document.body.innerHTML = '<div id="markdown-preview"></div>';
        document.documentElement.removeAttribute('data-context');
        document.documentElement.removeAttribute('data-file-backed');
        window.__fluxLang = 'en';
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
            },
        };
    });

    test('WR-01: numeric coefficient before Typst delimiter calls (2norm(x), 2abs(x), x^2norm(y)) preserves delimiters while identifiers stay identifiers', async () => {
        const twoNorm = transpileTypstToLatex('2norm(x)');
        const twoSpaceNorm = transpileTypstToLatex('2 norm(x)');
        expect(twoNorm).toBe(twoSpaceNorm);
        expect(twoNorm).toContain('\\lVert');
        expect(twoNorm).toContain('\\rVert');

        const twoAbs = transpileTypstToLatex('2abs(x)');
        expect(twoAbs).toContain('\\lvert');
        expect(twoAbs).toContain('\\rvert');

        const powNorm = transpileTypstToLatex('x^2norm(y)');
        expect(powNorm).toContain('x^2');
        expect(powNorm).toContain('\\lVert');

        // Controls: alphanumeric identifiers still do not split, subscript `_` still splits.
        expect(transpileTypstToLatex('xnorm(y)')).not.toContain('\\lVert');
        expect(transpileTypstToLatex('x2norm(y)')).not.toContain('\\lVert');
        expect(transpileTypstToLatex('x_norm(y)')).toContain('\\lVert');

        // End-to-end Quick Look & Finder render check
        for (const ctx of ['quicklook', 'finder'] as const) {
            const html = await renderTypstBlock('2norm(x)', ctx, document.getElementById('markdown-preview')!);
            expect(html).not.toContain('typst-error');
            expect(html).toContain('‖');
        }
    });

    test('WR-02: Copy as Markdown escapes literal pipes in GFM table text and inline code spans across DOM conversion', async () => {
        const md = [
            '| Column | Value |',
            '| --- | --- |',
            '| a\\|b | [link][a] |',
            '| `c\\|d` | [link][a] |',
            '',
            '[a]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'markdown' });
        const root = document.getElementById('markdown-preview')!;
        const table = root.querySelector('table')!;
        const range = document.createRange();
        range.selectNode(table);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        let copied = '';
        const evt = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
        Object.defineProperty(evt, 'clipboardData', {
            value: { setData: (_t: string, v: string) => { copied = v; } },
        });
        expect(copySelectionWithFormat(evt, root, 'markdown')).toBe(true);
        expect(copied).toContain('a\\|b');
        expect(copied).toContain('`c\\|d`');
        expect(copied).toContain('[link](https://example.org)');

        // Round-trip the exact clipboard Markdown and verify cells & link survived intact!
        await window.renderMarkdown(copied, { context: 'app' });
        const rtRows = Array.from(document.querySelectorAll('#markdown-preview tbody tr'));
        expect(rtRows).toHaveLength(2);
        expect(rtRows[0].children[0].textContent).toBe('a|b');
        expect(rtRows[0].children[1].querySelector('a')?.getAttribute('href')).toBe('https://example.org');
        expect(rtRows[1].children[0].querySelector('code')?.textContent).toBe('c|d');
        expect(rtRows[1].children[1].querySelector('a')?.getAttribute('href')).toBe('https://example.org');
    });

    test('WR-03: mathSyntax and mathOutput display localized guidance across all 6 languages with disclosure, same incident on Report, and unblock export when fixed', async () => {
        const langs: SupportedLanguage[] = ['en', 'zh', 'de', 'fr', 'es', 'ar'];
        for (const lang of langs) {
            const feedback = jest.fn();
            window.__fluxLang = lang;
            window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };
            await window.renderMarkdown('Example $\\unknownCommand{x}$ and $\\frac{1}{2$ followed by \\eqref{absent}.', {
                context: 'app',
                documentGeneration: `wr03-${lang}`,
            });
            const lbl = rendererLabelsForLanguage(lang);
            const root = document.getElementById('markdown-preview')!;
            const syntaxNode = root.querySelector<HTMLElement>('[data-math-failure="syntax"]')!;
            const outputNode = root.querySelector<HTMLElement>('[data-math-failure="output"]')!;
            expect(syntaxNode).not.toBeNull();
            expect(outputNode).not.toBeNull();

            const syntaxRegion = syntaxNode.closest('.error-feedback-region')!;
            const outputRegion = outputNode.closest('.error-feedback-region')!;
            expect(syntaxRegion.querySelector('.error-feedback-hint')?.textContent).toContain(lbl.mathSyntaxGuidance);
            expect(outputRegion.querySelector('.error-feedback-hint')?.textContent).toContain(lbl.mathOutputGuidance);
            // Raw MathJax diagnostic sits behind `<details>` disclosure rather than replacing guidance!
            const syntaxDetails = syntaxRegion.querySelector('details.error-feedback-details');
            expect(syntaxDetails).not.toBeNull();
            expect(syntaxDetails?.hasAttribute('open')).toBe(false);
            expect(syntaxDetails?.querySelector('summary')?.textContent).toBe(lbl.technicalDetails);
            expect(syntaxDetails?.querySelector('pre')?.textContent).toMatch(/unknownCommand|Undefined/i);

            // Recovery & Report share the exact recorded incident ID!
            const syntaxRecords = feedback.mock.calls
                .map(c => c[0])
                .filter(m => m?.action === 'record' && m?.reason === 'mathSyntax');
            expect(syntaxRecords).toHaveLength(1);
            syntaxRegion.querySelector<HTMLButtonElement>('[data-feedback-action="report"]')!.click();
            const reportCalls = feedback.mock.calls.map(c => c[0]).filter(m => m?.action === 'report');
            expect(reportCalls[reportCalls.length - 1].id).toBe(syntaxRecords[0].id);

            const exportCheck = await window.prepareExport!();
            expect(exportCheck.status).toBe('mathematics');
        }

        // Correcting the formula unblocks export cleanly.
        window.__fluxLang = 'en';
        await window.renderMarkdown('Fixed $x^2 + 1$ and $\\frac{1}{2}$.', {
            context: 'app',
            documentGeneration: 'wr03-fixed',
        });
        const okExport = await window.prepareExport!();
        expect(okExport.status).toBe('ready');
    });

    test('WR-05: SVG recovery button posts chooseImageFolder in BOTH failure orders and reverts cleanly to local retry on load', async () => {
        for (const order of ['remote-first', 'local-first'] as const) {
            const feedback = jest.fn();
            window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };
            await window.renderMarkdown(
                '<svg id="svg-wr05"><image id="img-remote" href="https://example.invalid/a.png"/><image id="img-local" href="pic.png"/></svg>',
                { context: 'app', baseUrl: '/docs', canChooseImageFolder: true, documentGeneration: `wr05-${order}` }
            );
            const outer = document.getElementById('svg-wr05')!;
            const remote = document.getElementById('img-remote')!;
            const local = document.getElementById('img-local')!;
            if (order === 'remote-first') {
                remote.dispatchEvent(new Event('error'));
                await new Promise(r => setTimeout(r, 10));
                local.dispatchEvent(new Event('error'));
                await new Promise(r => setTimeout(r, 10));
            } else {
                local.dispatchEvent(new Event('error'));
                await new Promise(r => setTimeout(r, 10));
                remote.dispatchEvent(new Event('error'));
                await new Promise(r => setTimeout(r, 10));
            }
            const region = outer.closest('.error-feedback-region')!;
            expect(region.querySelectorAll('.error-feedback-controls')).toHaveLength(1);
            const btn = region.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
            expect(btn.dataset.recoveryMode).toBe('native');
            btn.click();
            const recoverPayloads = feedback.mock.calls.map(c => c[0]).filter(m => m?.action === 'recover');
            expect(recoverPayloads).toHaveLength(1);
            expect(recoverPayloads[0].recoveryAction).toBe('chooseImageFolder');
            // Recorded incident for that exact ID also carried `recoveryAction: 'chooseImageFolder'`!
            const matchingRecord = feedback.mock.calls
                .map(c => c[0])
                .find(m => m?.action === 'record' && m?.id === recoverPayloads[0].id);
            expect(matchingRecord?.recoveryAction).toBe('chooseImageFolder');

            // Local recovery reverts to remote local retry without posting native chooseImageFolder!
            local.dispatchEvent(new Event('load'));
            await new Promise(r => setTimeout(r, 10));
            const retryBtn = outer.closest('.error-feedback-region')!.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
            expect(retryBtn.dataset.recoveryMode).toBe('retry-remote');
            retryBtn.click();
            expect(feedback.mock.calls.map(c => c[0]).filter(m => m?.action === 'recover')).toHaveLength(1);
        }
    });

    test('WR-06: authored <div class="mermaid"> with MathJax or authored SVG is never wrapped or resized by Mermaid layout or HTML export', async () => {
        for (const enableMermaid of [false, true]) {
            const md = [
                '<div class="mermaid">',
                '',
                'Prose $x+1$ here.',
                '',
                '<svg id="authored-svg" width="100" height="50" viewBox="0 0 800 400"><rect width="800" height="400"/></svg>',
                '',
                '</div>',
            ].join('\n');
            await window.renderMarkdown(md, { context: 'app', enableMermaid });
            const root = document.getElementById('markdown-preview')!;
            expect(root.querySelector('.mermaid-viewport')).toBeNull();
            expect(root.querySelector('.mermaid-tools')).toBeNull();
            const mathSvg = root.querySelector('mjx-container svg') as SVGSVGElement | null;
            expect(mathSvg).not.toBeNull();
            expect(mathSvg!.style.width).not.toMatch(/px$/);
            const authoredSvg = document.getElementById('authored-svg') as SVGSVGElement | null;
            expect(authoredSvg).not.toBeNull();
            expect(authoredSvg!.style.width).toBe('');

            const exportedHtml = exportDocumentHTML();
            expect(exportedHtml).not.toContain('width: 800px');
            expect(exportedHtml).not.toContain('mermaid-viewport');
        }
    });

    test('WR-07: inline MathML preserves original source spelling, CRLF, Find match, and exact line range', async () => {
        const md = "First line\r\nwith <math><mi mathvariant='bold'>&#x78;</mi></math>\r\nthen <math><mi>z</mi></math>.";
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'wr07-ok' });
        const root = document.getElementById('markdown-preview')!;
        const holders = Array.from(root.querySelectorAll<HTMLElement>('.flux-math-source'));
        expect(holders).toHaveLength(2);
        const r1 = document.createRange();
        r1.selectNode(holders[0]);
        expect(selectedContent(root, r1, 'markdown')).toBe("<math><mi mathvariant='bold'>&#x78;</mi></math>");

        // Inline MathML blocked resource on line 2 reports exact line 2 (not paragraph 1-3)!
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };
        await window.renderMarkdown('First line\nwith <math><mglyph src="x.png"/></math>\nthen <math><mi>z</mi></math>.', {
            context: 'app',
            documentGeneration: 'wr07-err',
        });
        const blockedRecord = feedback.mock.calls
            .map(c => c[0])
            .find(m => m?.action === 'record' && m?.kind === 'math' && m?.reason === 'resourceUnavailable');
        expect(blockedRecord).toEqual(expect.objectContaining({ lineStart: 2, lineEnd: 2 }));
    });

    test('WR-08: earlier MathML survives document byte budget while trailing TeX receives document-limit notice', async () => {
        const payload = 'y%' + 'a'.repeat(65533); // 65,535 bytes + LF = 65,536 bytes each
        const fences = Array.from({ length: 32 }, () => '```math\n' + payload + '\n```').join('\n\n');
        const md = '<math>\n<mi>x</mi>\n</math>\n\n' + fences + '\n';
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'wr08-budget' });
        const root = document.getElementById('markdown-preview')!;
        const mathNodes = Array.from(root.querySelectorAll<HTMLElement>('.flux-math-source'));
        expect(mathNodes.length).toBe(33);
        // First MathML (lines 1-3) MUST survive rendered!
        expect(mathNodes[0].classList.contains('math-error')).toBe(false);
        expect(mathNodes[0].getAttribute('data-math-limit-kind')).toBeNull();
        // Final TeX fence MUST receive the document-limit degradation!
        const last = mathNodes[mathNodes.length - 1];
        expect(last.classList.contains('math-error')).toBe(true);
        expect(last.getAttribute('data-math-limit-kind')).toBe('document');
    });

    test('WR-09: copying a list item starting with display math does not duplicate list markers', async () => {
        for (const md of [
            '- $$\n  x+y\n  $$\n- next',
            '1. $$\n   x+y\n   $$\n2. next',
            '- $$\n  x+y\n  $$\n- [ref][r]\n\n[r]: https://example.org',
        ]) {
            await window.renderMarkdown(md, { context: 'app' });
            const root = document.getElementById('markdown-preview')!;
            const firstLi = root.querySelector('li')!;
            const range = document.createRange();
            range.selectNodeContents(firstLi);
            const copied = selectedContent(root, range, 'markdown') || '';
            expect(copied).not.toMatch(/^-\s+-\s+\$\$/m);
            expect(copied).not.toMatch(/^1\.\s+1\.\s+\$\$/m);

            // Re-render copied list and check single list depth!
            await window.renderMarkdown(copied, { context: 'app' });
            expect(document.querySelectorAll('#markdown-preview li li')).toHaveLength(0);
            expect(document.querySelector('#markdown-preview .flux-math-source')).not.toBeNull();
        }
    });

    test('WR-10: blank-line navigation after unordered, ordered, and definition lists lands on the following block', async () => {
        const cases: Array<{ md: string; blankLine: number; expectedTag: string; expectedText: string }> = [
            { md: '- one\n- two\n\nNext paragraph', blankLine: 3, expectedTag: 'P', expectedText: 'Next paragraph' },
            { md: '1. one\n2. two\n\n\nAfter two blanks', blankLine: 4, expectedTag: 'P', expectedText: 'After two blanks' },
            { md: 'Term\n: def\n\nAfter deflist', blankLine: 3, expectedTag: 'P', expectedText: 'After deflist' },
        ];
        for (const tc of cases) {
            await window.renderMarkdown(tc.md, { context: 'app' });
            const root = document.getElementById('markdown-preview')!;
            const target = findSourceLineTarget(root, tc.blankLine);
            expect(target?.tagName).toBe(tc.expectedTag);
            expect(target?.textContent?.trim()).toBe(tc.expectedText);
        }
    });

    test('WR-11: adjacent multi-root HTML siblings have accurate navigable lines without raw whole-block copy leak', async () => {
        await window.renderMarkdown('<div>Red</div>\n<div>Green</div>\n\nAfter', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const t1 = findSourceLineTarget(root, 1);
        const t2 = findSourceLineTarget(root, 2);
        expect(t1?.textContent?.trim()).toBe('Red');
        expect(t2?.textContent?.trim()).toBe('Green');

        // Selecting only the second sibling copies only Green, never Red!
        const range = document.createRange();
        range.selectNode(t2!);
        const mdCopy = selectedContent(root, range, 'markdown') || '';
        expect(mdCopy).toContain('Green');
        expect(mdCopy).not.toContain('Red');

        // Without a trailing paragraph, both lines still resolve accurately.
        await window.renderMarkdown('<div>Red</div>\n<div>Green</div>', { context: 'app' });
        expect(findSourceLineTarget(root, 1)?.textContent?.trim()).toBe('Red');
        expect(findSourceLineTarget(root, 2)?.textContent?.trim()).toBe('Green');
    });

    test('WR-12: plain-text copy preserves visible direct table caption while respecting hidden captions, row-only selection, and nested tables', async () => {
        const md = '<table><caption>Scores</caption><tr><th>Name</th><th>Points</th></tr><tr><td>Ada</td><td>5</td></tr></table>';
        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'plain-text' });
        const root = document.getElementById('markdown-preview')!;
        const table = root.querySelector('table')!;
        expect(blockPlainText(table)).toBe('Scores\nName\tPoints\nAda\t5');

        // Full table selection via copySelectionWithFormat includes caption.
        const fullRange = document.createRange();
        fullRange.selectNode(table);
        expect(selectedContent(root, fullRange, 'plain')).toBe('Scores\nName\tPoints\nAda\t5');

        // Row-only selection omits unselected caption.
        const rowRange = document.createRange();
        rowRange.selectNode(table.querySelectorAll('tr')[1]);
        expect(selectedContent(root, rowRange, 'plain')).toBe('Ada\t5');

        // Hidden caption is omitted.
        const hiddenDiv = document.createElement('div');
        hiddenDiv.innerHTML = '<table><caption hidden>Secret</caption><tr><td>A</td></tr></table>';
        expect(blockPlainText(hiddenDiv.querySelector('table')!)).toBe('A');

        // Nested table caption stays with inner table and is not hoisted onto outer table.
        const nestedDiv = document.createElement('div');
        nestedDiv.innerHTML = '<table><tr><td><table><caption>Inner</caption><tr><td>X</td></tr></table></td></tr></table>';
        expect(blockPlainText(nestedDiv.querySelector('table')!)).toBe('Inner\nX');
    });

    test('WR-14: heading <br> emits a collapsible space in Contents and ReadingStatus without adding spaces for inline formatting', async () => {
        await window.renderMarkdown('# First<br>Second\n\nText\n\n## **Bold**Join', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const h1 = root.querySelector('h1')!;
        const h2 = root.querySelector('h2')!;
        expect(extractVisibleHeadingText(h1)).toBe('First Second');
        expect(extractVisibleHeadingText(h2)).toBe('BoldJoin');
        const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('#toc-drawer a, .toc-item a'));
        if (tocLinks.length > 0) {
            expect(tocLinks[0].textContent?.trim()).toBe('First Second');
        }
    });
});
