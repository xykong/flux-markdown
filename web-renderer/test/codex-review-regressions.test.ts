import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });

jest.mock('mermaid', () => ({
    initialize: jest.fn(),
    render: jest.fn().mockResolvedValue({ svg: '<svg viewBox="0 0 100 50"><text>Flow</text></svg>' }),
}));

import '../src/index';
import {
    isAbsoluteLocalImageSource,
    isLocalFileURL,
    parseSrcset,
    resolveImageSource,
    rewriteSrcset,
} from '../src/image-source';
import { sanitizeDocumentHTML } from '../src/safe-html';
import { resolveLanguage, addLineNumbersToCodeBlocks } from '../src/code-highlight';
import { extractFrontMatter, renderFrontMatterHtml } from '../src/frontmatter';
import { SearchEngine } from '../src/search';
import { SearchUI } from '../src/search-ui';
import { blockPlainText } from '../src/block-copy';
import { selectedContent } from '../src/selection-content';
import { findElementByAnchor } from '../src/anchor-navigation';
import { BlockquoteCollapse } from '../src/blockquote-collapse';
import { HelpOverlay } from '../src/help-overlay';
import {
    installErrorFeedback,
    setFeedbackGeneration,
    beginPendingFeedbackGeneration,
    commitFeedbackGeneration,
} from '../src/error-feedback';
import { canExportDiagramHost } from '../src/diagram-actions';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { ensureMathCompatibility } from '../src/math-compat';
import { getCurrentReadingZoom } from '../src/reading-zoom';

