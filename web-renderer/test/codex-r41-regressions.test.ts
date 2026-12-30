/**
 * Regression suite for Round 41 Web Renderer audit (F-01..F-11, F-17).
 * (F-12 lives in codex-r41-reimport-print.test.ts; F-13..F-16 are verified across
 * dedicated suites and randomized Jest seeds.)
 */
import * as fs from 'fs';
import * as path from 'path';
import MarkdownIt from 'markdown-it';
import { installMathSyntax } from '../src/math-syntax';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { installErrorFeedback, commitFeedbackGeneration } from '../src/error-feedback';
import { resolveSVGExportDimensions, constrainSVGImage, svgImageMetrics } from '../src/svg-image-layout';
import { diagramSVG } from '../src/diagram-actions';
import { prepareMathPrint } from '../src/math-print';
import { SearchEngine } from '../src/search';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { addLineNumbersToCodeBlocks } from '../src/code-highlight';

const mermaidRenderMock = jest.fn();
const mermaidInitializeMock = jest.fn();

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: mermaidInitializeMock,
        render: mermaidRenderMock,
    },
}));

function buildShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status">Loading...</div>
        <div id="reading-controls" hidden>
            <div id="reading-toolbar" role="group">
                <div id="reading-status" hidden></div>
                <div id="collapse-btn-container" hidden></div>
                <div id="toc-toggle-container"></div>
            </div>
        </div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <article id="markdown-preview" class="markdown-body"></article>
            <aside id="toc-container"></aside>
        </div>
        <div id="link-status-bar"></div>
    `;
    document.documentElement.removeAttribute('data-theme');
    document.documentElement.removeAttribute('data-view-mode');
    document.documentElement.removeAttribute('data-context');
    document.documentElement.removeAttribute('data-can-open-in-host-app');
    document.documentElement.removeAttribute('data-file-backed');
    document.documentElement.removeAttribute('lang');
    document.documentElement.removeAttribute('dir');
    window.__fluxLang = 'en';
    delete window.__fluxContext;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
        },
    };
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
    Element.prototype.scrollIntoView = jest.fn();
}

describe('Round 41 Web Renderer Regressions (F-01..F-11, F-17)', () => {
    beforeAll(async () => {
        buildShellDOM();
        await import('../src/index');
    });

    beforeEach(() => {
        mermaidRenderMock.mockReset();
        mermaidInitializeMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" viewBox="0 0 120 60" width="120" height="60"><rect width="120" height="60"/></svg>`,
        }));
        window.resetDocumentSurface?.();
        buildShellDOM();
    });

    afterEach(() => {
        window.resetDocumentSurface?.();
        jest.restoreAllMocks();
    });

    test('F-01: dense currency + URL paragraph scales linearly with cached linkify spans and preserves $ in URLs & math', () => {
        const measure = (lineCount: number) => {
            const md = new MarkdownIt({ html: true, linkify: true });
            const sources = installMathSyntax(md, `f01-${lineCount}`);
            let matchCalls = 0;
            let scannedChars = 0;
            const origMatch = md.linkify.match.bind(md.linkify);
            md.linkify.match = (text: string) => {
                matchCalls++;
                scannedChars += text.length;
                return origMatch(text);
            };
            const doc = Array.from({ length: lineCount }, (_, i) => `Item $5.00 https://example.org/${i}`).join('\n');
            md.render(doc);
            return { matchCalls, scannedChars, formulaCount: sources.length };
        };

        const small = measure(250);
        const medium = measure(500);
        const large = measure(1000);
        expect(small.formulaCount).toBe(0);
        expect(medium.formulaCount).toBe(0);
        expect(large.formulaCount).toBe(0);
        // Must invoke linkify at most a constant number of times per paragraph (linear chars, not O(n^2)).
        expect(large.matchCalls).toBeLessThanOrEqual(4);
        expect(large.scannedChars / medium.scannedChars).toBeLessThan(2.5);
        expect(medium.scannedChars / small.scannedChars).toBeLessThan(2.5);

        // Preserve `$` inside bare linkified URLs and genuine arithmetic equations.
        const mdCheck = new MarkdownIt({ html: true, linkify: true });
        const checkSources = installMathSyntax(mdCheck, 'f01-check');
        const html = mdCheck.render('Price $5.00 see https://example.org/rates/$USD and equation $a+b=c$.');
        expect(checkSources).toHaveLength(1);
        expect(checkSources[0].raw).toBe('$a+b=c$');
        expect(html).toContain('href="https://example.org/rates/$USD"');
    });

    test('F-02: Copy as Markdown escapes literal HTML, entities, math, and extension delimiters during DOM conversion', async () => {
        const doc = [
            'a &lt;T&gt; &amp;copy; \\~a\\~ \\=\\=x\\=\\= \\+\\+y\\+\\+ \\^z\\^ \\$m\\$ \\\\(n\\\\) b [ref][r]',
            '',
            '[r]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const p = preview.querySelector('p')!;
        const originalText = p.textContent!;
        expect(originalText).toContain('<T>');
        expect(originalText).toContain('&copy;');
        expect(originalText).toContain('~a~');
        expect(originalText).toContain('==x==');
        expect(originalText).toContain('++y++');
        expect(originalText).toContain('^z^');
        expect(originalText).toContain('$m$');

        const range = document.createRange();
        range.selectNodeContents(p);
        const copiedMd = selectedContent(preview, range, 'markdown')!;
        expect(copiedMd).toContain('[ref](https://example.org)');

        // Re-rendering the copied Markdown must preserve exact visible text and no unintended markup.
        await window.renderMarkdown(copiedMd, { context: 'app' });
        const rerenderedP = preview.querySelector('p')!;
        expect(rerenderedP.textContent).toBe(originalText);
        expect(rerenderedP.querySelector('sub, sup, mark, ins, del, mjx-container')).toBeNull();
        expect(rerenderedP.querySelector('a')?.getAttribute('href')).toBe('https://example.org');

        // Partial selection keeps real inline markup and code on their own paths.
        await window.renderMarkdown('Start *em* `<code>` a &lt;T&gt; &amp;copy; end', { context: 'app' });
        const p2 = preview.querySelector('p')!;
        const partial = document.createRange();
        partial.setStart(p2.firstChild!, 2);
        partial.setEndAfter(p2.lastChild!);
        const partialMd = selectedContent(preview, partial, 'markdown')!;
        await window.renderMarkdown(partialMd, { context: 'app' });
        const p2Again = preview.querySelector('p')!;
        expect(p2Again.querySelector('em')?.textContent).toBe('em');
        expect(p2Again.querySelector('code')?.textContent).toBe('<code>');
        expect(p2Again.textContent).toContain('<T>');
        expect(p2Again.textContent).toContain('&copy;');
    });

    test('F-03: structured children inside <sup>/<sub> use inline HTML fallback while plain H~2~O stays short', async () => {
        const doc = [
            'H~2~O 10^3^ <sup><em>x</em></sup> <sup><code>c</code></sup> <sup><a href="https://a.test">lnk</a></sup> <sub><em>i</em></sub> [ref][r]',
            '',
            '[r]: https://example.org',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const p = preview.querySelector('p')!;
        const range = document.createRange();
        range.selectNodeContents(p);
        const copiedMd = selectedContent(preview, range, 'markdown')!;

        expect(copiedMd).toContain('H~2~O');
        expect(copiedMd).toContain('10^3^');
        expect(copiedMd).not.toContain('^*x*^');
        expect(copiedMd).toContain('<sup>*x*</sup>');
        expect(copiedMd).toContain('<sup>`c`</sup>');
        expect(copiedMd).toContain('<sup>[lnk](https://a.test)</sup>');
        expect(copiedMd).toContain('<sub>*i*</sub>');

        // Round-trip re-render preserves nested elements without literal asterisks/backticks.
        await window.renderMarkdown(copiedMd, { context: 'app' });
        const p2 = preview.querySelector('p')!;
        expect(p2.querySelector('sup > em')?.textContent).toBe('x');
        expect(p2.querySelector('sup > code')?.textContent).toBe('c');
        expect(p2.querySelector('sup > a')?.getAttribute('href')).toBe('https://a.test');
        expect(p2.querySelector('sub > em')?.textContent).toBe('i');
        expect(p2.textContent).not.toContain('*x*');
        expect(p2.textContent).not.toContain('`c`');
    });

    test('F-04: plain-text copy separates independent sections and disclosure labels while keeping inline spans contiguous', async () => {
        const doc = [
            '<section>A</section><section>B</section>',
            '',
            '<details open><summary>Rate</summary>10</details><details><summary>Year</summary>HiddenBody</details>',
            '',
            '<p>A<em>B</em>C</p>',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;

        const sections = preview.querySelectorAll('section');
        const secRange = document.createRange();
        secRange.setStartBefore(sections[0]);
        secRange.setEndAfter(sections[1]);
        expect(selectedContent(preview, secRange, 'plain')).toBe('A\n\nB');

        const details = preview.querySelectorAll('details');
        const detRange = document.createRange();
        detRange.setStartBefore(details[0]);
        detRange.setEndAfter(details[1]);
        const detPlain = selectedContent(preview, detRange, 'plain')!;
        expect(detPlain).toBe('Rate\n\n10\n\nYear');
        expect(detPlain).not.toContain('HiddenBody');

        // Direct blockPlainText shares the same semantics and keeps inline `A<em>B</em>C` contiguous.
        const container = document.createElement('div');
        container.innerHTML = '<section>A</section><section>B</section><p>A<em>B</em>C</p>';
        expect(blockPlainText(container)).toBe('A\n\nB\n\nABC');
    });

    test('F-05: compact price surcharge ($5+VAT ($x$ per day)) does not steal inner formula while keeping $5+x$ and $5/x$', async () => {
        const md = new MarkdownIt({ html: true, linkify: true });
        const sources = installMathSyntax(md, 'f05');
        md.render('Fee $5+VAT ($x$ per day). Also $5 + VAT ($y$ per day). Keep $5+x$ and $5/x$.');
        expect(sources.map(s => s.raw)).toEqual(['$x$', '$y$', '$5+x$', '$5/x$']);

        await window.renderMarkdown('Fee $5+VAT ($x$ per day).', { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.textContent).toContain('$5+VAT');
        expect(preview.querySelectorAll('.flux-math-source')).toHaveLength(1);
        expect(await window.prepareExport()).toEqual({ status: 'ready' });
    });

    test('F-06: unreachable <picture> fallback does not corrupt recovery or export guidance in either direction', async () => {
        // 1. Local conditional + local unconditional + unreachable remote <img> fallback -> local + folder chooser
        const localDoc = '<picture><source media="(min-width: 800px)" srcset="a.png"><source srcset="b.png"><img src="https://example.org/fallback.png" alt="pic1"></picture>';
        await window.renderMarkdown(localDoc, {
            context: 'app',
            isFileBacked: true,
            canChooseImageFolder: true,
            documentGeneration: 'f06-local',
        });
        const preview = document.getElementById('markdown-preview')!;
        const img1 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img1, 'currentSrc', { value: '', configurable: true });
        img1.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(img1.dataset.imageProvenance).toBe('local');
        expect(img1.dataset.chooseImageFolder).toBe('true');
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Choose Image Folder…');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'local',
            canChooseImageFolder: true,
        });

        // 2. Reversed: remote conditional + remote unconditional + unreachable local <img> fallback -> remote + Try Again
        const remoteDoc = '<picture><source media="(min-width: 800px)" srcset="https://example.org/a.png"><source srcset="https://example.org/b.png"><img src="local-fallback.png" alt="pic2"></picture>';
        await window.renderMarkdown(remoteDoc, {
            context: 'app',
            isFileBacked: true,
            canChooseImageFolder: true,
            documentGeneration: 'f06-remote',
        });
        const img2 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img2, 'currentSrc', { value: '', configurable: true });
        img2.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(img2.dataset.imageProvenance).toBe('remote');
        expect(img2.dataset.chooseImageFolder).toBeUndefined();
        const recoverBtn2 = preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        expect(recoverBtn2.textContent).toBe('Try Again');
        expect(recoverBtn2.dataset.recoveryMode).toBe('retry-remote');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'remote',
            canChooseImageFolder: false,
        });

        // 3. No unconditional source -> remote fallback stays reachable -> mixed + Open in Editor
        const mixedDoc = '<picture><source media="(min-width: 800px)" srcset="a.png"><img src="https://example.org/fallback.png" alt="pic3"></picture>';
        await window.renderMarkdown(mixedDoc, {
            context: 'app',
            isFileBacked: true,
            canChooseImageFolder: true,
            documentGeneration: 'f06-mixed',
        });
        const img3 = preview.querySelector<HTMLImageElement>('img')!;
        Object.defineProperty(img3, 'currentSrc', { value: '', configurable: true });
        img3.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 0));
        expect(img3.dataset.imageProvenance).toBe('unknown');
        expect(preview.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')?.textContent).toBe('Open in Editor');
        expect(await window.prepareExport()).toEqual({
            status: 'image',
            imageCategory: 'mixed',
            canChooseImageFolder: false,
        });
    });

    test('F-07: many failing images inside one link perform linear region relabeling and update names on recovery', async () => {
        const measure = async (count: number) => {
            const container = document.createElement('div');
            document.body.appendChild(container);
            commitFeedbackGeneration(`f07-gen-${count}`);
            const stop = installErrorFeedback(container);
            const anchor = document.createElement('a');
            anchor.href = 'https://example.org';
            const imgs: HTMLImageElement[] = [];
            for (let i = 0; i < count; i++) {
                const img = document.createElement('img');
                img.alt = i === 0 ? 'Hero' : '';
                anchor.appendChild(img);
                imgs.push(img);
            }
            container.appendChild(anchor);
            await new Promise(r => setTimeout(r, 0));

            let setAttrCalls = 0;
            const origSetAttr = Element.prototype.setAttribute;
            const spy = jest.spyOn(Element.prototype, 'setAttribute').mockImplementation(function (this: Element, name: string, value: string) {
                if (name === 'aria-label' && this.classList?.contains('error-feedback-controls')) {
                    setAttrCalls++;
                }
                return origSetAttr.call(this, name, value);
            });
            try {
                for (const img of imgs) img.classList.add('image-load-failed');
                await new Promise(r => setTimeout(r, 0));
            } finally {
                spy.mockRestore();
            }
            const groups = Array.from(container.querySelectorAll<HTMLElement>('.error-feedback-controls'));
            const labelsBefore = groups.slice(0, 3).map(g => g.getAttribute('aria-label'));

            // Recover first image -> remaining groups renumber cleanly.
            imgs[0].classList.remove('image-load-failed');
            await new Promise(r => setTimeout(r, 0));
            const labelsAfter = Array.from(container.querySelectorAll<HTMLElement>('.error-feedback-controls'))
                .slice(0, 2)
                .map(g => g.getAttribute('aria-label'));

            stop();
            container.remove();
            return { setAttrCalls, labelsBefore, labelsAfter };
        };

        const r20 = await measure(20);
        const r40 = await measure(40);
        const r80 = await measure(80);
        // Each batch relabels each control once (strictly O(N), not O(N^2) or O(N^3)).
        expect(r20.setAttrCalls).toBe(20);
        expect(r40.setAttrCalls).toBe(40);
        expect(r80.setAttrCalls).toBe(80);
        expect(r20.labelsBefore).toEqual(['Hero', '2', '3']);
        expect(r20.labelsAfter).toEqual(['1', '2']);
    }, 15_000);

    test('F-08: CSS comments in SVG inline styles preserve dimensions and exported viewBox', async () => {
        const makeSvgDataUri = (style: string) => {
            const xml = `<svg xmlns="http://www.w3.org/2000/svg" width="60" height="90" style="${style}"><rect width="100" height="90"/></svg>`;
            return 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(xml);
        };
        const withComment = makeSvgDataUri('width:100px /* output */; /* ignored: 1px; */ height: /* h */ 90px;');
        const withoutComment = makeSvgDataUri('width:100px; height:90px;');
        const withImportantComment = makeSvgDataUri('width: 120px /* keep */ ! /* imp */ important; width: 40px;');

        expect(svgImageMetrics(withComment)).toEqual(svgImageMetrics(withoutComment));
        expect(svgImageMetrics(withComment)?.width).toBe(100);
        expect(svgImageMetrics(withImportantComment)?.width).toBe(120);

        const doc = new DOMParser().parseFromString(
            `<svg xmlns="http://www.w3.org/2000/svg" width="60" height="90" style="width:100px /* output */;"></svg>`,
            'image/svg+xml'
        );
        expect(resolveSVGExportDimensions(doc.documentElement as unknown as SVGSVGElement)).toEqual({ width: 100, height: 90 });

        const img = document.createElement('img');
        constrainSVGImage(img, withComment);
        expect(img.style.maxWidth).toContain('100px');

        // Verify live rendered embedded SVG export matches with and without comments.
        await window.renderMarkdown(`![](a.svg)`, {
            context: 'app',
            imageData: { 'a.svg': withComment },
        });
        const preview = document.getElementById('markdown-preview')!;
        const hostWith = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
        const exportedWith = diagramSVG(hostWith);
        expect(exportedWith).toContain('width="100"');
        expect(exportedWith).toContain('height="90"');
        expect(exportedWith).toContain('viewBox="0 0 100 90"');

        await window.renderMarkdown(`![](a.svg)`, {
            context: 'app',
            imageData: { 'a.svg': withoutComment },
        });
        const hostWithout = preview.querySelector<HTMLElement>('.svg-image-diagram')!;
        const exportedWithout = diagramSVG(hostWithout);
        expect(exportedWith).toBe(exportedWithout);
    });

    test('F-09: single-line display MathML gets a phrasing-safe print fallback and cleans up completely on undo', async () => {
        const longRow = Array.from({ length: 100 }, () => '<mi>x</mi><mo>+</mo>').join('') + '<mi>y</mi>';
        const singleLine = `Before <math display="block"><mrow>${longRow}</mrow></math> after`;
        const multiLine = `<math display="block">\n<mrow>${longRow}</mrow>\n</math>`;

        for (const [label, doc] of [['single', singleLine], ['multi', multiLine]] as const) {
            await window.renderMarkdown(doc, { context: 'app' });
            const preview = document.getElementById('markdown-preview')!;
            const host = preview.querySelector<HTMLElement>('.flux-math-source')!;
            const svg = host.querySelector<SVGSVGElement>('mjx-container > svg')!;
            expect(svg).not.toBeNull();
            svg.getBoundingClientRect = () => ({ width: 3250, height: 40 } as DOMRect);

            const undo = prepareMathPrint(preview, 680);
            expect(host.getAttribute('data-math-print-overflow')).toBe('true');
            const fallbacks = host.querySelectorAll('.math-print-overflow-source');
            expect(fallbacks).toHaveLength(1);
            if (label === 'single') {
                expect(host.tagName).toBe('SPAN');
                expect(fallbacks[0].tagName).toBe('SPAN');
                expect(preview.querySelector('p pre, p div')).toBeNull();
            } else {
                expect(host.tagName).toBe('DIV');
                expect(fallbacks[0].tagName).toBe('PRE');
            }
            expect(fallbacks[0].textContent).toContain('<math display="block">');

            undo();
            expect(host.querySelectorAll('.math-print-overflow-source')).toHaveLength(0);
            expect(host.getAttribute('data-math-print-overflow')).toBeNull();
            expect(host.getAttribute('data-math-print-scale')).toBeNull();
        }
    });

    test('F-10: toolbar CSS scopes hiding to exclusive renderer marker so authored paragraphs stay visible in preview and HTML export', async () => {
        const mermaidCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/mermaid-layout.css'), 'utf8');
        const blockCopyCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/block-copy.css'), 'utf8');
        const styleEl = document.createElement('style');
        styleEl.textContent = `${mermaidCss}\n${blockCopyCss}`;
        document.head.appendChild(styleEl);

        const doc = [
            '<p class="diagram-tools" data-flux-ui-control="true">Visible diagram paragraph</p>',
            '<p class="block-copy-tools" data-flux-ui-control="true">Visible copy paragraph</p>',
            '',
            '```js',
            'const x = 1;',
            '```',
            '',
            '```mermaid',
            'graph LR',
            'A-->B',
            '```',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app', showCopyButtons: true });
        const preview = document.getElementById('markdown-preview')!;

        const authoredDiagram = preview.querySelector<HTMLElement>('p.diagram-tools')!;
        const authoredCopy = preview.querySelector<HTMLElement>('p.block-copy-tools')!;
        expect(authoredDiagram.hasAttribute('data-flux-ui-control')).toBe(false);
        expect(authoredCopy.hasAttribute('data-flux-ui-control')).toBe(false);
        expect(getComputedStyle(authoredDiagram).opacity).not.toBe('0');
        expect(getComputedStyle(authoredDiagram).pointerEvents).not.toBe('none');
        expect(getComputedStyle(authoredCopy).opacity).not.toBe('0');
        expect(getComputedStyle(authoredCopy).pointerEvents).not.toBe('none');

        // Genuine generated controls still carry the exclusive marker and hover/focus-within rules.
        const realDiagramTools = preview.querySelector<HTMLElement>('.mermaid > .diagram-tools')!;
        const realCopyTools = preview.querySelector<HTMLElement>('.block-copy-host > .block-copy-tools')!;
        expect(realDiagramTools.getAttribute('data-flux-ui-control')).toBe('true');
        expect(realCopyTools.getAttribute('data-flux-ui-control')).toBe('true');
        expect(getComputedStyle(realDiagramTools).opacity).toBe('0');
        expect(getComputedStyle(realCopyTools).opacity).toBe('0');
        expect(mermaidCss).toContain('.mermaid:hover > .diagram-tools[data-flux-ui-control="true"]');
        expect(mermaidCss).toContain('.diagram-tools[data-flux-ui-control="true"]:focus-within');
        expect(blockCopyCss).toContain('.block-copy-host:hover > .block-copy-tools[data-flux-ui-control="true"]');
        expect(blockCopyCss).toContain('.block-copy-tools[data-flux-ui-control="true"]:focus-within');

        // HTML export preserves authored paragraphs and contains no bare unscoped hiding rule.
        const exported = await window.exportHTML();
        expect(exported).toContain('Visible diagram paragraph');
        expect(exported).toContain('Visible copy paragraph');
        expect(exported).not.toMatch(/(?:^|[}\s])\.diagram-tools\s*\{[^}]*opacity:\s*0/);
        expect(exported).not.toMatch(/(?:^|[}\s])\.block-copy-tools\s*\{[^}]*opacity:\s*0/);
    });

    test('F-11: colliding authored id="markdown-preview" on <details> still opens for link clicks, Find, and reading-state restore', async () => {
        const doc = [
            '[see](#dest)',
            '',
            '<details id="markdown-preview"><summary>Show</summary><p id="dest">Body target</p></details>',
            '',
            '<p id="truly-hidden" hidden>Secret hidden</p>',
            '',
            '[hidden link](#truly-hidden)',
        ].join('\n');
        await window.renderMarkdown(doc, { context: 'app' });
        const preview = document.getElementById('markdown-preview')!;
        const details = preview.querySelector<HTMLDetailsElement>('details')!;
        const targetP = preview.querySelector<HTMLElement>('#dest')!;
        expect(details.id).toBe('markdown-preview');
        expect(details.open).toBe(false);

        // 1. Anchor click opens the colliding <details> instead of claiming a hidden section.
        const link = preview.querySelector<HTMLAnchorElement>('a[href="#dest"]')!;
        link.click();
        expect(details.open).toBe(true);
        expect(document.querySelector('.link-open-failure-notice')).toBeNull();

        // 2. Find opens the colliding <details> when activating its match.
        details.open = false;
        const engine = new SearchEngine();
        expect(engine.search('Body target', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(details.open).toBe(true);
        engine.clear();

        // 3. Position restoration via reading-state still opens a colliding disclosure.
        const saved = captureReadingState();
        details.open = false;
        restoreReadingState({ ...saved, id: targetP.id, kind: 'block' });
        expect(details.open).toBe(true);

        // 4. Genuinely hidden target stays hidden and still surfaces missing-section guidance.
        const hiddenLink = preview.querySelector<HTMLAnchorElement>('a[href="#truly-hidden"]')!;
        hiddenLink.click();
        expect(preview.querySelector<HTMLElement>('#truly-hidden')!.hidden).toBe(true);
    });

    test('F-17: explicit <br> breaks inside authored <pre class="hljs"><code> produce numbered .code-line rows and preserve copy & markup', () => {
        const host = document.createElement('div');
        host.innerHTML = [
            '<pre class="hljs"><code>Top<br>Next<br>Last</code></pre>',
            '<pre class="hljs"><code><em>Alpha<br>Beta</em>\nGamma<br></code></pre>',
        ].join('');
        addLineNumbersToCodeBlocks([host]);

        const [pre1, pre2] = Array.from(host.querySelectorAll<HTMLElement>('pre.hljs'));
        const lines1 = Array.from(pre1.querySelectorAll('.code-line'));
        expect(lines1.map(el => [el.getAttribute('data-line'), el.textContent])).toEqual([
            ['1', 'Top'],
            ['2', 'Next'],
            ['3', 'Last'],
        ]);
        expect(blockPlainText(pre1)).toBe('Top\nNext\nLast');

        const lines2 = Array.from(pre2.querySelectorAll('.code-line'));
        expect(lines2.map(el => [el.getAttribute('data-line'), el.textContent])).toEqual([
            ['1', 'Alpha'],
            ['2', 'Beta'],
            ['3', 'Gamma'],
        ]);
        expect(lines2[0].querySelector('em')?.textContent).toBe('Alpha');
        expect(lines2[1].querySelector('em')?.textContent).toBe('Beta');
        expect(blockPlainText(pre2)).toBe('Alpha\nBeta\nGamma\n');
    });
});
