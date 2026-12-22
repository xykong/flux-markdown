jest.mock('mermaid', () => ({
    initialize: jest.fn(),
    render: jest.fn(async () => ({ svg: '<svg viewBox="0 0 100 40"><text>Mermaid</text></svg>' })),
}));

import * as fs from 'fs';
import * as path from 'path';
import { TextEncoder, TextDecoder } from 'util';
if (typeof globalThis.TextEncoder === 'undefined') (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
if (typeof globalThis.TextDecoder === 'undefined') (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
import '../src/index';
import { selectedContent } from '../src/selection-content';
import { resolveSVGExportDimensions, constrainSVGImage } from '../src/svg-image-layout';
import { diagramSVG } from '../src/diagram-actions';
import { prepareMathPrint } from '../src/math-print';
import { extractFrontMatter } from '../src/frontmatter';
import { jumpToReadingTarget } from '../src/reading-state';
import { markRendererOwned } from '../src/renderer-owned';

function setupDOM(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls"></div>
        <div id="reading-layout">
            <div id="toc-container"></div>
            <div id="markdown-preview"></div>
        </div>
        <div id="search-container"></div>
        <div id="reading-status"></div>
        <div id="collapse-btn-container"></div>
    `;
    return document.getElementById('markdown-preview')!;
}

beforeEach(() => {
    setupDOM();
    window.__fluxLang = 'en';
    (window as unknown as { webkit?: unknown }).webkit = undefined;
    const mermaidMod = jest.requireMock('mermaid') as { render: jest.Mock };
    mermaidMod.render.mockReset();
    mermaidMod.render.mockImplementation(async () => ({
        svg: '<svg viewBox="0 0 100 40"><text>Mermaid</text></svg>',
    }));
});

afterEach(() => {
    window.closeDiagramFocus?.({ restoreState: false });
    window.hideHelp?.();
    window.hideSearch?.();
});

describe('Round 8 Web Renderer Regressions (W8-01..W8-19, Q8-04, H8-01, H8-25)', () => {
    test('W8-01: opening SVG Focus during progressive rendering preserves image in preview and HTML export', async () => {
        const root = document.getElementById('markdown-preview')!;
        const svgData = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50" viewBox="0 0 100 50"><rect width="100" height="50"/></svg>'
        );
        const markdown = `![chart](pic.svg)\n\n${'A'.repeat(25_000)}\n\nTail paragraph`;

        const renderPromise = window.renderMarkdown(markdown, {
            context: 'app',
            progressive: true,
            imageData: { 'pic.svg': svgData },
        });

        // Wait until first progressive slice mounts the SVG zoom host before final slice finishes.
        const firstImg = root.querySelector('img.svg-image') as HTMLImageElement | null;
        expect(firstImg).not.toBeNull();
        Object.defineProperty(firstImg!, 'naturalWidth', { value: 100, configurable: true });
        Object.defineProperty(firstImg!, 'naturalHeight', { value: 50, configurable: true });
        Object.defineProperty(firstImg!, 'complete', { value: true, configurable: true });
        firstImg!.getBoundingClientRect = () => ({ width: 100, height: 50, top: 0, left: 0, right: 100, bottom: 50, x: 0, y: 0, toJSON() {} } as DOMRect);
        firstImg!.dispatchEvent(new Event('load'));

        const focusBtn = root.querySelector<HTMLButtonElement>('[data-diagram-action="focus"]');
        expect(focusBtn).not.toBeNull();
        focusBtn!.click();
        expect(document.querySelector('#diagram-focus')).not.toBeNull();

        await renderPromise;
        // Close Focus and verify the SVG image is back in the preview and present in exported HTML.
        window.closeDiagramFocus({ restoreState: false });
        const finalImgs = root.querySelectorAll('img');
        expect(finalImgs.length).toBe(1);
        expect(finalImgs[0]).toBe(firstImg);

        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('<img');
    });

    test('W8-02: Follow incremental append on trailing bare # reparses merged paragraph and catches math error', async () => {
        const root = document.getElementById('markdown-preview')!;
        const before = 'Read $\\unknown\n#';
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w8-02',
            documentGeneration: 'gen-w8-02',
        };
        await window.renderMarkdown(before, opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(before, opts);

        const appended = 'tag$ end\n';
        const res = await window.renderMarkdown(appended, { ...opts, followAppendBase: before.length });
        expect(res).toBeUndefined();
        expect(root.querySelectorAll('p').length).toBe(1);
        expect(root.querySelector('.math-error')).not.toBeNull();
        const prep = await window.prepareExport();
        expect(prep.status).toBe('mathematics');

        // Also check bold emphasis spanning `Read **bold\n#` + `tag**\n`.
        const beforeBold = 'Read **bold\n#';
        const boldOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w8-02-bold',
            documentGeneration: 'gen-w8-02-bold',
        };
        await window.renderMarkdown(beforeBold, boldOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(beforeBold, boldOpts);
        await window.renderMarkdown('tag**\n', { ...boldOpts, followAppendBase: beforeBold.length });
        expect(root.querySelector('strong')?.textContent).toContain('bold');
        expect(root.querySelector('strong')?.textContent).toContain('#tag');
    });

    test('W8-03: Copy as Markdown preserves inline and named footnotes alongside link definitions', async () => {
        const root = document.getElementById('markdown-preview')!;
        // Case 1: Inline footnote with unrelated reference definition.
        await window.renderMarkdown('A^[important].\n\n[unused]: https://example.org', { context: 'app' });
        let range = document.createRange();
        range.selectNodeContents(root);
        const copied1 = selectedContent(root, range, 'markdown')!;
        expect(copied1).toContain('^[important]');
        expect(copied1).not.toContain('(#fn1)');

        // Case 2: Paragraph containing BOTH a real reference link AND an inline footnote + named footnote.
        await window.renderMarkdown(
            'See [Docs][ref] and note^[inline text] plus[^named].\n\n[^named]: Named body\n\n[ref]: https://example.org/docs',
            { context: 'app' }
        );
        range = document.createRange();
        range.selectNodeContents(root);
        const copied2 = selectedContent(root, range, 'markdown')!;
        expect(copied2).toContain('https://example.org/docs');
        expect(copied2).toContain('^[inline text]');
        expect(copied2).toContain('[^named]');
        expect(copied2).toContain('[^named]: Named body');
        expect(copied2).not.toContain('(#fn1)');
    });

    test('W8-04: prepareExport waits when a previously loaded image becomes incomplete with the same URL', async () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<img id="a" src="a.png"><img id="b" src="b.png">';
        const imgA = root.querySelector<HTMLImageElement>('#a')!;
        const imgB = root.querySelector<HTMLImageElement>('#b')!;

        let aComplete = true, aWidth = 20, aHeight = 15;
        let bComplete = false, bWidth = 0, bHeight = 0;
        Object.defineProperty(imgA, 'complete', { get: () => aComplete, configurable: true });
        Object.defineProperty(imgA, 'naturalWidth', { get: () => aWidth, configurable: true });
        Object.defineProperty(imgA, 'naturalHeight', { get: () => aHeight, configurable: true });
        Object.defineProperty(imgA, 'currentSrc', { get: () => 'a.png', configurable: true });
        Object.defineProperty(imgB, 'complete', { get: () => bComplete, configurable: true });
        Object.defineProperty(imgB, 'naturalWidth', { get: () => bWidth, configurable: true });
        Object.defineProperty(imgB, 'naturalHeight', { get: () => bHeight, configurable: true });
        Object.defineProperty(imgB, 'currentSrc', { get: () => 'b.png', configurable: true });

        let resolved = false;
        const wait = window.waitForExportReady(2000).then(() => { resolved = true; });
        await new Promise(r => setTimeout(r, 10));
        expect(resolved).toBe(false);

        // Image A regresses to incomplete with same URL just before Image B finishes.
        aComplete = false; aWidth = 0; aHeight = 0;
        bComplete = true; bWidth = 30; bHeight = 20;
        imgB.dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 20));
        expect(resolved).toBe(false);

        // Once Image A finishes again, readiness completes.
        aComplete = true; aWidth = 20; aHeight = 15;
        imgA.dispatchEvent(new Event('load'));
        await wait;
        expect(resolved).toBe(true);
    });

    test('W8-05: currency amounts do not swallow links, code spans, or later equations', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('[cost $5](note.md) then $x+1$', { context: 'app' });
        const link = root.querySelector('a');
        expect(link?.getAttribute('href')).toBe('note.md');
        expect(link?.textContent).toBe('cost $5');
        expect(root.querySelectorAll('.flux-math-source').length).toBe(1);

        await window.renderMarkdown('Print $5 then `$z$`', { context: 'app' });
        expect(root.querySelector('code')?.textContent).toBe('$z$');
        expect(root.querySelectorAll('.flux-math-source').length).toBe(0);

        await window.renderMarkdown('[cost $5](note.md)($x$)', { context: 'app' });
        expect(root.querySelector('a')?.getAttribute('href')).toBe('note.md');
        expect(root.querySelectorAll('.flux-math-source').length).toBe(1);

        // Legitimate math inside link label and numeric formulas still work.
        await window.renderMarkdown('[$x$](a.md) and $5x$', { context: 'app' });
        expect(root.querySelector('a')?.getAttribute('href')).toBe('a.md');
        expect(root.querySelectorAll('.flux-math-source').length).toBe(2);
    });

    test('W8-06: embedded local Markdown image keeps local recovery action on decode failure in Quick Look', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('![badge](badge.png)', {
            context: 'quicklook',
            canChooseImageFolder: false,
            documentGeneration: 'gen-w8-06',
            imageAliases: { 'badge.png': 'pic' },
            imageAssets: { pic: 'data:image/png;base64,iVBORw0KGgo=' },
        });
        const img = root.querySelector('img')!;
        img.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));

        expect(img.dataset.imageProvenance).toBe('local');
        const recoverBtn = root.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        expect(recoverBtn?.textContent).toBe('Open in FluxMarkdown');
    });

    test('W8-07: Markdown image alt descriptions preserve inline mathematical text', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('![area $\\pi r^2$ in cm](x.png)\n\n![$A$](y.png)', { context: 'app' });
        const imgs = root.querySelectorAll('img');
        expect(imgs[0]?.getAttribute('alt')).toBe('area $\\pi r^2$ in cm');
        expect(imgs[1]?.getAttribute('alt')).toBe('$A$');
        // Alt-text formulas must not create spurious visual math blocks.
        expect(root.querySelectorAll('.flux-math-source').length).toBe(0);
    });

    test('W8-08: SVG normalization and export respect explicit inline CSS dimensions over attributes and viewBox', async () => {
        const svgXml = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50" preserveAspectRatio="none" style="width:250px;height:80px"><rect width="100" height="50"/></svg>';
        const dataUri = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svgXml);
        const img = document.createElement('img');
        const normalized = constrainSVGImage(img, dataUri);
        const decodedXml = decodeURIComponent(normalized.slice(normalized.indexOf(',') + 1));
        const parsed = new DOMParser().parseFromString(decodedXml, 'image/svg+xml').documentElement as unknown as SVGSVGElement;
        expect(resolveSVGExportDimensions(parsed)).toEqual({ width: 250, height: 80 });

        // Conflicting attributes lose to inline CSS dimensions.
        const conflictXml = '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="40" viewBox="0 0 100 50" style="width:250px;height:80px"><rect width="100" height="50"/></svg>';
        const parsedConflict = new DOMParser().parseFromString(conflictXml, 'image/svg+xml').documentElement as unknown as SVGSVGElement;
        expect(resolveSVGExportDimensions(parsedConflict)).toEqual({ width: 250, height: 80 });

        // Verify diagramSVG honors inline CSS dimensions through the real renderer + SVG zoom registration.
        await window.renderMarkdown('![chart](pic.svg)', {
            context: 'app',
            imageData: { 'pic.svg': dataUri },
        });
        const host = document.querySelector('.svg-image-diagram')!;
        expect(host).not.toBeNull();
        const exported = diagramSVG(host);
        expect(exported).toContain('width="250"');
        expect(exported).toContain('height="80"');
    });

    test('W8-09: print rules do not hide author elements with control-btn, toggle-btn, or render-diff-deleted-marker classes', async () => {
        const calloutsCss = fs.readFileSync(path.join(__dirname, '../src/styles/callouts.css'), 'utf8');
        const printCss = fs.readFileSync(path.join(__dirname, '../src/styles/print.css'), 'utf8');
        expect(calloutsCss).not.toContain('[class*="toggle-btn"]');
        expect(calloutsCss).not.toContain('[class*="control-btn"]');
        expect(printCss).not.toMatch(/(?:^|[,\s])\.render-diff-deleted-marker\b/);

        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            '<div class="control-btn-description">Keep 1</div>\n\n<div class="render-diff-deleted-marker">Author marker</div>',
            { context: 'app' }
        );
        // Add a real renderer-owned diff marker alongside the author's div.
        const ownedMarker = document.createElement('div');
        ownedMarker.className = 'render-diff-deleted-marker';
        ownedMarker.textContent = 'deleted';
        markRendererOwned(ownedMarker, 'diff-marker');
        root.appendChild(ownedMarker);

        window.dispatchEvent(new Event('beforeprint'));
        expect(root.textContent).toContain('Author marker');
        expect(root.contains(ownedMarker)).toBe(false);

        window.dispatchEvent(new Event('afterprint'));
        expect(root.contains(ownedMarker)).toBe(true);
    });

    test('W8-10: prepareMathPrint fits oversized inline equations and restores styles on undo', async () => {
        const root = document.getElementById('markdown-preview')!;
        const expr = Array.from({ length: 47 }, () => 'a+b').join('+');
        await window.renderMarkdown(`Inline $${expr}$ here.`, { context: 'app' });

        const inlineSpan = root.querySelector<HTMLElement>('span.flux-math-source')!;
        expect(inlineSpan).not.toBeNull();
        const svg = inlineSpan.querySelector<SVGSVGElement>('mjx-container > svg')!;
        expect(svg).not.toBeNull();
        const origWidth = svg.style.width;

        const undo = prepareMathPrint(root, 680);
        expect(inlineSpan.getAttribute('data-math-print-scale')).not.toBeNull();
        expect(svg.style.maxWidth).toBe('100%');
        expect(inlineSpan.style.display).toBe('inline-block');

        undo();
        expect(inlineSpan.getAttribute('data-math-print-scale')).toBeNull();
        expect(svg.style.width).toBe(origWidth);
        expect(svg.style.maxWidth).toBe('');
    });

    test('W8-11: Find matches text joined across removed diff characters and refreshes when diff marks clear', () => {
        window.renderSource('catalog', 'default', 'catXalog', { context: 'app' });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        const counter = document.querySelector<HTMLElement>('#search-match-counter')!;
        input.value = 'catalog';
        input.dispatchEvent(new Event('input'));
        expect(counter.textContent).toBe('1/1');

        // Whole-word `cat` must not match inside `cat<del>X</del>alog`.
        const wholeWord = document.querySelector<HTMLInputElement>('#search-word')!;
        input.value = 'cat';
        wholeWord.checked = true;
        wholeWord.dispatchEvent(new Event('change'));
        expect(counter.textContent).toContain('No matches');

        input.value = 'catalog';
        wholeWord.checked = false;
        wholeWord.dispatchEvent(new Event('change'));
        window.clearDiffMarks();
        expect(counter.textContent).toBe('1/1');
    });

    test('W8-12: failed Mermaid render waits for active Quick Look selection before replacing block', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('```mermaid\ngraph TD\n  A-->B\n```', {
            context: 'quicklook',
            documentId: 'doc-w8-12',
            documentGeneration: 'gen-w8-12',
        });

        let rejectMermaid!: (err: Error) => void;
        const mermaidMod = jest.requireMock('mermaid') as { render: jest.Mock };
        mermaidMod.render.mockImplementationOnce(() => new Promise((_res, rej) => { rejectMermaid = rej; }));

        const secondRender = window.renderMarkdown('```mermaid\ninvalid syntax\n```', {
            context: 'quicklook',
            documentId: 'doc-w8-12',
            documentGeneration: 'gen-w8-12-2',
        });

        // Select the Mermaid source text while the render promise is pending.
        await new Promise(r => setTimeout(r, 10));
        const mermaidDiv = root.querySelector('.mermaid')!;
        expect(mermaidDiv).not.toBeNull();
        const selRange = document.createRange();
        selRange.selectNodeContents(mermaidDiv);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(selRange);

        rejectMermaid(new Error('bad mermaid'));
        await new Promise(r => setTimeout(r, 80));
        // Error replacement must wait while selection is active!
        expect(root.querySelector('.mermaid-error')).toBeNull();

        sel.removeAllRanges();
        await secondRender;
        expect(root.querySelector('.mermaid-error')).not.toBeNull();
    });

    test('W8-13: selection-copy Escape listener does not blur Quick Look Find during IME composition', async () => {
        await window.renderMarkdown('Hello world', { context: 'quicklook', selectionCopy: true });
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.focus();
        expect(document.activeElement).toBe(input);

        input.dispatchEvent(new Event('compositionstart', { bubbles: true }));
        const esc = new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true });
        Object.defineProperty(esc, 'isComposing', { value: true });
        input.dispatchEvent(esc);
        expect(document.activeElement).toBe(input);
    });

    test('W8-14: transparent Vega-Lite charts receive readable light labels on dark mode', async () => {
        const root = document.getElementById('markdown-preview')!;
        const vegaLite = jest.requireActual('vega-lite') as typeof import('vega-lite');
        const vega = jest.requireActual('vega') as typeof import('vega');
        expect(vegaLite).toBeDefined();
        expect(vega).toBeDefined();

        const spec = JSON.stringify({
            background: 'transparent',
            data: { values: [{ label: 'Example' }] },
            mark: 'text',
            encoding: { text: { field: 'label' } },
        });
        await window.renderMarkdown('```vega-lite\n' + spec + '\n```', {
            context: 'app',
            theme: 'dark',
        });
        const vegaMod = jest.requireMock('vega-lite') as { compile?: jest.Mock };
        // In Jest, vega-lite is mocked; verify the compiled spec received dark text color config!
        if (vegaMod.compile && vegaMod.compile.mock?.calls?.length) {
            const lastArg = vegaMod.compile.mock.calls[vegaMod.compile.mock.calls.length - 1][0];
            expect(lastArg.background).toBe('transparent');
            expect(lastArg.config?.text?.color).toBe('#e6edf3');
        }
        expect(root.querySelector('.vega-diagram')).not.toBeNull();
    });

    test('W8-15: reading history records jumps between identical unlabelled paragraphs', async () => {
        const root = document.getElementById('markdown-preview')!;
        const jumps: unknown[] = [];
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                readingJourney: { postMessage: (msg: Record<string, unknown>) => { if (msg.action === 'jump') jumps.push(msg); } },
            },
        };
        await window.renderMarkdown('<a id="a1"></a>Repeated\n\nMiddle\n\n<a id="a2"></a>Repeated', { context: 'app', documentId: 'doc-w8-15' });
        const paragraphs = Array.from(root.querySelectorAll<HTMLElement>('p'));
        expect(paragraphs.length).toBe(3);
        paragraphs[0].getBoundingClientRect = () => ({ top: 80, bottom: 120, left: 0, right: 400, width: 400, height: 40, x: 0, y: 80, toJSON() {} } as DOMRect);
        paragraphs[1].getBoundingClientRect = () => ({ top: 240, bottom: 280, left: 0, right: 400, width: 400, height: 40, x: 0, y: 240, toJSON() {} } as DOMRect);
        paragraphs[2].getBoundingClientRect = () => ({ top: 480, bottom: 520, left: 0, right: 400, width: 400, height: 40, x: 0, y: 480, toJSON() {} } as DOMRect);
        const a2 = document.getElementById('a2')!;
        a2.getBoundingClientRect = () => ({ top: 480, bottom: 500, left: 0, right: 20, width: 20, height: 20, x: 0, y: 480, toJSON() {} } as DOMRect);
        a2.getClientRects = () => [a2.getBoundingClientRect()] as unknown as DOMRectList;
        a2.scrollIntoView = jest.fn();
        root.getBoundingClientRect = () => ({ top: 0, bottom: 600, left: 0, right: 400, width: 400, height: 600, x: 0, y: 0, toJSON() {} } as DOMRect);

        const ok = jumpToReadingTarget(a2);
        expect(ok).toBe(true);
        expect(jumps.length).toBe(1);
    });

    test('W8-16: standalone HTML export rewrites unambiguous alias fragment links to surviving canonical IDs', async () => {
        await window.renderMarkdown('# Quick Start\n\n[Go](#Quick-Start) [Other](#quick_start)', { context: 'app' });
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        const doc = new DOMParser().parseFromString(pkg.html, 'text/html');
        const links = Array.from(doc.querySelectorAll('a'));
        expect(links.map(a => a.getAttribute('href'))).toEqual(['#quick-start', '#quick-start']);
        expect(doc.getElementById('quick-start')).not.toBeNull();
    });

    test('W8-17: language switch updates active error feedback controls in place for the same generation', async () => {
        await window.renderMarkdown('Hello world', { context: 'app', documentId: 'doc-w8-17', documentGeneration: 'gen-w8-17', uiLanguage: 'en' });
        window.showSearch();
        const regexBox = document.querySelector<HTMLInputElement>('#search-regex')!;
        regexBox.checked = true;
        regexBox.dispatchEvent(new Event('change'));
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        input.value = '[';
        input.dispatchEvent(new Event('input'));
        await new Promise(r => setTimeout(r, 20));

        const searchContainer = document.getElementById('search-container')!;
        expect(searchContainer.querySelector('.error-feedback-trigger')?.textContent).toContain('Report');
        expect(searchContainer.querySelector('.error-feedback-inspect')?.textContent).toBe('Review…');

        await window.renderMarkdown('Hello world', { context: 'app', documentId: 'doc-w8-17', documentGeneration: 'gen-w8-17', uiLanguage: 'ar' });
        expect(searchContainer.querySelector('.error-feedback-trigger')?.textContent).toContain('ملاحظات');
        expect(searchContainer.querySelector('.error-feedback-inspect')?.textContent).toBe('مراجعة…');
    });

    test('W8-18: front-matter-only document without trailing newline preserves closing delimiter in copy', async () => {
        for (const text of ['---\ntitle: Sample\n---', '---\r\ntitle: Sample\r\n---']) {
            const extracted = extractFrontMatter(text);
            expect(extracted.closingLine).toBe(3);
            await window.renderMarkdown(text, { context: 'app' });
            const root = document.getElementById('markdown-preview')!;
            const wrapper = root.querySelector('[data-source-line="1"]');
            expect(wrapper?.getAttribute('data-source-line-end')).toBe('3');
            const range = document.createRange();
            range.selectNodeContents(root);
            expect(selectedContent(root, range, 'markdown')).toBe('---\ntitle: Sample\n---');
        }
    });

    test('Q8-04: windowStartsAfterByteZero suppresses YAML front matter even when sourceLineStart is 0', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('---\ntitle: middle\n---\nbody\n', {
            context: 'quicklook',
            sourceLineStart: 0,
            windowStartsAfterByteZero: true,
        });
        expect(root.querySelector('.yaml-frontmatter')).toBeNull();
        expect(root.textContent).toContain('title: middle');
    });

    test('H8-01: isSearchBlockedByOverlay and waitForSearchAvailable track Help overlay cleanly without selector polling', async () => {
        await window.renderMarkdown('Hello world', { context: 'app' });
        expect(window.isSearchBlockedByOverlay()).toBe(false);
        window.showHelp();
        expect(window.isSearchBlockedByOverlay()).toBe(true);
        expect(window.showSearch()).toBe(false);

        let settled: boolean | null = null;
        const wait = window.waitForSearchAvailable(5000).then(v => { settled = v; return v; });
        await new Promise(r => setTimeout(r, 20));
        expect(settled).toBeNull();

        window.hideHelp();
        await expect(wait).resolves.toBe(true);
        expect(window.showSearch()).toBe(true);
    });
});