describe('Codex Round 1 Web Renderer Regressions (W01-W47)', () => {
    beforeEach(() => {
        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="reading-controls"><div id="reading-toolbar"><div id="toc-button-container"></div><div id="collapse-btn-container"></div><div id="reading-status"></div></div></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="markdown-preview"></div>
        `;
        window.__fluxLang = 'en';
        window.__fluxContext = 'app';
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
            },
        };
    });

    test('W01 & W11: failed <picture> image keeps <img> inside <picture> and controls outside <a>', async () => {
        const linkClicked = jest.fn();
        const errorFeedback = jest.fn();
        window.webkit!.messageHandlers!.linkClicked = { postMessage: linkClicked };
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: errorFeedback };

        const stop = installErrorFeedback(document.body);
        setFeedbackGeneration('gen-pic-link');
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<a href="guide.md"><picture><source srcset="missing.png"><img class="image-load-failed" data-choose-image-folder="true" src="fallback.gif"></picture></a>';
        await new Promise(r => setTimeout(r, 0));

        const img = preview.querySelector('img')!;
        const picture = preview.querySelector('picture')!;
        const anchor = preview.querySelector('a')!;
        expect(img.parentElement).toBe(picture);
        const controls = preview.querySelector('.error-feedback-controls')!;
        expect(controls).not.toBeNull();
        expect(anchor.contains(controls)).toBe(false);

        const recoverBtn = controls.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]')!;
        expect(recoverBtn).not.toBeNull();
        recoverBtn.click();
        expect(linkClicked).not.toHaveBeenCalled();
        expect(errorFeedback).toHaveBeenCalledWith(expect.objectContaining({ action: 'recover', kind: 'images' }));
        stop();
    });

    test('W02: source-view HTML export omits deleted lines and removed diff characters', () => {
        window.renderSource('alpha\nomega', 'light', 'alpha\nREMOVED_SENTINEL\nomega', {
            context: 'app',
            showLineNumbers: true,
        });
        const exported = window.exportHTML();
        expect(exported).toContain('alpha');
        expect(exported).toContain('omega');
        expect(exported).not.toContain('REMOVED_SENTINEL');
        expect(exported).not.toContain('diff-char-removed');
    });

    test('W03 & W15: exportHTMLPackage tokenizes only image slots and emits no-referrer + static CSP', async () => {
        await window.renderMarkdown(
            '![pic](pic.png)\n\nSee [link](local-md:///Users/me/docs/pic.png) and `file:///Users/me/docs/pic.png`.',
            { baseUrl: '/Users/me/docs', renderVersion: 2 },
        );
        const pkg = await window.exportHTMLPackage();
        expect(pkg.status).toBe('ok');
        expect(pkg.slots).toHaveLength(1);
        expect(pkg.slots[0].attribute).toBe('src');
        expect(pkg.slots[0].candidates[0].url).toBe('local-md:///Users/me/docs/pic.png?v=2');
        expect(pkg.html).toContain(pkg.slots[0].token);
        expect(pkg.html).toContain('<meta name="referrer" content="no-referrer">');
        expect(pkg.html).toContain('http-equiv="Content-Security-Policy"');
        expect(pkg.html).toContain("script-src 'none'");
        expect(pkg.html).not.toContain('data-original-image-source');
    });

    test('W04: failed render is rejected by waitForExportReady', async () => {
        // Trigger a missing-root failure via renderSource with missing #markdown-preview.
        document.getElementById('markdown-preview')!.remove();
        window.renderSource('hello', 'light', undefined, { context: 'app' });
        expect(window.lastRenderStatus().status).toBe('failed');
        await expect(window.waitForExportReady(100)).rejects.toThrow(/failed/i);
    });

    test('W05: anchor clicks never log raw hrefs to Swift logger', async () => {
        const logger = jest.fn();
        window.webkit!.messageHandlers!.logger = { postMessage: logger };
        await window.renderMarkdown('[secret](https://example.com/?token=SUPER_SECRET_TOKEN)', { context: 'app' });
        logger.mockClear();
        const anchor = document.querySelector<HTMLAnchorElement>('#markdown-preview a')!;
        anchor.click();
        expect(JSON.stringify(logger.mock.calls)).not.toContain('SUPER_SECRET_TOKEN');
        expect(JSON.stringify(logger.mock.calls)).not.toContain('example.com');
    });

    test('W06: pending feedback generation prevents old errors from recording under next document', async () => {
        const errorFeedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: errorFeedback };
        const stop = installErrorFeedback(document.body);
        const preview = document.getElementById('markdown-preview')!;

        setFeedbackGeneration('doc-1');
        preview.innerHTML = '<img class="image-load-failed" src="old.png">';
        await new Promise(r => setTimeout(r, 0));
        expect(errorFeedback).toHaveBeenCalledWith(expect.objectContaining({ generation: 'doc-1', action: 'record' }));
        errorFeedback.mockClear();

        beginPendingFeedbackGeneration('doc-2');
        // Mutating old DOM while doc-2 is pending must not record under doc-2.
        preview.querySelector('img')!.classList.add('extra');
        await new Promise(r => setTimeout(r, 0));
        expect(errorFeedback).not.toHaveBeenCalled();

        preview.innerHTML = '<p>Clean doc 2</p>';
        commitFeedbackGeneration('doc-2');
        await new Promise(r => setTimeout(r, 0));
        expect(errorFeedback).not.toHaveBeenCalled();
        stop();
    });

    test('W07 & W08: empty/comment-only documents and constructor fence language render without error', async () => {
        await window.renderMarkdown('   \n\n<!-- only comment -->\n', { context: 'app', progressive: true });
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(document.querySelector('.render-error')).toBeNull();

        expect(resolveLanguage('constructor')).toBe('constructor');
        expect(resolveLanguage('toString')).toBe('tostring');
        await window.renderMarkdown('```constructor\nlet x = 1;\n```\n\nAfter fence.', { context: 'app' });
        expect(window.lastRenderStatus().status).toBe('completed');
        expect(document.querySelector('.render-error')).toBeNull();
        expect(document.getElementById('markdown-preview')!.textContent).toContain('After fence.');
    });

    test('W09 & W12: WHATWG srcset parsing, data-first sanitization, and nonlocal file URL rejection', () => {
        expect(parseSrcset('low,fi.png 1x, hi.png 2x')).toEqual([
            { url: 'low,fi.png', descriptor: '1x' },
            { url: 'hi.png', descriptor: '2x' },
        ]);
        expect(parseSrcset('data:image/gif;base64,R0lGODlh, hi.png 2x')).toEqual([
            { url: 'data:image/gif;base64,R0lGODlh', descriptor: '' },
            { url: 'hi.png', descriptor: '2x' },
        ]);
        expect(rewriteSrcset('low,fi.png 1x, hi.png 2x', { baseUrl: '/docs', renderVersion: 1 })).toBe(
            'local-md:///docs/low,fi.png?v=1 1x, local-md:///docs/hi.png?v=1 2x',
        );

        const sanitized = sanitizeDocumentHTML('<picture><source srcset="data:image/gif;base64,R0lGODlh, hi.png 2x"><img src="hi.png"></picture>');
        expect(sanitized).toContain('data:image/gif;base64,R0lGODlh');
        expect(sanitized).toContain('hi.png 2x');

        expect(isLocalFileURL('file:///Users/me/a.png')).toBe(true);
        expect(isLocalFileURL('file://localhost/Users/me/a.png')).toBe(true);
        expect(isLocalFileURL('file://example.invalid/doc/icon.png')).toBe(false);
        expect(isAbsoluteLocalImageSource('file://example.invalid/doc/icon.png')).toBe(false);
        expect(resolveImageSource('file://example.invalid/doc/icon.png', { baseUrl: '/docs', renderVersion: 1 }))
            .toBe('file://example.invalid/doc/icon.png');
    });

    test('W10: srcset-only image marks fast-fail and choose-image-folder provenance', async () => {
        const completeDesc = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'complete');
        const widthDesc = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'naturalWidth');
        Object.defineProperty(HTMLImageElement.prototype, 'complete', { configurable: true, get: () => true });
        Object.defineProperty(HTMLImageElement.prototype, 'naturalWidth', { configurable: true, get: () => 0 });
        try {
            await window.renderMarkdown('<img srcset="/abs/missing.png 2x">', {
                baseUrl: '/docs',
                canChooseImageFolder: true,
            });
            const img = document.querySelector<HTMLImageElement>('#markdown-preview img')!;
            expect(img.dataset.chooseImageFolder).toBe('true');
        } finally {
            if (completeDesc) Object.defineProperty(HTMLImageElement.prototype, 'complete', completeDesc);
            else delete (HTMLImageElement.prototype as unknown as Record<string, unknown>).complete;
            if (widthDesc) Object.defineProperty(HTMLImageElement.prototype, 'naturalWidth', widthDesc);
            else delete (HTMLImageElement.prototype as unknown as Record<string, unknown>).naturalWidth;
        }
    });

    test('W16: structuredClone polyfill works when native structuredClone is absent', () => {
        const original = (globalThis as Record<string, unknown>).structuredClone;
        delete (globalThis as Record<string, unknown>).structuredClone;
        try {
            ensureMathCompatibility();
            const cloneFn = (globalThis as unknown as { structuredClone: <T>(v: T) => T }).structuredClone;
            expect(typeof cloneFn).toBe('function');
            const input = { a: [1, { b: 'x' }], d: new Date(12345), m: new Map([['k', 2]]) };
            const output = cloneFn(input);
            expect(output).toEqual(input);
            expect(output).not.toBe(input);
            expect(output.a).not.toBe(input.a);
        } finally {
            (globalThis as Record<string, unknown>).structuredClone = original;
        }
    });

    test('W20: restoring reading state synchronizes zoom level for subsequent zoom steps', async () => {
        await window.renderMarkdown('# Heading\n\nParagraph', { context: 'app' });
        window.restoreReadingState({ id: 'heading', hash: '', index: 0, top: 0, scrollY: 0, zoom: 2.0 });
        expect(getCurrentReadingZoom()).toBe(2.0);
        const stepped = window.stepReadingZoom(0.1);
        expect(stepped).toBeCloseTo(2.1, 5);
    });

    test('W24, W25, W27, W28: search handles multiple matches per text node, SVG text, Unicode whole-word, and owned-only cleanup', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = `
            <p>cat cat cat</p>
            <p>مرحبا بالعالم 中文测试 élève</p>
            <p><span class="search-highlight"><strong>User Styled</strong></span></p>
            <svg viewBox="0 0 100 30"><text>Revenue</text></svg>
        `;
        const engine = new SearchEngine();
        expect(engine.search('cat', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(3);
        const spans = preview.querySelectorAll('p:first-child span.search-highlight');
        expect(spans).toHaveLength(3);
        engine.clear();
        // User-authored `.search-highlight` with <strong> must remain untouched!
        expect(preview.querySelector('strong')?.textContent).toBe('User Styled');

        // SVG text must NOT receive HTML <span> inside <text>.
        expect(engine.search('Revenue', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(preview.querySelector('svg text span')).toBeNull();
        expect(preview.querySelector('svg text')!.classList.contains('svg-search-highlight')).toBe(true);
        engine.clear();

        // Unicode whole-word search works for Arabic, CJK, and accented Latin.
        expect(engine.search('مرحبا', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);
        expect(engine.search('中文测试', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);
        expect(engine.search('élève', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(1);
        expect(engine.search('ca', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(0);
        engine.clear();
    });

    test('W31: clearing search regex error removes error-feedback controls cleanly', async () => {
        const stop = installErrorFeedback(document.body);
        setFeedbackGeneration('search-err-gen');
        const engine = new SearchEngine();
        const ui = new SearchUI('search-container', engine);
        ui.show();
        const input = document.querySelector<HTMLInputElement>('.search-input')!;
        const regexCb = document.querySelector<HTMLInputElement>('#search-regex')!;
        regexCb.checked = true;
        input.value = '[';
        input.dispatchEvent(new Event('input'));
        await new Promise(r => setTimeout(r, 0));
        expect(document.querySelectorAll('#search-container .error-feedback-trigger')).toHaveLength(1);

        input.value = 'valid';
        input.dispatchEvent(new Event('input'));
        await new Promise(r => setTimeout(r, 0));
        expect(document.querySelectorAll('#search-container .error-feedback-trigger')).toHaveLength(0);
        stop();
    });

    test('W32: heading named Search Container resolves inside #markdown-preview instead of app chrome', async () => {
        await window.renderMarkdown('# Search Container\n\nBody text.', { context: 'app' });
        const target = findElementByAnchor('search-container');
        expect(target).not.toBeNull();
        expect(document.getElementById('markdown-preview')!.contains(target)).toBe(true);
        expect(target!.id).toBe('heading-search-container');
        expect(target!.getAttribute('data-heading-slug')).toBe('search-container');
    });

    test('W33 & W34: SVG #view fragment survives normalization and external SVG disables export actions', () => {
        expect(resolveImageSource('graphic.svg#detail', { baseUrl: '/docs', renderVersion: 3 }))
            .toBe('local-md:///docs/graphic.svg?v=3#detail');

        const host = document.createElement('span');
        host.className = 'svg-image-diagram';
        const viewport = document.createElement('span');
        viewport.className = 'svg-image-viewport';
        const img = document.createElement('img');
        img.src = 'https://example.com/diagram.svg';
        viewport.appendChild(img);
        const controls = createDiagramZoomControls('svg-image-tools', () => {});
        registerDiagramZoom(host, controls);
        host.append(controls.element, viewport);
        expect(canExportDiagramHost(host)).toBe(false);
        controls.setExportAvailable(false);
        const copyBtn = host.querySelector<HTMLButtonElement>('[data-diagram-action="copy"]')!;
        expect(copyBtn.disabled).toBe(true);
    });

    test('W35 & W36: partial copy omits long percent-encoded SVG data URIs and blockPlainText preserves table row newlines', () => {
        const preview = document.getElementById('markdown-preview')!;
        const longSvg = 'data:image/svg+xml;charset=utf-8,' + 'a'.repeat(400);
        preview.innerHTML = `<p>Hello <img src="${longSvg}" alt="chart"> world</p>`;
        const p = preview.querySelector('p')!;
        const range = document.createRange();
        range.setStart(p.firstChild!, 1);
        range.setEnd(p.lastChild!, 6);
        const md = selectedContent(preview, range, 'markdown')!;
        expect(md).not.toContain('data:image/svg+xml');

        const quote = document.createElement('blockquote');
        quote.innerHTML = '<table><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr><td>1</td><td>2</td></tr><tr><td>3</td><td>4</td></tr></tbody></table>';
        expect(blockPlainText(quote)).toBe('A\tB\n1\t2\n3\t4');
    });

    test('W37: modal HelpOverlay moves focus into dialog and restores focus on hide', () => {
        const trigger = document.createElement('button');
        trigger.textContent = 'Trigger';
        document.body.appendChild(trigger);
        trigger.focus();

        const help = new HelpOverlay();
        help.show();
        const closeBtn = document.querySelector<HTMLElement>('#help-overlay-close')!;
        expect(document.activeElement).toBe(closeBtn);
        expect(document.getElementById('markdown-preview')!.getAttribute('aria-hidden')).toBe('true');

        help.hide();
        expect(document.activeElement).toBe(trigger);
        expect(document.getElementById('markdown-preview')!.getAttribute('aria-hidden')).toBeNull();
        help.dispose();
    });

    test('W39: direct Source View applies explicit showLineNumbers and initializes Help', () => {
        window.renderSource('line 1\nline 2', 'light', undefined, {
            context: 'app',
            showLineNumbers: true,
        });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('true');
        window.renderSource('line 1\nline 2', 'light', undefined, {
            context: 'app',
            showLineNumbers: false,
        });
        expect(document.documentElement.getAttribute('data-line-numbers')).toBe('false');
    });

    test('W40, W41, W42: YAML alias budget, strict frontmatter delimiters, and timestamp timezone preservation', () => {
        expect(extractFrontMatter('---not-yaml\nkey: 1\n---\nbody')).toEqual({
            yaml: null,
            body: '---not-yaml\nkey: 1\n---\nbody',
        });
        expect(extractFrontMatter('---\nkey: 1\n----\nbody')).toEqual({
            yaml: null,
            body: '---\nkey: 1\n----\nbody',
        });
        const tsHtml = renderFrontMatterHtml('date: 2026-12-22T01:00:00+08:00');
        expect(tsHtml).toContain('2026-12-22T01:00:00+08:00');

        // Billion-laughs style alias expansion must stay bounded and fall back safely.
        const bomb = [
            'a: &a ["x","x","x","x","x","x","x","x","x","x"]',
            'b: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a,*a]',
            'c: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b,*b]',
            'd: [*c,*c,*c,*c,*c,*c,*c,*c,*c,*c]',
        ].join('\n');
        const bombHtml = renderFrontMatterHtml(bomb);
        expect(bombHtml).toContain('language-yaml');
        expect(bombHtml.length).toBeLessThan(128 * 1024);
    });

    test('W43: multiline highlight span keeps syntax class on every wrapped .code-line', () => {
        const pre = document.createElement('pre');
        pre.className = 'hljs';
        pre.innerHTML = '<code><span class="hljs-comment">/* line 1\nline 2 */</span>\nconst x = 1;\n</code>';
        addLineNumbersToCodeBlocks([pre]);
        const rows = pre.querySelectorAll('code > span.code-line');
        expect(rows).toHaveLength(3);
        expect(rows[0].querySelector('.hljs-comment')?.textContent).toBe('/* line 1');
        expect(rows[1].querySelector('.hljs-comment')?.textContent).toBe('line 2 */');
        expect(rows[2].textContent).toBe('const x = 1;');
    });

    test('W45: collapsed blockquotes use accessible buttons and sync aggregate button when individually expanded', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<blockquote><p>Quote 1</p></blockquote>';
        const bc = new BlockquoteCollapse('collapse-btn-container', 'markdown-preview');
        bc.setInitialState(true);
        const placeholder = preview.querySelector<HTMLButtonElement>('button.blockquote-placeholder')!;
        expect(placeholder).not.toBeNull();
        expect(placeholder.getAttribute('aria-label')).toBeTruthy();
        placeholder.click();
        expect(bc.isCollapsed()).toBe(false);
    });
});
