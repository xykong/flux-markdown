/**
 * Regression suite for Round 17 Codex Astra Max 6.3 web-renderer audit findings (W17-01 .. W17-17).
 */
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });
import { blockPlainText } from '../src/block-copy';
import { requestDiagramAction } from '../src/diagram-actions';
import { closeDiagramFocus } from '../src/diagram-focus';
import { exportDocumentHTML, exportDocumentHTMLPackage } from '../src/html-export';
import { getCurrentReadingZoom, requestPinchZoom, setReadingZoom } from '../src/reading-zoom';
import { headingPath } from '../src/reading-status';
import { SearchEngine } from '../src/search';
import '../src/index';

function mountShell(): HTMLElement {
    document.body.innerHTML =
        '<div id="reading-controls"></div>' +
        '<div id="reading-status"></div>' +
        '<div id="toc-container"></div>' +
        '<div id="search-container"></div>' +
        '<div id="collapse-btn-container"></div>' +
        '<div id="markdown-preview" class="markdown-body"></div>' +
        '<div id="loading-status"></div>';
    return document.getElementById('markdown-preview')!;
}

describe('Round 17 web-renderer regressions (W17-01..W17-17)', () => {
    beforeEach(() => {
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        mountShell();
        window.webkit = { messageHandlers: {} };
        window.resetDocumentSurface();
        window.setFeedbackGeneration('r17-gen');
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface();
        window.getSelection()?.removeAllRanges();
        jest.restoreAllMocks();
    });

    test('W17-01: YAML unsafe integer identifiers preserve exact digits in preview and exported HTML', async () => {
        const md = [
            '---',
            'order: 9007199254740993',
            'tracking: 1234567890123456789',
            'nested:',
            '  shipment: -9007199254740995',
            'small: 42',
            '---',
            '',
            '# Document',
        ].join('\n');
        await window.renderMarkdown(md);
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.textContent).toContain('9007199254740993');
        expect(preview.textContent).toContain('1234567890123456789');
        expect(preview.textContent).toContain('-9007199254740995');
        expect(preview.textContent).toContain('42');
        expect(preview.textContent).not.toContain('9007199254740992');
        expect(preview.textContent).not.toContain('1234567890123456800');

        const pkg = await exportDocumentHTMLPackage();
        const doc = new DOMParser().parseFromString(pkg.html, 'text/html');
        const exportedText = doc.body.textContent || '';
        expect(exportedText).toContain('9007199254740993');
        expect(exportedText).toContain('1234567890123456789');
        expect(exportedText).toContain('-9007199254740995');
    });

    test('W17-02: Saving a referenced SVG image preserves authored background in both light and dark themes', async () => {
        const rawSvg = '<svg xmlns="http://www.w3.org/2000/svg" width="150" height="60" style="background-color:#000"><text x="4" y="28" fill="white">Sample</text></svg>';
        const dataUri = `data:image/svg+xml;base64,${Buffer.from(rawSvg, 'utf8').toString('base64')}`;

        for (const theme of ['light', 'dark'] as const) {
            document.body.style.backgroundColor = theme === 'light' ? 'rgb(255, 255, 255)' : 'rgb(13, 17, 23)';
            const posted: Array<{ action: string; svg: string }> = [];
            window.webkit = {
                messageHandlers: {
                    diagramAction: { postMessage: (msg: Record<string, unknown>) => { posted.push({ action: String(msg.action), svg: String(msg.svg) }); } },
                },
            };
            await window.renderMarkdown('![Label](sample.svg)', {
                theme,
                imageData: { 'sample.svg': dataUri },
            });
            const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
            Object.defineProperty(img, 'complete', { value: true, configurable: true });
            Object.defineProperty(img, 'naturalWidth', { value: 150, configurable: true });
            Object.defineProperty(img, 'naturalHeight', { value: 60, configurable: true });
            img.dispatchEvent(new Event('load'));
            const host = img.closest('.svg-image-diagram') || img.parentElement!;
            requestDiagramAction(host, 'svg');

            expect(posted).toHaveLength(1);
            expect(posted[0].svg).not.toContain('rgb(255, 255, 255)');
            expect(posted[0].svg).not.toContain('rgb(13, 17, 23)');
            expect(posted[0].svg).toMatch(/background-color:\s*(?:#000|rgb\(0,\s*0,\s*0\))/i);
            expect(posted[0].svg).toContain('fill="white"');
        }
    });

    test('W17-03: Quick Look Follow matches full-render heading IDs on both authored-ID append orders', async () => {
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            documentId: 'w17-03-a',
            documentGeneration: 'g1',
        };

        // Order 1: Markdown heading first, appended explicit HTML `<h2 id="intro">` later.
        const doc1Base = '# Intro\n\n[read](#intro)\n';
        const doc1Tail = '\n<h2 id="intro">Preface</h2>\n';
        await window.renderMarkdown('warmup', baseOpts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(doc1Base, { ...baseOpts, renderVersion: 1 });
        await window.renderMarkdown(doc1Tail, { ...baseOpts, followAppendBase: doc1Base.length, renderVersion: 2 });

        const incIds1 = Array.from(document.querySelectorAll('#markdown-preview [id]')).map(el => [el.tagName, el.id, el.textContent?.trim()]);
        const uniqueIncIds1 = new Set(incIds1.map(x => x[1]));
        expect(uniqueIncIds1.size).toBe(incIds1.length);

        // Compare with fresh full render of final content.
        window.resetDocumentSurface();
        await window.renderMarkdown(doc1Base + doc1Tail, { context: 'quicklook', showLineNumbers: false, documentId: 'w17-03-a-full', documentGeneration: 'g2' });
        const fullIds1 = Array.from(document.querySelectorAll('#markdown-preview [id]')).map(el => [el.tagName, el.id, el.textContent?.trim()]);
        expect(incIds1).toEqual(fullIds1);

        // Order 2: Heading colliding with explicit HTML id first, then appended duplicate heading.
        window.resetDocumentSurface();
        const opts2 = { ...baseOpts, documentId: 'w17-03-b', documentGeneration: 'g3' };
        const doc2Base = "## Foo\n\n<div id='foo'>bar</div>\n\nhello";
        const doc2Tail = '\n\n## Foo';
        await window.renderMarkdown('warmup', opts2);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(doc2Base, { ...opts2, renderVersion: 1 });
        await window.renderMarkdown(doc2Tail, { ...opts2, followAppendBase: doc2Base.length, renderVersion: 2 });
        const incIds2 = Array.from(document.querySelectorAll('#markdown-preview [id]')).map(el => [el.tagName, el.id]);

        window.resetDocumentSurface();
        await window.renderMarkdown(doc2Base + doc2Tail, { context: 'quicklook', showLineNumbers: false, documentId: 'w17-03-b-full', documentGeneration: 'g4' });
        const fullIds2 = Array.from(document.querySelectorAll('#markdown-preview [id]')).map(el => [el.tagName, el.id]);
        expect(incIds2).toEqual(fullIds2);
    });

    test('W17-04: Incremental Follow on Arabic document with long English YAML frontmatter stays RTL in preview and export', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            language: 'en',
            documentId: 'w17-04',
            documentGeneration: 'g1',
        };
        const base = '---\ntitle: A very long English document about gardening and botany\n---\nمرحبا\n\nعالم';
        const tail = '\n\nنص';
        await window.renderMarkdown('warmup', opts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(base, { ...opts, renderVersion: 1 });
        expect(document.getElementById('markdown-preview')!.getAttribute('dir')).toBe('rtl');

        await window.renderMarkdown(tail, { ...opts, followAppendBase: base.length, renderVersion: 2 });
        expect(document.getElementById('markdown-preview')!.getAttribute('dir')).toBe('rtl');

        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.html).toMatch(/id="markdown-preview"[^>]*dir="rtl"/);
    });

    test('W17-05: Incremental Follow preserves manual blockquote expand and collapse decisions on surviving nodes', async () => {
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            showLineNumbers: false,
            collapseBlockquotes: true,
            documentId: 'w17-05-a',
            documentGeneration: 'g1',
        };
        const base = '> quoted passage\n\nold tail';
        const tail = '\n\nnew paragraph';

        await window.renderMarkdown('warmup', opts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(base, { ...opts, renderVersion: 1 });
        const quote = document.querySelector<HTMLElement>('#markdown-preview blockquote')!;
        expect(quote.style.display).toBe('none');

        // Expand individual quote manually.
        const placeholder = document.querySelector<HTMLButtonElement>('#markdown-preview .blockquote-placeholder')!;
        placeholder.click();
        expect(quote.style.display).not.toBe('none');

        // Incremental Follow append must keep the exact same surviving quote expanded!
        await window.renderMarkdown(tail, { ...opts, followAppendBase: base.length, renderVersion: 2 });
        const survivingQuote = document.querySelector<HTMLElement>('#markdown-preview blockquote')!;
        expect(survivingQuote).toBe(quote);
        expect(survivingQuote.style.display).not.toBe('none');
        expect(document.querySelector('#markdown-preview .blockquote-placeholder')).toBeNull();

        // Reverse direction: initial collapse off, user manually collapses via toggle, append must keep it collapsed!
        window.resetDocumentSurface();
        const opts2 = { ...opts, collapseBlockquotes: false, documentId: 'w17-05-b', documentGeneration: 'g2' };
        await window.renderMarkdown('warmup', opts2);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(base, { ...opts2, renderVersion: 1 });
        const quote2 = document.querySelector<HTMLElement>('#markdown-preview blockquote')!;
        expect(quote2.style.display).not.toBe('none');

        document.querySelector<HTMLButtonElement>('#collapse-btn-container .blockquote-collapse-toggle')!.click();
        expect(quote2.style.display).toBe('none');

        await window.renderMarkdown(tail, { ...opts2, followAppendBase: base.length, renderVersion: 2 });
        const survivingQuote2 = document.querySelector<HTMLElement>('#markdown-preview blockquote')!;
        expect(survivingQuote2).toBe(quote2);
        expect(survivingQuote2.style.display).toBe('none');
    });

    test('W17-06: Currency amount before parenthesized formula does not steal the formula opener', async () => {
        await window.renderMarkdown('Price $5 ($x$).');
        const preview = document.getElementById('markdown-preview')!;
        const mathNodes = Array.from(preview.querySelectorAll('.flux-math-source'));
        expect(mathNodes).toHaveLength(1);
        expect(preview.textContent).toContain('Price $5 (');
        expect(preview.textContent).not.toContain('x$).');

        // Positive control: `$5 + x$` remains valid inline math.
        await window.renderMarkdown('Total: $5 + x$.');
        expect(document.querySelectorAll('#markdown-preview .flux-math-source')).toHaveLength(1);
    });

    test('W17-07: Unmatched display opener does not swallow heading and later multiline equation', async () => {
        await window.renderMarkdown('$$unclosed\n\n# Heading Two\n\n$$\nx+1\n$$');
        const preview = document.getElementById('markdown-preview')!;
        const h1 = preview.querySelector('h1');
        expect(h1).toBeTruthy();
        expect(h1?.textContent?.trim()).toBe('Heading Two');
        const mathBlocks = preview.querySelectorAll('div.flux-math-source');
        expect(mathBlocks).toHaveLength(1);
        expect(preview.querySelector('.flux-math-error')).toBeNull();
    });

    test('W17-08: Printing preserves preview selection across two Find highlights and inside math-grouped headings', async () => {
        // Case 1: Selection spanning two Find highlights.
        await window.renderMarkdown('First alpha end.\n\nSecond alpha end.', { context: 'app' });
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));

        const marks = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview .search-highlight'));
        expect(marks.length).toBe(2);
        const sel = window.getSelection()!;
        const range = document.createRange();
        range.setStart(marks[0].firstChild!, 1);
        range.setEnd(marks[1].firstChild!, 3);
        sel.removeAllRanges();
        sel.addRange(range);
        const beforeText = sel.toString();
        expect(beforeText).toContain('lpha end.');
        expect(beforeText).toContain('Second alp');

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(window.getSelection()!.toString()).toBe(beforeText);

        // Case 2: Selection inside heading grouped by prepareMathPrint with Find closed.
        window.hideSearch!();
        await window.renderMarkdown('# Heading\n\n$$x$$', { context: 'app' });
        const h1Text = document.querySelector('#markdown-preview h1')!.firstChild!;
        const r2 = document.createRange();
        r2.setStart(h1Text, 0);
        r2.setEnd(h1Text, 3);
        sel.removeAllRanges();
        sel.addRange(r2);
        expect(sel.toString()).toBe('Hea');

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(window.getSelection()!.toString()).toBe('Hea');
    });

    test('W17-09: Pending document pinch gesture survives a completing same-document refresh', async () => {
        const queuedFrames: FrameRequestCallback[] = [];
        let nextFrameId = 1;
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation((cb: FrameRequestCallback) => {
            queuedFrames.push(cb);
            return nextFrameId++;
        });
        jest.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => {});

        await window.renderMarkdown('# Doc\n\nBody', { context: 'app', documentId: 'w17-09' });
        expect(getCurrentReadingZoom()).toBe(1);
        const origElementFromPoint = document.elementFromPoint;
        document.elementFromPoint = () => document.querySelector('#markdown-preview p');
        try {
            // Start a same-document refresh and enqueue a pinch gesture before completion.
            const refreshPromise = window.renderMarkdown('# Doc\n\nUpdated body', { context: 'app', documentId: 'w17-09' });
            const returned = requestPinchZoom(1, 0.5, { gesture: 42, x: 1, y: 1, finished: true });
            expect(returned).toBe(1.5);
            await refreshPromise;

            // Drain queued frames; the pending 1.5x pinch MUST apply instead of snapping back to 1x!
            while (queuedFrames.length > 0) {
                const cb = queuedFrames.shift()!;
                cb(performance.now());
            }
            expect(getCurrentReadingZoom()).toBe(1.5);
        } finally {
            document.elementFromPoint = origElementFromPoint;
        }
    });

    test('W17-10: Standalone HTML export preserves leading blank line in raw <pre> while leaving <pre><code> intact', async () => {
        await window.renderMarkdown('<pre>\n\nfirst\nsecond</pre>\n\n```\ncode1\ncode2\n```');
        const livePre = document.querySelector<HTMLPreElement>('#markdown-preview > pre')!;
        expect(livePre.textContent).toBe('\nfirst\nsecond');

        const pkg = await exportDocumentHTMLPackage();
        const parsedPkg = new DOMParser().parseFromString(pkg.html, 'text/html');
        expect(parsedPkg.querySelector('#markdown-preview > pre')?.textContent).toBe('\nfirst\nsecond');

        const standalone = await exportDocumentHTML();
        const parsedStandalone = new DOMParser().parseFromString(standalone, 'text/html');
        expect(parsedStandalone.querySelector('#markdown-preview > pre')?.textContent).toBe('\nfirst\nsecond');
        expect(parsedStandalone.querySelector('#markdown-preview pre code')?.textContent).toContain('code1\ncode2');
    });

    test('W17-11: Inline code inside Markdown image alt text is preserved in alt attribute and plain-text copy', async () => {
        await window.renderMarkdown('![Press `Enter` now](keyboard.png)\n\n![`Escape`](esc.png)');
        const imgs = Array.from(document.querySelectorAll<HTMLImageElement>('#markdown-preview img'));
        expect(imgs).toHaveLength(2);
        expect(imgs[0].getAttribute('alt')).toBe('Press Enter now');
        expect(imgs[1].getAttribute('alt')).toBe('Escape');
        expect(blockPlainText(imgs[0].closest('p')!)).toBe('Press Enter now');
        expect(blockPlainText(imgs[1].closest('p')!)).toBe('Escape');
    });

    test('W17-12: Plain-text copy distinguishes checked and unchecked task-list items including inside blockquotes', async () => {
        await window.renderMarkdown('- [x] Done task\n- [ ] Open task\n\n> - [x] Quoted done\n> - [ ] Quoted open', {
            context: 'app',
            defaultCopyFormat: 'plain-text',
        });
        const list = document.querySelector('#markdown-preview > ul')!;
        expect(blockPlainText(list)).toBe('[x] Done task\n[ ] Open task');

        const quote = document.querySelector('#markdown-preview > blockquote')!;
        expect(blockPlainText(quote)).toBe('[x] Quoted done\n[ ] Quoted open');
    });

    test('W17-13 & W17-16: Source View Find matches whitespace-only lines and literal Find supports Unicode case folding', async () => {
        // W17-13: Source View whitespace-only lines (`    ` and `\t`).
        await window.renderSource('alpha\n    \nbeta\n\t\ngamma', 'github');
        const preview = document.getElementById('markdown-preview')!;
        const engine = new SearchEngine();

        const regexCount = engine.search('^\\s+$', { useRegex: true, caseSensitive: false, wholeWord: false });
        expect(regexCount).toBe(2);
        expect(preview.querySelectorAll('.search-highlight')).toHaveLength(2);

        const literalSpacesCount = engine.search('    ', { useRegex: false, caseSensitive: false, wholeWord: false });
        expect(literalSpacesCount).toBe(1);
        engine.clear();

        // W17-16: Supplementary-plane Deseret case folding in literal Find (`𐐨` U+10428 vs `𐐀` U+10400).
        await window.renderMarkdown('\u{10400} \u{10428} \u{10400}', { context: 'app' });
        const ciCount = engine.search('\u{10428}', { useRegex: false, caseSensitive: false, wholeWord: false });
        expect(ciCount).toBe(3);
        const csCount = engine.search('\u{10428}', { useRegex: false, caseSensitive: true, wholeWord: false });
        expect(csCount).toBe(1);
        engine.clear();
    });

    test('W17-17: Image-only and mixed headings preserve image alt text in reading position headingPath', async () => {
        await window.renderMarkdown('# ![Setup](icon.png)\n\nBody\n\n## Start ![Details](det.png)\n\nMore', { context: 'app' });
        const headings = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview h1, #markdown-preview h2'));
        expect(headings).toHaveLength(2);
        expect(headingPath(headings, headings[0])).toEqual(['Setup']);
        expect(headingPath(headings, headings[1])).toEqual(['Setup', 'Start Details']);

        const tocLabels = Array.from(document.querySelectorAll('#toc-container a.toc-link')).map(a => a.textContent?.trim());
        expect(tocLabels).toEqual(['Setup', 'Start Details']);
    });
});
