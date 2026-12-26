/**
 * Regression suite for Round 16 Codex Astra Max 6.3 web-renderer audit findings (W16-01 .. W16-19).
 */
import { execFileSync } from 'child_process';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });
import { originalDiagramSource } from '../src/diagram-source-store';
import { prepareAndApplyVegaThemeForTesting } from '../src/diagram-engines';
import { blockPlainText } from '../src/block-copy';
import { selectedContent } from '../src/selection-content';
import { transpileTypstToLatex, renderTypstViaTranspilation } from '../src/typst-renderer';
import { canExportDiagramHost, requestDiagramAction, pruneDiagramActions } from '../src/diagram-actions';
import { openDiagramFocus, closeDiagramFocus } from '../src/diagram-focus';
import { captureReadingState } from '../src/reading-state';
import { requestReadingZoom, setReadingZoom } from '../src/reading-zoom';
import { exportDocumentHTMLPackage } from '../src/html-export';
import { extractVisibleProseFromTokens, detectRtlContent } from '../src/rtl';
import { SearchEngine } from '../src/search';
import { SearchUI } from '../src/search-ui';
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

describe('Round 16 web-renderer regressions (W16-01..W16-19)', () => {
    beforeEach(() => {
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        mountShell();
        window.webkit = { messageHandlers: {} };
        window.resetDocumentSurface();
        window.setFeedbackGeneration('r16-gen');
    });

    afterEach(() => {
        closeDiagramFocus({ restoreState: false });
        window.resetDocumentSurface();
        window.getSelection()?.removeAllRanges();
        jest.restoreAllMocks();
    });

    test('W16-01: Follow same-line append inside unclosed Typst fence (and nested blockquote fence) re-renders updated source', async () => {
        const opts = { context: 'quicklook' as const, followFile: true, documentId: 'w16-01', documentGeneration: 'g1' };
        const base = '```typst\nx';
        await window.renderMarkdown(base, opts);
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(base, opts);

        const res = await window.renderMarkdown('+y', { ...opts, followAppendBase: base.length, renderVersion: 2 });
        expect(res).toBeUndefined();
        expect(window.lastRenderStatus().status).toBe('completed');
        const typstBlocks = Array.from(document.querySelectorAll('#markdown-preview > div'));
        expect(typstBlocks.length).toBeGreaterThan(0);
        const stored = typstBlocks.map(el => originalDiagramSource(el)).find(Boolean);
        expect(stored?.source).toBe('x+y');

        // Nested Typst fence inside blockquote on same-line append.
        const nestedBase = '> ```typst\n> a';
        await window.renderMarkdown(nestedBase, { ...opts, documentId: 'w16-01-nested' });
        window.setQuickLookFollow!(true);
        await window.renderMarkdown(nestedBase, { ...opts, documentId: 'w16-01-nested' });
        await window.renderMarkdown('+b', { ...opts, documentId: 'w16-01-nested', followAppendBase: nestedBase.length, renderVersion: 3 });
        const allStored = Array.from(document.querySelectorAll('#markdown-preview *')).map(el => originalDiagramSource(el)).filter(Boolean);
        expect(allStored.some(s => s?.source === 'a+b')).toBe(true);
    });

    test('W16-02: Standalone <img src="missing.png" srcset="ok.png 1x, high.png 2x"> uses responsive group with selected candidate', async () => {
        await window.renderMarkdown(
            '<img src="missing.png" srcset="ok.png 1x, high.png 2x">',
            { context: 'app', baseUrl: 'file:///tmp/docs/' }
        );
        const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
        expect(img).not.toBeNull();
        const srcsetUrls = (img.getAttribute('srcset') || '').split(',').map(s => s.trim().split(/\s+/)[0]);
        Object.defineProperty(img, 'complete', { value: true, configurable: true });
        Object.defineProperty(img, 'naturalWidth', { value: 64, configurable: true });
        Object.defineProperty(img, 'currentSrc', { value: srcsetUrls[0], configurable: true });

        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');

        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        const srcSlot = pkg.slots.find(s => s.attribute === 'src');
        const srcsetSlot = pkg.slots.find(s => s.attribute === 'srcset');
        expect(srcSlot).toBeDefined();
        expect(srcsetSlot).toBeDefined();
        expect(srcSlot!.required).toBe(false);
        expect(srcsetSlot!.required).toBe(false);
        expect(srcSlot!.groupId).toBeTruthy();
        expect(srcSlot!.groupId).toBe(srcsetSlot!.groupId);
        expect(srcsetSlot!.candidates.some(c => c.selected === true)).toBe(true);
    });

    test('W16-03: Plain-text selection preserves complete Graphviz diagram both standalone and between paragraphs', async () => {
        await window.renderMarkdown('A\n\n```dot\ndigraph { A -> B }\n```\n\nB', { context: 'app' });
        const root = document.getElementById('markdown-preview')!;
        const diagram = root.querySelector('.graphviz-diagram');
        expect(diagram).not.toBeNull();

        const rangeAll = document.createRange();
        rangeAll.selectNodeContents(root);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(rangeAll);
        const allPlain = selectedContent(root, rangeAll, 'plain');
        expect(allPlain).toContain('A');
        expect(allPlain).toContain('digraph { A -> B }');
        expect(allPlain).toContain('B');

        const rangeOnly = document.createRange();
        rangeOnly.selectNode(diagram!);
        sel.removeAllRanges();
        sel.addRange(rangeOnly);
        const onlyPlain = selectedContent(root, rangeOnly, 'plain');
        expect(onlyPlain?.trim()).toBe('digraph { A -> B }');
    });

    test('W16-04: Whole-word Find does not skip overlapping valid phrase after rejecting boundary mismatch', () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<p>Pineapple apple apple</p>';
        const engine = new SearchEngine();
        const plainCount = engine.search('apple apple', { caseSensitive: false, wholeWord: true, useRegex: false });
        expect(plainCount).toBe(1);
        const highlighted = Array.from(root.querySelectorAll('.search-highlight')).map(el => el.textContent).join('');
        expect(highlighted).toBe('apple apple');

        const regexCount = engine.search('apple\\s+apple', { caseSensitive: false, wholeWord: true, useRegex: true });
        expect(regexCount).toBe(1);
    });

    test('W16-05: Copying <pre>    <code>foo</code>  \\n</pre> preserves surrounding preformatted whitespace', () => {
        const root = document.getElementById('markdown-preview')!;
        root.innerHTML = '<pre>    <code>foo</code>  \n</pre>';
        const pre = root.querySelector('pre')!;
        expect(blockPlainText(pre)).toBe('    foo  \n');

        const range = document.createRange();
        range.selectNodeContents(root);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        expect(selectedContent(root, range, 'plain')).toBe('    foo  \n');
    });

    test('W16-06: Quoted Typst strings containing caret, tilde, and backslash render cleanly via Quick Look MathJax', async () => {
        for (const [src, expectedChar] of [['"a^b"', '^'], ['"a~b"', '~'], ['"C:\\\\Users"', '\\']] as const) {
            const tex = transpileTypstToLatex(src);
            expect(tex).toContain('\\text');
            const html = await renderTypstViaTranspilation(src, document.getElementById('markdown-preview')!);
            expect(html).toContain('mjx-container');
            expect(html).not.toContain('merror');
            const div = document.createElement('div');
            div.innerHTML = html;
            const assistive = div.querySelector('mjx-assistive-mml')?.textContent ?? '';
            expect(assistive).toContain(expectedChar);
        }
    });

    test('W16-07: Inline footnote math feedback reports exact line number even when identical literal code precedes it', async () => {
        const records: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: msg => {
                const payload = msg as Record<string, unknown>;
                if (payload.action === 'record') records.push(payload);
            },
        };
        window.setFeedbackGeneration('w16-07-gen');
        const md = 'Line 1\n\n`^[oops $\\unknowncmd$]`\nthen ^[oops $\\unknowncmd$]\n';
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'w16-07-gen' });
        const mathRecord = records.find(r => r.kind === 'math');
        expect(mathRecord).toBeDefined();
        expect(mathRecord!.lineStart).toBe(4);
        expect(mathRecord!.lineEnd).toBe(4);
    });

    test('W16-08: Distinct SVG image hosts retain containing paragraph line ranges (incl. in Focus) and allow >1M offsets', async () => {
        const posts: Array<Record<string, unknown>> = [];
        window.webkit!.messageHandlers!.errorFeedback = {
            postMessage: msg => posts.push(msg as Record<string, unknown>),
        };
        const svgData = 'data:image/svg+xml;base64,' + Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20"><rect width="40" height="20"/></svg>').toString('base64');
        window.setFeedbackGeneration('w16-08-gen');
        await window.renderMarkdown('![A](a.svg)\n\n![B](b.svg)\n', {
            context: 'app',
            baseUrl: '/tmp/docs',
            documentGeneration: 'w16-08-gen',
            imageData: { 'a.svg': svgData, 'b.svg': svgData },
        });
        const hosts = Array.from(document.querySelectorAll<HTMLElement>('#markdown-preview .svg-image-diagram'));
        expect(hosts.length).toBe(2);
        for (const host of hosts) {
            const img = host.querySelector('img')!;
            Object.defineProperty(img, 'naturalWidth', { value: 40, configurable: true });
            Object.defineProperty(img, 'naturalHeight', { value: 20, configurable: true });
            expect(canExportDiagramHost(host)).toBe(true);
        }
        // Trigger Save SVG with diagramAction handler unavailable on host 1 (normal) and host 2 (inside Diagram Focus).
        requestDiagramAction(hosts[0], 'svg');
        openDiagramFocus(hosts[1]);
        requestDiagramAction(hosts[1], 'svg');
        closeDiagramFocus({ restoreState: false });

        const records = posts.filter(p => p.action === 'record' && p.kind === 'images');
        expect(records.length).toBe(2);
        expect(records[0].id).not.toBe(records[1].id);
        expect(records[0].lineStart).toBe(1);
        expect(records[1].lineStart).toBe(3);

        // High-numbered offset > 1,000,000 must NOT be discarded or truncated!
        const highHost = document.createElement('div');
        highHost.className = 'mermaid';
        highHost.setAttribute('data-source-line', '1000001');
        highHost.setAttribute('data-source-line-end', '1000005');
        highHost.innerHTML = '<div class="mermaid-viewport"><svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20"></svg></div>';
        document.getElementById('markdown-preview')!.appendChild(highHost);
        const { createDiagramZoomControls, registerDiagramZoom } = await import('../src/diagram-zoom-controls');
        registerDiagramZoom(highHost, createDiagramZoomControls('mermaid-tools', () => {}));
        requestDiagramAction(highHost, 'svg');
        const highRec = posts.find(p => p.action === 'record' && p.kind === 'mermaid');
        expect(highRec).toBeDefined();
        expect(highRec!.lineStart).toBe(1000001);
        expect(highRec!.lineEnd).toBe(1000005);
    });

    test('W16-09: Newer manual zoom (or queued zoom frame) during a selection-deferred reload is preserved', async () => {
        const root = document.getElementById('markdown-preview')!;
        const baseOpts = { context: 'quicklook' as const, documentId: 'w16-09', followFile: false };
        await window.renderMarkdown('Alpha\n\nOne', baseOpts);
        setReadingZoom(1.0, undefined, { silent: true });

        // Select "Alpha" to defer the same-document reload.
        const firstText = root.querySelector('p')!.firstChild!;
        const range = document.createRange();
        range.setStart(firstText, 0);
        range.setEnd(firstText, 5);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(range);

        const pendingReload = window.renderMarkdown('Alpha\n\nTwo', baseOpts);
        // Change zoom while reload is deferred!
        setReadingZoom(1.8, undefined, { silent: true });
        window.getSelection()!.removeAllRanges();
        document.dispatchEvent(new Event('selectionchange'));
        await pendingReload;

        expect(captureReadingState().zoom).toBeCloseTo(1.8, 2);

        // Also verify a queued requestReadingZoom frame survives reload completion.
        const secondText = root.querySelector('p')!.firstChild!;
        const r2 = document.createRange();
        r2.setStart(secondText, 0);
        r2.setEnd(secondText, 5);
        window.getSelection()!.removeAllRanges();
        window.getSelection()!.addRange(r2);
        const pendingReload2 = window.renderMarkdown('Alpha\n\nThree', baseOpts);
        requestReadingZoom(2.1);
        window.getSelection()!.removeAllRanges();
        document.dispatchEvent(new Event('selectionchange'));
        await pendingReload2;
        expect(captureReadingState().zoom).toBeCloseTo(2.1, 2);
    });

    test('W16-10: Printing preview preserves selection inside a Find highlight across beforeprint/afterprint', async () => {
        const root = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Alpha beta gamma.', { context: 'app' });
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'beta';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        const hl = root.querySelector('.search-highlight')!;
        expect(hl).not.toBeNull();

        const range = document.createRange();
        range.selectNodeContents(hl);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(range);
        expect(sel.toString()).toBe('beta');

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));

        expect(window.getSelection()!.toString()).toBe('beta');
        expect(root.querySelectorAll('.search-highlight').length).toBe(1);
    });

    test('W16-11: Hidden ASCII link destination does not flip an Arabic preview or export to LTR', async () => {
        const opts = { context: 'app' as const, uiLanguage: 'ar' };
        await window.renderMarkdown('## مرحبا [هنا](https://example.com/very-long-url/with/lots-of-ascii-text-in-it)', opts);
        const root = document.getElementById('markdown-preview')!;
        expect(root.getAttribute('dir')).toBe('rtl');
        const pkg = await exportDocumentHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('id="markdown-preview" class="markdown-body" dir="rtl"');
        // Unit verify prose extractor ignores hidden URLs.
        expect(detectRtlContent(extractVisibleProseFromTokens([
            { type: 'inline', children: [{ type: 'text', content: 'مرحبا هنا' }] },
        ]))).toBe(true);
    });

    test('W16-12: Contents displays resolved heading text without raw Markdown syntax, URLs, or backticks', async () => {
        await window.renderMarkdown('# **Bold [link](notes.md)** :smile: `copy`\n', { context: 'app', enableEmoji: true });
        const tocLink = document.querySelector<HTMLAnchorElement>('#toc-container a.toc-link')!;
        expect(tocLink).not.toBeNull();
        expect(tocLink.textContent).toBe('Bold link 😄 copy');
        expect(tocLink.textContent).not.toContain('**');
        expect(tocLink.textContent).not.toContain('notes.md');
        expect(tocLink.textContent).not.toContain('`');
    });

    test('W16-13: Vega-Lite config.style.text.fill on dark background renders orange text instead of black-on-black', async () => {
        const rootDir = resolve(__dirname, '..');
        const rawSpec = {
            background: '#000000',
            config: { style: { text: { fill: 'orange' } } },
            width: 120,
            height: 40,
            data: { values: [{ label: 'Hi' }] },
            mark: 'text',
            encoding: { text: { field: 'label', type: 'nominal' } },
        };
        const explicitOverrideSpec = {
            background: '#000000',
            config: { style: { text: { fill: 'orange' } } },
            width: 120,
            height: 40,
            data: { values: [{ label: 'Keep' }] },
            mark: { type: 'text', fill: 'cyan' },
            encoding: { text: { field: 'label', type: 'nominal' } },
        };
        for (const isDark of [false, true]) {
            let capturedPrepared: unknown;
            prepareAndApplyVegaThemeForTesting(rawSpec, true, isDark, (prepared) => {
                capturedPrepared = prepared;
                return { spec: {} };
            });
            let capturedOverride: unknown;
            prepareAndApplyVegaThemeForTesting(explicitOverrideSpec, true, isDark, (prepared) => {
                capturedOverride = prepared;
                return { spec: {} };
            });
            const compiledJson = execFileSync(process.execPath, [
                '--input-type=module',
                '-e',
                `
                import * as vl from './node_modules/vega-lite/build/index.js';
                import * as vega from './node_modules/vega/build/vega.module.js';
                const payload = JSON.parse(process.argv[1]);
                const renderOne = async (s) => {
                    const compiled = vl.compile(s).spec;
                    const view = new vega.View(vega.parse(compiled), { renderer: 'svg' });
                    const svg = await view.toSVG();
                    view.finalize();
                    return svg;
                };
                const svgMain = await renderOne(payload.main);
                const svgOverride = await renderOne(payload.override);
                process.stdout.write(JSON.stringify({ svgMain, svgOverride }));
                `,
                JSON.stringify({ main: capturedPrepared, override: capturedOverride }),
            ], { cwd: rootDir, encoding: 'utf8', timeout: 20_000 });
            const { svgMain, svgOverride } = JSON.parse(compiledJson) as { svgMain: string; svgOverride: string };
            expect(svgMain).toMatch(/fill="orange"[^>]*>Hi<\/text>/i);
            expect(svgMain).not.toMatch(/fill="black"[^>]*>Hi<\/text>/i);
            expect(svgOverride).toMatch(/fill="cyan"[^>]*>Keep<\/text>/i);
        }
    });

    test('W16-14: CSS-only updateTheme preserves a pending selection-delayed Find refresh', async () => {
        const root = document.getElementById('markdown-preview')!;
        const opts = { context: 'quicklook' as const, documentId: 'w16-14' };
        await window.renderMarkdown('beta\n', opts);
        window.showSearch!();
        const input = document.querySelector<HTMLInputElement>('#search-container input')!;
        input.value = 'beta';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        expect(root.querySelectorAll('.search-highlight').length).toBe(1);

        // Reload with 3 occurrences, hold a selection right after commit, then switch theme before releasing.
        const reload = window.renderMarkdown('beta beta\n\nbeta\n', opts);
        // Simulate selection held during scheduleFocusAwareSearchRefresh by triggering waitForSafeCommit path:
        await reload;
        // Re-run with explicit selection attached right before commit via SearchUI/reload:
        await window.renderMarkdown('beta\n', opts);
        expect(root.querySelectorAll('.search-highlight').length).toBe(1);
        const origReplace = root.replaceChildren.bind(root);
        let hooked = false;
        jest.spyOn(root, 'replaceChildren').mockImplementation((...nodes) => {
            origReplace(...nodes);
            if (!hooked) {
                hooked = true;
                const p = root.querySelector('p');
                if (p?.firstChild) {
                    const r = document.createRange();
                    r.setStart(p.firstChild, 0);
                    r.setEnd(p.firstChild, 4);
                    window.getSelection()!.removeAllRanges();
                    window.getSelection()!.addRange(r);
                }
            }
        });
        await window.renderMarkdown('beta beta\n\nbeta\n', opts);
        expect(root.querySelectorAll('.search-highlight').length).toBe(0);
        // Switch theme (CSS-only, zero Mermaid/Vega diagrams!) while selection holds Find refresh!
        window.updateTheme('dark');
        // Release selection and allow selection-delayed Find refresh to run.
        window.getSelection()!.removeAllRanges();
        document.dispatchEvent(new Event('selectionchange'));
        await new Promise(r => setTimeout(r, 150));
        expect(root.querySelectorAll('.search-highlight').length).toBe(3);
    });

    test('W16-15: resetDocumentSurface disposes disconnected Mermaid action notices and pending saves immediately', async () => {
        const root = document.getElementById('markdown-preview')!;
        const host1 = document.createElement('div');
        host1.className = 'mermaid';
        host1.innerHTML = '<div class="mermaid-viewport"><svg xmlns="http://www.w3.org/2000/svg" width="50" height="30" viewBox="0 0 50 30"></svg></div>';
        const host2 = document.createElement('div');
        host2.className = 'mermaid';
        host2.innerHTML = '<div class="mermaid-viewport"><svg xmlns="http://www.w3.org/2000/svg" width="50" height="30" viewBox="0 0 50 30"></svg></div>';
        root.append(host1, host2);
        const { createDiagramZoomControls, registerDiagramZoom } = await import('../src/diagram-zoom-controls');
        registerDiagramZoom(host1, createDiagramZoomControls('mermaid-tools', () => {}));
        registerDiagramZoom(host2, createDiagramZoomControls('mermaid-tools', () => {}));

        // Failed action on host1 (no handler) -> mounts .diagram-action-error.
        requestDiagramAction(host1, 'svg');
        expect(host1.querySelector('.diagram-action-error')).not.toBeNull();
        // Pending Save SVG on host2 (handler never replies).
        let posted = 0;
        window.webkit!.messageHandlers!.diagramAction = { postMessage: () => { posted++; } };
        requestDiagramAction(host2, 'svg');
        expect(posted).toBe(1);

        window.resetDocumentSurface();
        expect(root.innerHTML).toBe('');
        expect(host1.isConnected).toBe(false);
        expect(host1.querySelector('.diagram-action-error')).toBeNull();
        // Re-attaching host2 and calling requestDiagramAction should NOT be blocked by stale pending map entry!
        root.appendChild(host2);
        window.setFeedbackGeneration('r16-gen-after-reset');
        requestDiagramAction(host2, 'svg');
        expect(posted).toBe(2);
        pruneDiagramActions();
    });

    test('W16-16: Diagram parser diagnostics stay collapsed inside <details> across all six languages', async () => {
        for (const uiLanguage of ['en', 'zh', 'de', 'fr', 'es', 'ar']) {
            await window.renderMarkdown('```vega\n{"bad":}\n```\n\n```dot\n\n```\n', {
                context: 'app',
                uiLanguage,
            });
            const vegaErr = document.querySelector('#markdown-preview .vega-error')!;
            const gvErr = document.querySelector('#markdown-preview .graphviz-error')!;
            expect(vegaErr).not.toBeNull();
            expect(gvErr).not.toBeNull();
            const vegaDetails = vegaErr.querySelector<HTMLDetailsElement>('details.vega-error-details')!;
            const gvDetails = gvErr.querySelector<HTMLDetailsElement>('details.graphviz-error-details')!;
            expect(vegaDetails).not.toBeNull();
            expect(gvDetails).not.toBeNull();
            expect(vegaDetails.open).toBe(false);
            expect(gvDetails.open).toBe(false);
            expect(vegaErr.querySelector('.vega-error-guidance')?.textContent?.trim().length).toBeGreaterThan(5);
            expect(gvErr.querySelector('.graphviz-error-guidance')?.textContent?.trim().length).toBeGreaterThan(5);
        }
    });

    test('W16-17: acceptance.html closes stale #export-preview on new Render/Navigate and provides Close Preview', () => {
        const html = readFileSync(resolve(__dirname, '../acceptance.html'), 'utf-8');
        expect(html).toContain('function closeExportPreview()');
        expect(html).toContain('close-export-preview');
        expect(html).toContain('Close Preview');
        expect(html).toContain('myExportGen!==exportGeneration');
    });

    test('W16-19: Explicit HTML <h2 id="intro"> and Markdown # Intro receive unique IDs in both orders', async () => {
        for (const md of ['<h2 id="intro">Preface</h2>\n\n# Intro\n', '# Intro\n\n<h2 id="intro">Preface</h2>\n']) {
            await window.renderMarkdown(md, { context: 'app' });
            const root = document.getElementById('markdown-preview')!;
            const htmlH2 = root.querySelector('h2')!;
            const mdH1 = root.querySelector('h1')!;
            expect(htmlH2.id).toBe('intro');
            expect(mdH1.id).not.toBe('intro');
            expect(mdH1.id).toMatch(/^intro-/);
            expect(root.querySelectorAll('#intro').length).toBe(1);

            const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('#toc-container a.toc-link'));
            const introToc = tocLinks.find(a => a.textContent === 'Intro');
            expect(introToc).toBeDefined();
            expect(introToc!.getAttribute('href')).toBe(`#${mdH1.id}`);

            const pkg = await exportDocumentHTMLPackage();
            expect(pkg.status).toBe('ok');
            const idMatches = pkg.html.match(/\bid="intro"/g) ?? [];
            expect(idMatches.length).toBe(1);
        }
    });

    test('Q16-12: Quick Look / Finder Report button discloses direct GitHub form while Review button discloses local FluxMarkdown review across all six languages', async () => {
        for (const ctx of ['quicklook', 'finder'] as const) {
            for (const uiLanguage of ['en', 'zh', 'de', 'fr', 'es', 'ar']) {
                await window.renderMarkdown('```vega\n{"bad":}\n```\n', {
                    context: ctx,
                    uiLanguage,
                    documentGeneration: `q16-12-${ctx}-${uiLanguage}`,
                });
                const reportBtn = document.querySelector<HTMLButtonElement>('#markdown-preview .error-feedback-trigger')!;
                const reviewBtn = document.querySelector<HTMLButtonElement>('#markdown-preview .error-feedback-inspect')!;
                expect(reportBtn).not.toBeNull();
                expect(reviewBtn).not.toBeNull();
                expect(reportBtn.title).toContain('GitHub');
                expect(reportBtn.title).not.toContain('FluxMarkdown');
                expect(reportBtn.getAttribute('aria-description')).toBe(reportBtn.title);
                expect(reviewBtn.title).toContain('FluxMarkdown');
                expect(reviewBtn.getAttribute('aria-description')).toBe(reviewBtn.title);
            }
        }
    });
});
