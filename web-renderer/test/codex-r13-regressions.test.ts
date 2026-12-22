import { TextEncoder, TextDecoder } from 'util';
import { FollowFile } from '../src/follow-file';

if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as { TextEncoder: typeof TextEncoder }).TextEncoder = TextEncoder;
}
if (typeof globalThis.TextDecoder === 'undefined') {
    (globalThis as unknown as { TextDecoder: typeof TextDecoder }).TextDecoder = TextDecoder;
}
import { sanitizeDiagramHTML, sanitizeDocumentHTML } from '../src/safe-html';
import { selectedContent } from '../src/selection-content';
import { requestDiagramAction, diagramActionResult, setDiagramCopyTimeoutForTesting } from '../src/diagram-actions';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { diagramFocusRevision, isDiagramFocusOpen, openDiagramFocus } from '../src/diagram-focus';
import { getCurrentReadingZoom, setReadingZoom } from '../src/reading-zoom';
import { waitForExportReady } from '../src/export-readiness';
import '../src/index';

function setupShell(): HTMLElement {
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="reading-controls"><div id="reading-toolbar"></div></div>
        <div id="toc-container"></div>
        <div id="search-container"></div>
        <div id="link-status-bar"></div>
        <div id="markdown-preview" class="markdown-body"></div>
    `;
    document.documentElement.dataset.context = 'app';
    document.documentElement.setAttribute('data-theme', 'default');
    document.documentElement.setAttribute('lang', 'en');
    window.resetDocumentSurface();
    return document.getElementById('markdown-preview')!;
}

describe('Round 13 Web Renderer Regressions (W13-01..W13-19, Q13-17)', () => {
    afterEach(() => {
        window.closeDiagramFocus?.();
        window.hideHelp?.();
        window.hideSearch?.();
        window.resetDocumentSurface?.();
        setDiagramCopyTimeoutForTesting(5000);
        delete (window as { webkit?: unknown }).webkit;
        jest.restoreAllMocks();
    });

    test('W13-01: superseded render commit token cannot unfreeze a newer FollowFile commit', () => {
        const root = setupShell();
        root.innerHTML = '<p data-source-line="1">Anchor paragraph</p>';
        const p = root.querySelector('p')!;
        let top = 80;
        jest.spyOn(p, 'getBoundingClientRect').mockImplementation(() => ({
            top, bottom: top + 20, left: 0, right: 100, width: 100, height: 20, x: 0, y: top, toJSON: () => ({}),
        }));
        const scrollSpy = jest.spyOn(window, 'scrollTo').mockImplementation(() => {});
        const follow = new FollowFile(root);
        try {
            follow.set(true);
            follow.notifyUserScroll();
            const tokenA = follow.beginCommit();
            const tokenB = follow.beginCommit();
            // Render A finishes while Render B is still committing: must NOT unfreeze B!
            follow.endCommit(tokenA);
            top = 250;
            window.dispatchEvent(new Event('scroll'));
            scrollSpy.mockClear();
            follow.restoreAnchor();
            follow.endCommit(tokenB);
            expect(scrollSpy).toHaveBeenCalledWith(0, 170);
        } finally {
            follow.dispose();
        }
    });

    test('W13-02: final Find refresh defers while Quick Look user holds a post-domCommitted selection', async () => {
        const root = setupShell();
        const longPara = 'x'.repeat(26000);
        const doc = `ordinary content\n\n${longPara}\n\ntail paragraph`;
        await window.renderMarkdown(doc, { context: 'quicklook', documentGeneration: 'g-find-1', progressive: false });
        window.showSearch();
        const searchInput = document.querySelector<HTMLInputElement>('#search-container input');
        expect(searchInput).not.toBeNull();
        searchInput!.value = 'ordinary';
        searchInput!.dispatchEvent(new Event('input', { bubbles: true }));

        let selectionInstalled = false;
        const postMessage = jest.fn(() => {
            if (!selectionInstalled) {
                selectionInstalled = true;
                const firstP = root.querySelector('p');
                const textNode = firstP?.firstChild as Text | null;
                if (textNode && textNode.nodeType === Node.TEXT_NODE) {
                    const r = document.createRange();
                    r.setStart(textNode, 1);
                    r.setEnd(textNode, 6);
                    const sel = window.getSelection()!;
                    sel.removeAllRanges();
                    sel.addRange(r);
                }
            }
        });
        (window as { webkit?: unknown }).webkit = { messageHandlers: { domCommitted: { postMessage } } };

        await window.renderMarkdown(doc, { context: 'quicklook', documentGeneration: 'g-find-2', progressive: true });
        expect(selectionInstalled).toBe(true);
        expect(window.getSelection()?.toString()).toBe('rdina');

        // Releasing selection lets the deferred search refresh highlight matches cleanly.
        window.getSelection()?.removeAllRanges();
        document.dispatchEvent(new Event('selectionchange'));
        await new Promise(resolve => setTimeout(resolve, 90));
        expect(root.querySelectorAll('.search-highlight').length).toBeGreaterThan(0);
    });

    test('W13-03: deferred Source render does not abort its own waiting prepareExport', async () => {
        const root = setupShell();
        window.renderSource('alpha\nbeta\n', 'default', undefined, { context: 'quicklook', documentId: 'doc-src', documentGeneration: 's1' });
        const line = root.querySelector('.source-diff-line');
        const textNode = line?.firstChild as Text;
        const r = document.createRange();
        r.setStart(textNode, 0);
        r.setEnd(textNode, 3);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r);

        const deferred = window.renderSource('alpha\nbeta\ngamma\n', 'default', 'alpha\nbeta\n', {
            context: 'quicklook',
            documentId: 'doc-src',
            documentGeneration: 's2',
            deferForSelection: true,
        });
        const exportWait = window.prepareExport();
        sel.removeAllRanges();
        document.dispatchEvent(new Event('selectionchange'));
        await deferred;
        const prep = await exportWait;
        expect(prep.status).toBe('ready');
    });

    test('W13-04 & W13-05: failed recovery retries recover with same ID; picture candidate switch allocates fresh incident', async () => {
        const root = setupShell();
        const messages: Array<Record<string, unknown>> = [];
        let bridgeEnabled = true;
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: {
                errorFeedback: {
                    postMessage: (m: Record<string, unknown>) => {
                        if (!bridgeEnabled) throw new Error('bridge unavailable');
                        messages.push(m);
                    },
                },
            },
        };

        await window.renderMarkdown(
            '<picture><source media="(min-width: 1200px)" srcset="data:image/png;base64,AAAA"><img src="missing.png"></picture>',
            { context: 'app', baseUrl: '/tmp/doc', canChooseImageFolder: true, documentGeneration: 'pic-gen' }
        );
        const img = root.querySelector('img')!;
        Object.defineProperty(img, 'currentSrc', { value: 'local-md:///tmp/doc/missing.png', configurable: true });
        img.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));

        const recoverBtn = root.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(recoverBtn).not.toBeNull();
        const firstRecord = messages.find(m => m.action === 'record');
        expect(firstRecord?.reason).toBe('resourceUnavailable');

        // W13-04: Bridge fails during recover click -> fallback retry must send 'recover' (not 'report') with original ID!
        bridgeEnabled = false;
        recoverBtn!.click();
        const retryBtn = root.querySelector<HTMLButtonElement>('.error-feedback-fallback-retry');
        expect(retryBtn).not.toBeNull();
        bridgeEnabled = true;
        retryBtn!.click();
        const retryMsg = messages[messages.length - 1];
        expect(retryMsg.action).toBe('recover');
        expect(retryMsg.id).toBe(firstRecord!.id);

        // W13-05: Picture switches to embedded candidate and fails -> allocates NEW incident with reason 'invalidInput'!
        Object.defineProperty(img, 'currentSrc', { value: 'data:image/png;base64,AAAA', configurable: true });
        img.dispatchEvent(new Event('error'));
        await new Promise(resolve => setTimeout(resolve, 0));
        const secondRecord = messages.filter(m => m.action === 'record').pop();
        expect(secondRecord?.reason).toBe('invalidInput');
        expect(secondRecord?.id).not.toBe(firstRecord!.id);
    });

    test('W13-06: inline document SVG preserves validated local <use> and strips external or cyclic <use>', () => {
        const good = sanitizeDocumentHTML('<svg viewBox="0 0 10 10"><defs><path id="tick" d="M0 0 L8 8" stroke="red"/></defs><use href="#tick"/></svg>');
        expect(good).toContain('<use');
        expect(good).toContain('href="#tick"');

        const external = sanitizeDocumentHTML('<svg viewBox="0 0 10 10"><use href="https://evil.example/x.svg#a"/></svg>');
        expect(external).not.toContain('<use');

        const cyclic = sanitizeDocumentHTML('<svg viewBox="0 0 10 10"><defs><use id="a" href="#b"/><use id="b" href="#a"/></defs><use href="#a"/></svg>');
        expect(cyclic).not.toContain('<use');

        const dangling = sanitizeDocumentHTML('<svg viewBox="0 0 10 10"><use href="#missing"/></svg>');
        expect(dangling).not.toContain('<use');
    });

    test('W13-07: SVG xlink:href anchors normalize to standard href for click routing and exported heading remap', async () => {
        const root = setupShell();
        const normalized = sanitizeDiagramHTML('<svg><a xlink:href="#title"><text>Go</text></a><a xlink:href="https://example.org/"><text>Ext</text></a></svg>');
        expect(normalized).toContain('href="#title"');
        expect(normalized).toContain('href="https://example.org/"');
        expect(normalized).not.toContain('xlink:href');

        const linkClicks: string[] = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: { linkClicked: { postMessage: (href: string) => linkClicks.push(href) } },
        };
        // Heading `loading-status` gets shell-prefixed `heading-loading-status`!
        await window.renderMarkdown('# loading-status\n\n<svg><a xlink:href="#loading-status"><text>Jump</text></a><a xlink:href="https://example.org/"><text>Ext</text></a></svg>', {
            context: 'app',
            documentGeneration: 'svg-link-gen',
        });
        const anchors = root.querySelectorAll('svg a');
        expect(anchors.length).toBe(2);
        anchors[1].dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
        expect(linkClicks).toEqual(['https://example.org/']);

        const exported = await window.exportHTMLPackage();
        expect(exported.html).toContain('id="heading-loading-status"');
        expect(exported.html).toContain('href="#heading-loading-status"');
    });

    test('Q13-17: empty SVG <image href=""> supersedes xlink:href without triggering legacy request', async () => {
        const root = setupShell();
        await window.renderMarkdown('<svg><image href="" xlink:href="legacy.png" width="10" height="10"/></svg>', {
            context: 'app',
            baseUrl: '/tmp/doc',
            documentGeneration: 'svg-empty-href',
        });
        const svgImg = root.querySelector('svg image')!;
        expect(svgImg.getAttribute('href')).toBeNull();
        expect(svgImg.getAttribute('xlink:href')).toBeNull();
        expect(svgImg.getAttributeNS('http://www.w3.org/1999/xlink', 'href')).toBeNull();
        await expect(waitForExportReady(100)).resolves.toBeUndefined();
    });

    test('W13-08: currency sign before <code>$HOME</code> does not turn protected HTML code into math', async () => {
        const root = setupShell();
        await window.renderMarkdown('Cost $5. Type <code>$HOME</code> here.', { context: 'app', enableKatex: true });
        expect(root.querySelectorAll('code').length).toBe(1);
        expect(root.querySelector('code')?.textContent).toBe('$HOME');
        expect(root.querySelectorAll('.flux-math-source, mjx-container').length).toBe(0);

        // Valid comparison `$x < y$` remains math.
        await window.renderMarkdown('Compare $x < y$ here.', { context: 'app', enableKatex: true });
        expect(root.querySelectorAll('.flux-math-source').length).toBe(1);
    });

    test('W13-09: copying document with leading footnote definition preserves source order and block separation', async () => {
        const root = setupShell();
        const md = '[^a]: a note\n\n> quote[^a]';
        await window.renderMarkdown(md, { context: 'app' });
        const range = document.createRange();
        range.selectNodeContents(root);
        const copied = selectedContent(root, range, 'markdown') || '';
        expect(copied).toContain('[^a]: a note');
        expect(copied).toContain('> quote[^a]');
        expect(copied).not.toContain('> quote[^a]\n[^a]: a note');
        // Re-rendering copied Markdown preserves the footnote reference!
        await window.renderMarkdown(copied, { context: 'app' });
        expect(root.querySelectorAll('li.footnote-item').length).toBe(1);
    });

    test('W13-10: partial Markdown selection of display math inside blockquote does not double-quote', async () => {
        const root = setupShell();
        await window.renderMarkdown('> start\n>\n> $$x+y$$\n>\n> end', { context: 'app', enableKatex: true });
        const mathEl = root.querySelector('.flux-math-source')!;
        expect(mathEl).not.toBeNull();
        const range = document.createRange();
        range.selectNode(mathEl);
        const copied = selectedContent(root, range, 'markdown') || '';
        expect(copied).not.toContain('> >');
        expect(copied).toContain('$$x+y$$');
    });

    test('W13-11: selecting only code text in <pre><code>echo<br></code></pre> does not copy unselected trailing newline', async () => {
        const root = setupShell();
        await window.renderMarkdown('<pre><code>echo<br></code></pre>', { context: 'app', showCopyButtons: true });
        const code = root.querySelector('pre code')!;
        const textNode = code.firstChild as Text;
        const range = document.createRange();
        range.setStart(textNode, 0);
        range.setEnd(textNode, textNode.data.length);
        expect(selectedContent(root, range, 'plain')).toBe('echo');
    });

    test('W13-12: local Back history clears across resetDocumentSurface even without native documentId', async () => {
        const root = setupShell();
        const origScrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = jest.fn();
        try {
            await window.renderMarkdown('# One\n\n[Jump](#two)\n\n## Two\n\nBody', {
                context: 'app',
                documentGeneration: 'gen-doc-1',
            });
            const headingTwo = root.querySelector('#two')!;
            jest.spyOn(headingTwo, 'getBoundingClientRect').mockReturnValue({
                top: 240, bottom: 260, left: 0, right: 100, width: 100, height: 20, x: 0, y: 240, toJSON: () => ({}),
            });
            root.querySelector<HTMLAnchorElement>('a[href="#two"]')!.click();
            const backBtn = document.querySelector<HTMLButtonElement>('#reading-navigation button');
            expect(backBtn?.disabled).toBe(false);

            window.resetDocumentSurface();
            await window.renderMarkdown('# Fresh Document\n\nParagraph', {
                context: 'app',
                documentGeneration: 'gen-doc-2',
            });
            const backAfter = document.querySelector<HTMLButtonElement>('#reading-navigation button');
            expect(backAfter?.disabled).toBe(true);
        } finally {
            Element.prototype.scrollIntoView = origScrollIntoView;
        }
    });

    test('W13-13: unconfirmed diagram copy expires after bounded wait and unblocks subsequent Save SVG', async () => {
        const root = setupShell();
        await window.renderMarkdown('# Diagram', {
            context: 'app',
            documentGeneration: 'diag-copy-gen',
        });
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        svg.setAttribute('width', '200');
        svg.setAttribute('height', '120');
        svg.setAttribute('viewBox', '0 0 200 120');
        const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
        rect.setAttribute('width', '200');
        rect.setAttribute('height', '120');
        svg.appendChild(rect);
        viewport.appendChild(svg);
        host.appendChild(viewport);
        root.appendChild(host);
        registerDiagramZoom(host, createDiagramZoomControls('mermaid-tools', () => {}));

        const posted: Array<Record<string, unknown>> = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: { diagramAction: { postMessage: (m: Record<string, unknown>) => posted.push(m) } },
        };
        jest.useFakeTimers();
        try {
            setDiagramCopyTimeoutForTesting(50);

            requestDiagramAction(host, 'copy');
            expect(posted.length).toBe(1);
            expect(String(posted[0].svg || '').length).toBeGreaterThan(0);
            // Still pending -> second action blocked.
            requestDiagramAction(host, 'svg');
            expect(posted.length).toBe(1);

            jest.advanceTimersByTime(60);
            // Expired -> late result ignored and Save SVG succeeds!
            diagramActionResult(String(posted[0].id), String(posted[0].generation), 'copied');
            requestDiagramAction(host, 'svg');
            expect(posted.length).toBe(2);
            expect(posted[1].action).toBe('svg');
            expect(String(posted[1].svg || '').length).toBeGreaterThan(0);
        } finally {
            jest.useRealTimers();
        }
    });

    test('W13-14: Source View maps headings in O(N) without querying root per heading', () => {
        const root = setupShell();
        const lines = Array.from({ length: 120 }, (_, i) => `# Heading ${i + 1}`).join('\n');
        const querySpy = jest.spyOn(root, 'querySelector');
        window.renderSource(lines, 'default', undefined, { context: 'app' });
        const sourceLineCalls = querySpy.mock.calls.filter(args => String(args[0]).includes('data-source-line'));
        expect(sourceLineCalls.length).toBe(0);
        expect(root.querySelector('#heading-1')).not.toBeNull();
        expect(root.querySelector('#heading-120')).not.toBeNull();
    });

    test('W13-15: standalone HTML export preserves data-line-numbers-relative for bounded previews', async () => {
        setupShell();
        await window.renderMarkdown('Line 1\n\nLine 2', {
            context: 'quicklook',
            showLineNumbers: true,
            sourceLineStartUnknown: true,
        });
        const pkg = await window.exportHTMLPackage();
        expect(pkg.html).toContain('data-line-numbers="true"');
        expect(pkg.html).toContain('data-line-numbers-relative="true"');
    });

    test('W13-16 & W13-17: Source print honors clearDiffMarks during print and restores selection on afterprint', () => {
        const root = setupShell();
        window.renderSource('bottle\nsecond\n', 'default', 'bottle\nold\n', { context: 'app' });
        const firstRow = root.querySelector<HTMLElement>('.source-diff-line')!;
        const walker = document.createTreeWalker(firstRow, NodeFilter.SHOW_TEXT);
        const textNode = walker.nextNode() as Text;
        const r = document.createRange();
        r.setStart(textNode, 1);
        r.setEnd(textNode, 5);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(r);
        expect(sel.toString()).toBe('ottl');

        window.dispatchEvent(new Event('beforeprint'));
        window.clearDiffMarks();
        window.dispatchEvent(new Event('afterprint'));

        // W13-16: diff-entering marks cleared after print returns.
        expect(root.querySelectorAll('.diff-entering').length).toBe(0);
        // W13-17: selection restored intact.
        expect(window.getSelection()?.toString()).toBe('ottl');
    });

    test('W13-18 / W15-25: Help and Diagram Focus block background history and zoom shortcuts', async () => {
        const root = setupShell();
        const svgData = 'data:image/svg+xml;utf8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="200" height="120"><rect width="200" height="120"/></svg>');
        const journeyPosts: Array<{ action?: string; direction?: number; documentId?: string }> = [];
        (window as { webkit?: unknown }).webkit = {
            messageHandlers: { readingJourney: { postMessage: (m: { action?: string; direction?: number; documentId?: string }) => journeyPosts.push(m) } },
        };
        await window.renderMarkdown(`# Start\n\n![Chart](${svgData})\n\n## End`, {
            context: 'app',
            documentId: 'doc-w15-25-overlay',
        });
        setReadingZoom(1.0);

        const navCount = () => journeyPosts.filter(m => m.action === 'navigate').length;
        // Positive control: with no overlay open, Cmd+] posts navigate to readingJourney.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: ']', metaKey: true, bubbles: true, cancelable: true }));
        expect(navCount()).toBe(1);

        // Help blocks background history and zoom shortcuts.
        window.showHelp();
        document.dispatchEvent(new KeyboardEvent('keydown', { key: ']', metaKey: true, bubbles: true, cancelable: true }));
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '+', metaKey: true, bubbles: true, cancelable: true }));
        expect(navCount()).toBe(1);
        expect(getCurrentReadingZoom()).toBe(1.0);
        window.hideHelp();

        // Diagram Focus blocks background history and routes Cmd++ to the diagram without zooming the hidden document.
        const host = root.querySelector<HTMLElement>('.svg-image-diagram')!;
        expect(host).not.toBeNull();
        const beforeRev = diagramFocusRevision();
        openDiagramFocus(host);
        expect(isDiagramFocusOpen()).toBe(true);
        expect(diagramFocusRevision()).toBeGreaterThan(beforeRev);
        document.dispatchEvent(new KeyboardEvent('keydown', { key: ']', metaKey: true, bubbles: true, cancelable: true }));
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '+', metaKey: true, bubbles: true, cancelable: true }));
        expect(navCount()).toBe(1);
        expect(getCurrentReadingZoom()).toBe(1.0);
        window.closeDiagramFocus();

        // Closing overlays restores background navigation shortcut.
        document.dispatchEvent(new KeyboardEvent('keydown', { key: '[', metaKey: true, bubbles: true, cancelable: true }));
        expect(navCount()).toBe(2);
    });

    test('W13-19: Find uses non-animated scrollIntoView when prefers-reduced-motion matches', async () => {
        setupShell();
        await window.renderMarkdown('alpha beta alpha', { context: 'app' });
        const origMatchMedia = window.matchMedia;
        window.matchMedia = jest.fn().mockImplementation((q: string) => ({
            matches: q.includes('prefers-reduced-motion'),
            media: q,
            onchange: null,
            addListener: jest.fn(),
            removeListener: jest.fn(),
            addEventListener: jest.fn(),
            removeEventListener: jest.fn(),
            dispatchEvent: jest.fn(),
        }));
        const scrollCalls: ScrollIntoViewOptions[] = [];
        const origScrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = jest.fn(function (arg?: boolean | ScrollIntoViewOptions) {
            if (typeof arg === 'object' && arg !== null) scrollCalls.push(arg);
        });
        try {
            window.showSearch();
            const input = document.querySelector<HTMLInputElement>('#search-container input')!;
            input.value = 'alpha';
            input.dispatchEvent(new Event('input', { bubbles: true }));
            const nextBtn = document.querySelector<HTMLButtonElement>('#search-container .search-next-btn, #search-container button[aria-label*="Next"]')
                ?? document.querySelectorAll<HTMLButtonElement>('#search-container button')[1];
            nextBtn?.click();
            expect(scrollCalls.length).toBeGreaterThan(0);
            expect(scrollCalls.every(opt => opt.behavior === 'auto')).toBe(true);
        } finally {
            window.matchMedia = origMatchMedia;
            Element.prototype.scrollIntoView = origScrollIntoView;
        }
    });
});
