import '../src/index';
import { selectedContent, copySelectionWithFormat } from '../src/selection-content';
import { originalMathSource } from '../src/math-source-store';
import { rendererLabelsForLanguage, type SupportedLanguage } from '../src/renderer-strings';
import { resolveTSVSourceLineSpan } from '../src/position-navigation';

describe('Codex Round 39 Web Renderer Regressions (F-01..F-12)', () => {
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

    test('F-01: Quick Look progressive preview still runs MathJax and enforces 64 KB input limits on inline MathML', async () => {
        const prefix = 'a'.repeat(401_000);
        const normalDoc = `${prefix}\n\nLast <math><mi>q</mi></math>`;
        await window.renderMarkdown(normalDoc, {
            context: 'quicklook',
            showCopyButtons: true,
        });
        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('[data-flux-mathml-idx]')).toBeNull();
        expect(root.querySelectorAll('mjx-container').length).toBeGreaterThanOrEqual(1);
        expect(root.querySelectorAll('.block-copy-tools').length).toBeGreaterThanOrEqual(1);

        // Oversized inline MathML (> 65536 bytes) must hit MATH_LIMITS and block export!
        const oversizedDoc = `${prefix}\n\nLast <math><mi>${'q'.repeat(65_537)}</mi></math>`;
        await window.renderMarkdown(oversizedDoc, {
            context: 'quicklook',
            showCopyButtons: true,
        });
        const errEl = root.querySelector('[data-math-failure="input-limit"]');
        expect(errEl).not.toBeNull();
        const exportState = await window.prepareExport();
        expect(exportState.status).toBe('mathematics');
    });

    test('F-02: Nested blockquote inside GitHub alert preserves alert containment and copies closing text once', async () => {
        const md = [
            '> [!NOTE]',
            '> Example',
            '>',
            '> > cited text',
            '>',
            '> closing statement',
            '',
            'Outside.',
        ].join('\n');
        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'markdown' });
        const root = document.getElementById('markdown-preview')!;
        const alert = root.querySelector('.markdown-alert-note')!;
        expect(alert).not.toBeNull();
        expect(alert.textContent).toContain('cited text');
        expect(alert.textContent).toContain('closing statement');
        // Closing statement must NOT escape into a sibling paragraph outside the alert!
        const directParagraphs = Array.from(root.children).filter(el => el.tagName === 'P');
        expect(directParagraphs.map(p => p.textContent?.trim())).toEqual(['Outside.']);

        // Selecting just the alert copies its exact source once; selecting whole doc copies closing statement once!
        const rAlert = document.createRange();
        rAlert.selectNodeContents(alert);
        const alertCopy = selectedContent(root, rAlert, 'markdown')!;
        expect(alertCopy).toContain('> closing statement');
        expect(alertCopy).not.toContain('Outside.');

        const rAll = document.createRange();
        rAll.selectNodeContents(root);
        const allCopy = selectedContent(root, rAll, 'markdown')!;
        expect(allCopy.match(/closing statement/g)?.length).toBe(1);
        expect(allCopy).toContain('Outside.');

        // Two levels of nested blockquotes inside an alert also stay contained.
        const deepMd = [
            '> [!TIP]',
            '> Outer',
            '> > Level 1',
            '> > > Level 2',
            '>',
            '> Tail inside tip',
            '',
            'After tip.',
        ].join('\n');
        await window.renderMarkdown(deepMd, { context: 'app' });
        const tipAlert = root.querySelector('.markdown-alert-tip')!;
        expect(tipAlert.textContent).toContain('Level 2');
        expect(tipAlert.textContent).toContain('Tail inside tip');
        const exported = await window.exportHTMLPackage();
        expect(exported.html).toContain('Tail inside tip');
    });

    test('F-03: Markdown copy preserves superscript and subscript semantics across DOM conversion', async () => {
        const md = 'Dose 10^3^ units of H~2~O [guide][g].\n\n[g]: https://example.com';
        await window.renderMarkdown(md, { context: 'app', defaultCopyFormat: 'markdown' });
        const root = document.getElementById('markdown-preview')!;
        const p = root.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);

        let copied = '';
        const event = new Event('copy', { bubbles: true, cancelable: true }) as ClipboardEvent;
        Object.defineProperty(event, 'clipboardData', {
            value: { setData: (_type: string, data: string) => { copied = data; } },
        });
        expect(copySelectionWithFormat(event, root, 'markdown')).toBe(true);
        expect(copied).toContain('10^3^');
        expect(copied).toContain('H~2~O');
        expect(copied).toContain('[guide](https://example.com)');
        expect(copied).not.toContain('103');

        // Re-render copied Markdown and confirm semantic <sup> and <sub> survive!
        await window.renderMarkdown(copied, { context: 'app' });
        expect(root.querySelector('sup')?.textContent).toBe('3');
        expect(root.querySelector('sub')?.textContent).toBe('2');

        // Whitespace inside <sup> falls back safely to inline HTML <sup>.
        await window.renderMarkdown('Note <sup>a b</sup> and [guide][g].\n\n[g]: https://example.com', { context: 'app' });
        const p2 = root.querySelector('p')!;
        const r2 = document.createRange();
        r2.selectNodeContents(p2);
        const md2 = selectedContent(root, r2, 'markdown')!;
        expect(md2).toContain('<sup>a b</sup>');
        expect(md2).toContain('[guide](https://example.com)');
    });

    test('F-04: Standalone SVG image load events and resizes avoid quadratic DOMParser reparses', async () => {
        const count = 8;
        const lines: string[] = [];
        const imageData: Record<string, string> = {};
        for (let i = 0; i < count; i++) {
            const name = `fig${i}.svg`;
            lines.push(`![fig${i}](${name})`);
            const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><rect width="120" height="60"/><text>${i}</text></svg>`;
            imageData[name] = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
        }
        const origParse = DOMParser.prototype.parseFromString;
        let svgParses = 0;
        const spy = jest.spyOn(DOMParser.prototype, 'parseFromString').mockImplementation(function (
            this: DOMParser,
            str: string,
            type: DOMParserSupportedType
        ) {
            if (type === 'image/svg+xml') svgParses++;
            return origParse.call(this, str, type);
        });
        try {
            await window.renderMarkdown(lines.join('\n\n'), {
                context: 'quicklook',
                imageData,
            });
            const root = document.getElementById('markdown-preview')!;
            const imgs = Array.from(root.querySelectorAll<HTMLImageElement>('img.svg-image'));
            expect(imgs.length).toBe(count);
            const parsesAfterMount = svgParses;
            expect(parsesAfterMount).toBeLessThanOrEqual(count * 2);

            // Dispatch load on every SVG image -> linear (0 extra XML parses because source unchanged!)
            svgParses = 0;
            for (const img of imgs) {
                Object.defineProperty(img, 'naturalWidth', { value: 120, configurable: true });
                Object.defineProperty(img, 'naturalHeight', { value: 60, configurable: true });
                img.dispatchEvent(new Event('load'));
            }
            expect(svgParses).toBe(0);

            // Window resize -> 0 extra XML parses!
            window.dispatchEvent(new Event('resize'));
            expect(svgParses).toBe(0);

            // Changing one image's src invalidates its cache entry and reparses ONLY that image (1 parse)!
            const changedSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="80" viewBox="0 0 200 80"><circle r="20"/></svg>';
            imgs[0].setAttribute('src', `data:image/svg+xml;charset=utf-8,${encodeURIComponent(changedSvg)}`);
            imgs[0].dispatchEvent(new Event('load'));
            expect(svgParses).toBe(1);
        } finally {
            spy.mockRestore();
        }
    });

    test('F-05: Theme switch leaves authored <div class="mermaid"><svg> untouched without adding Mermaid controls or width overrides', async () => {
        const md = '<div class="mermaid"><svg width="100" height="50" viewBox="0 0 800 400"><rect width="800" height="400"/></svg></div>';
        await window.renderMarkdown(md, { context: 'app', theme: 'light' });
        const root = document.getElementById('markdown-preview')!;
        expect(root.querySelector('.mermaid-viewport')).toBeNull();
        expect(root.querySelector('.mermaid-tools')).toBeNull();

        window.updateTheme('dark');
        await new Promise(resolve => setTimeout(resolve, 20));
        expect(root.querySelector('.mermaid-viewport')).toBeNull();
        expect(root.querySelector('.mermaid-tools')).toBeNull();
        const svg = root.querySelector('svg')!;
        expect(svg.style.width).toBe('');

        const exported = await window.exportHTMLPackage();
        expect(exported.html).not.toContain('mermaid-viewport');
        expect(exported.html).not.toContain('mermaid-tools');
    });

    test('F-06: Unused embedded data: fallback src does not misclassify ambiguous mixed srcset image failure as embedded', async () => {
        const tinyGif = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';
        const md = `<img src="${tinyGif}" srcset="a.png 1x, https://example.org/hi.png 2x" alt="mixed">`;
        await window.renderMarkdown(md, {
            context: 'app',
            canChooseImageFolder: true,
            baseUrl: 'file:///tmp/doc.md',
        });
        const root = document.getElementById('markdown-preview')!;
        const img = root.querySelector('img')!;
        Object.defineProperty(img, 'currentSrc', { value: '', configurable: true });
        img.dispatchEvent(new Event('error'));

        expect(img.dataset.imageProvenance).toBe('unknown');
        expect(img.dataset.chooseImageFolder).toBeUndefined();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('image');
        if (prep.status === 'image') {
            expect(prep.imageCategory).toBe('mixed');
            expect(prep.canChooseImageFolder).toBe(false);
        }

        // Positive control: a genuinely embedded data: image with no srcset still classifies as embedded!
        await window.renderMarkdown(`<img src="${tinyGif}" alt="emb">`, { context: 'app' });
        const embImg = root.querySelector('img')!;
        Object.defineProperty(embImg, 'currentSrc', { value: tinyGif, configurable: true });
        embImg.dispatchEvent(new Event('error'));
        expect(embImg.dataset.imageProvenance).toBe('embedded');
        const embPrep = await window.prepareExport();
        expect(embPrep.status).toBe('image');
        if (embPrep.status === 'image') {
            expect(embPrep.imageCategory).toBe('embedded');
        }
    });

    test('F-07: Copy as Markdown preserves author custom alert title while omitting default generated title and icons', async () => {
        const customMd = [
            '> [!CAUTION] Archive the originals first',
            '> See [procedure][ref].',
            '',
            '[ref]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(customMd, { context: 'app', defaultCopyFormat: 'markdown' });
        const root = document.getElementById('markdown-preview')!;
        const alert = root.querySelector('.markdown-alert-caution')!;
        const range = document.createRange();
        range.selectNodeContents(alert);
        const copied = selectedContent(root, range, 'markdown')!;
        expect(copied).toBe('> [!CAUTION] Archive the originals first\n> See [procedure](https://example.org).');

        // Control: default alert (no custom title) omits generated "Caution" heading text!
        const defaultMd = [
            '> [!CAUTION]',
            '> See [procedure][ref].',
            '',
            '[ref]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(defaultMd, { context: 'app', defaultCopyFormat: 'markdown' });
        const alert2 = root.querySelector('.markdown-alert-caution')!;
        const r2 = document.createRange();
        r2.selectNodeContents(alert2);
        const copied2 = selectedContent(root, r2, 'markdown')!;
        expect(copied2).toBe('> [!CAUTION]\n> See [procedure](https://example.org).');
    });

    test('F-08: Partial Markdown table copy preserves selected visible table caption (both caption+cell and caption-only)', async () => {
        await window.renderMarkdown('<table><caption>Q4 in USD</caption><tr><td>17</td><td>42</td></tr></table>', {
            context: 'quicklook',
        });
        const root = document.getElementById('markdown-preview')!;
        const caption = root.querySelector('caption')!;
        const firstCell = root.querySelector('td')!;

        // Caption + first cell selection
        const rBoth = document.createRange();
        rBoth.setStart(caption.firstChild!, 0);
        rBoth.setEnd(firstCell.firstChild!, 2);
        const mdBoth = selectedContent(root, rBoth, 'markdown')!;
        expect(mdBoth).toContain('Q4 in USD');
        expect(mdBoth).toContain('17');
        expect(mdBoth).not.toContain('42');

        // Caption-only selection produces non-empty Markdown!
        const rCaption = document.createRange();
        rCaption.selectNodeContents(caption);
        expect(selectedContent(root, rCaption, 'markdown')).toBe('Q4 in USD');
        expect(selectedContent(root, rCaption, 'plain')).toBe('Q4 in USD');
    });

    test('F-09: Price before prose-labelled formula keeps price literal and parses formula', async () => {
        const root = document.getElementById('markdown-preview')!;
        for (const [doc, expectedMath] of [
            ['Price $5. Total=$x^2$.', '$x^2$'],
            ['售价 $5，折后价=$x$。', '$x$'],
        ] as const) {
            await window.renderMarkdown(doc, { context: 'app' });
            const sources = Array.from(root.querySelectorAll('.flux-math-source'))
                .map(el => originalMathSource(el));
            expect(sources).toEqual([expectedMath]);
        }

        // Controls: genuine math expressions with numbers stay math!
        for (const mathDoc of ['$5 + x$', '$5/x$', '$5 = y$']) {
            await window.renderMarkdown(mathDoc, { context: 'app' });
            const sources = Array.from(root.querySelectorAll('.flux-math-source'))
                .map(el => originalMathSource(el));
            expect(sources).toEqual([mathDoc]);
        }
    });

    test('F-10: Unmatched display opener does not swallow standalone reference link and following equation', async () => {
        const doc = [
            '$$',
            'unfinished',
            '',
            '[Manual][doc]',
            '',
            '$$',
            'x^2',
            '$$',
            '',
            '[doc]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const link = root.querySelector<HTMLAnchorElement>('a[href="https://example.org"]');
        expect(link).not.toBeNull();
        expect(link?.textContent).toBe('Manual');
        const sources = Array.from(root.querySelectorAll('.flux-math-source'))
            .map(el => originalMathSource(el));
        expect(sources).toEqual(['$$\nx^2\n$$']);

        // Positive control: genuine multiline equation containing bracketed tokens without any
        // matching reference definition stays intact as one display equation!
        const mathControl = ['$$', 'a', '', '[x][y]', '', 'b', '$$'].join('\n');
        await window.renderMarkdown(mathControl, { context: 'app' });
        const controlSources = Array.from(root.querySelectorAll('.flux-math-source'))
            .map(el => originalMathSource(el));
        expect(controlSources).toEqual([mathControl]);
    });

    test('F-11: Clicking an in-document link to a missing section surfaces localized Find, contextual feedback, and Dismiss across all 6 languages', async () => {
        const langs: SupportedLanguage[] = ['en', 'zh', 'de', 'fr', 'es', 'ar'];
        for (const lang of langs) {
            document.body.innerHTML = '<div id="markdown-preview"></div>';
            window.__fluxLang = lang;
            const fbSpy = jest.fn();
            window.webkit = {
                messageHandlers: {
                    logger: { postMessage: jest.fn() },
                    linkClicked: { postMessage: jest.fn() },
                    errorFeedback: { postMessage: fbSpy },
                },
            };
            window.setFeedbackGeneration?.(`r39-f11-${lang}`);
            await window.renderMarkdown('[details](#missing-section)\n\n# Present\n\n[working](#present)', {
                context: 'app',
                renderVersion: 100 + langs.indexOf(lang),
            });
            const root = document.getElementById('markdown-preview')!;
            const missingLink = root.querySelector<HTMLAnchorElement>('a[href="#missing-section"]')!;
            missingLink.click();

            const notice = document.getElementById('flux-link-open-failure-notice')!;
            expect(notice).not.toBeNull();
            const labels = rendererLabelsForLanguage(lang);
            expect(notice.textContent).toContain(labels.missingSectionTarget);
            const findBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-find')!;
            expect(findBtn.textContent).toBe(labels.findInDocument);
            expect(notice.querySelector('.link-open-failure-feedback')).not.toBeNull();
            expect(fbSpy).toHaveBeenCalledWith(expect.objectContaining({ action: 'record', kind: 'link' }));
            const reportBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-report')!;
            reportBtn.click();
            expect(fbSpy).toHaveBeenCalledWith(expect.objectContaining({ action: 'report', kind: 'link' }));

            // Dismiss cleans up the notice.
            const dismissBtn = notice.querySelector<HTMLButtonElement>('.link-open-failure-dismiss')!;
            dismissBtn.click();
            expect(document.getElementById('flux-link-open-failure-notice')).toBeNull();
        }
    });

    test('F-12: TSV Source view resolves and navigates valid line jumps across LF, CRLF, CR, and empty records without mutating tabs/text', async () => {
        expect(resolveTSVSourceLineSpan('S1\t5\nS2\t7\nS3\t9', 2)).toMatchObject({ lineNumber: 2, startOffset: 5, endOffset: 9, totalLines: 3 });
        expect(resolveTSVSourceLineSpan('S1\t5\r\nS2\t7\r\n', 2)).toMatchObject({ lineNumber: 2, startOffset: 6, endOffset: 10, totalLines: 2 });
        expect(resolveTSVSourceLineSpan('S1\t5\r\nS2\t7\r\n', 3)).toBeNull();
        expect(resolveTSVSourceLineSpan('S1\t5\r\rS3\t9', 2)).toMatchObject({ lineNumber: 2, startOffset: 5, endOffset: 5, totalLines: 3 });

        const tsv = 'S1\t5\nS2\t7\nS3\t9';
        const scrollSpy = jest.fn();
        Object.defineProperty(window, 'scrollTo', { value: scrollSpy, configurable: true });
        await window.renderSource(tsv, 'light', undefined, { context: 'app', format: 'tsv' });
        const root = document.getElementById('markdown-preview')!;
        const pre = root.querySelector('pre')!;
        expect(pre.textContent).toBe(tsv);

        expect(window.navigateDocumentPosition({ line: 2 })).toBe(true);
        expect(window.navigateDocumentPosition({ line: 4 })).toBe(false);
        expect(window.navigateDocumentPosition({ line: 0 })).toBe(false);
        // Literal tabs & newlines remain completely untouched!
        expect(pre.textContent).toBe(tsv);
    });
});
