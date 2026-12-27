import * as fs from 'fs';
import * as path from 'path';
import { TextEncoder } from 'util';
if (typeof globalThis.TextEncoder === 'undefined') {
    (globalThis as unknown as Record<string, unknown>).TextEncoder = TextEncoder;
}
import {
    parseSVGLengthPx,
    resolveSVGExportDimensions,
} from '../src/svg-image-layout';
import {
    canExportDiagramHost,
    diagramSVG,
} from '../src/diagram-actions';
import {
    createDiagramZoomControls,
    registerDiagramZoom,
} from '../src/diagram-zoom-controls';
import {
    findElementByAnchor,
    findElementByExactId,
} from '../src/anchor-navigation';
import {
    computeLineDiff,
} from '../src/diff-engine';
import {
    detectUnresolvedPrefixContext,
    FollowFile,
} from '../src/follow-file';
import {
    clearOwnedDiffMarks,
    DiffAnimator,
} from '../src/diff-animator';
import {
    selectedContent,
    rememberRenderedSource,
    clearRenderedSource,
} from '../src/selection-content';
import {
    getCurrentReadingZoom,
    setReadingZoom,
    requestPinchZoom,
    resetZoomAt,
} from '../src/reading-zoom';
import {
    prepareExport,
    waitForExportReady,
    DiagramExportError,
} from '../src/export-readiness';
import { SearchEngine } from '../src/search';
import { TableOfContents } from '../src/table-of-contents';
import { ReadingStatus } from '../src/reading-status';
import { markRendererOwned } from '../src/renderer-owned';
import {
    installErrorFeedback,
    commitFeedbackGeneration,
} from '../src/error-feedback';
import { addLineNumbersToCodeBlocks } from '../src/code-highlight';
import { installSVGZoom } from '../src/svg-zoom';

function setupShellDOM(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar">
                <div id="toc-button-container"></div>
                <div id="collapse-btn-container"></div>
                <div id="reading-status"></div>
            </div>
        </div>
        <div id="reading-layout">
            <div id="toc-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
        </div>
        <div id="search-container" style="display:none"></div>
    `;
    document.documentElement.dataset.context = 'app';
    return document.getElementById('markdown-preview')!;
}

describe('Round 5 Codex Web Renderer Regressions (W5-01..W5-24, S5-12)', () => {
    afterEach(() => {
        document.body.innerHTML = '';
        delete (window as unknown as Record<string, unknown>).webkit;
        delete (window as unknown as Record<string, unknown>).__fluxLang;
        jest.restoreAllMocks();
    });

    test('W5-05 & S5-23: unitized width/height SVG without viewBox resolves px/pt dimensions and synthesizes viewBox', () => {
        const root = setupShellDOM();
        expect(parseSVGLengthPx('100px')).toBeCloseTo(100, 3);
        expect(parseSVGLengthPx('72pt')).toBeCloseTo(96, 3);

        const svgData = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="100px" height="40px"><rect width="100" height="40" fill="green"/></svg>'
        );
        const img = document.createElement('img');
        img.className = 'svg-image svg-standalone';
        img.src = svgData;
        Object.defineProperty(img, 'complete', { value: true });
        Object.defineProperty(img, 'naturalWidth', { value: 100 });
        Object.defineProperty(img, 'naturalHeight', { value: 40 });
        img.getBoundingClientRect = () => ({ width: 100, height: 40, top: 0, left: 0, right: 100, bottom: 40, x: 0, y: 0, toJSON: () => ({}) } as DOMRect);
        const p = document.createElement('p');
        p.appendChild(img);
        root.appendChild(p);

        const dispose = installSVGZoom(root);
        try {
            const host = root.querySelector('.svg-image-diagram');
            expect(host).not.toBeNull();
            expect(canExportDiagramHost(host!)).toBe(true);
            const serialized = diagramSVG(host!);
            expect(serialized).toContain('width="100"');
            expect(serialized).toContain('height="40"');
            expect(serialized).toContain('viewBox="0 0 100 40"');
        } finally {
            dispose();
        }

        // Unparseable percentage-only SVG without viewBox is reported non-exportable instead of sending empty SVG.
        const pctSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        pctSvg.setAttribute('width', '100%');
        pctSvg.setAttribute('height', '50%');
        expect(resolveSVGExportDimensions(pctSvg)).toBeNull();
    });

    test('W5-06: diagramSVG strips live search highlights while sampling styles and restores them afterwards', () => {
        const root = setupShellDOM();
        const host = document.createElement('div');
        host.className = 'mermaid';
        const viewport = document.createElement('div');
        viewport.className = 'mermaid-viewport';
        const vsvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        vsvg.setAttribute('viewBox', '0 0 200 100');
        const label = document.createElementNS('http://www.w3.org/2000/svg', 'text');
        label.textContent = 'One';
        label.classList.add('svg-search-highlight', 'search-highlight-active');
        markRendererOwned(label, 'svg-search-highlight');
        markRendererOwned(label, 'search-active');
        vsvg.appendChild(label);
        viewport.appendChild(vsvg);
        host.appendChild(viewport);
        root.appendChild(host);

        const controls = createDiagramZoomControls('mermaid-zoom-tools', () => {});
        registerDiagramZoom(host, controls);
        host.appendChild(controls.element);

        const style = document.createElement('style');
        style.textContent = '.svg-search-highlight { fill: #ea580c !important; font-weight: 700 !important; }';
        document.head.appendChild(style);
        try {
            const exported = diagramSVG(host);
            expect(exported).not.toContain('svg-search-highlight');
            expect(exported).not.toContain('search-highlight-active');
            expect(exported).not.toContain('#ea580c');
            // Live DOM highlight classes remain intact for active search!
            expect(label.classList.contains('svg-search-highlight')).toBe(true);
            expect(label.classList.contains('search-highlight-active')).toBe(true);
        } finally {
            controls.dispose();
            style.remove();
        }
    });

    test('W5-07: highlight-adaptive.css locks explicit dark/light data-theme independently of OS prefers-color-scheme and custom palettes', () => {
        const css = fs.readFileSync(path.join(__dirname, '../src/styles/highlight-adaptive.css'), 'utf8');
        expect(css).toContain('html[data-theme="dark"]:not([data-code-theme="monokai"]):not([data-code-theme="atom-one-dark"]) .hljs-string');
        expect(css).toContain(':root:not([data-theme="default"]):not([data-theme="light"]):not([data-code-theme="monokai"]):not([data-code-theme="atom-one-dark"]) .hljs-string');
        expect(css).not.toMatch(/@media\s*\(prefers-color-scheme:\s*dark\)\s*\{\s*\.hljs\b/);
    });

    test('W5-09: selectedContent indexes sibling source ranges in O(N) instead of O(N^2)', () => {
        const root = setupShellDOM();
        const count = 120;
        const lines: string[] = [];
        for (let i = 1; i <= count; i++) {
            lines.push(`Paragraph ${i}`);
            const p = document.createElement('p');
            p.setAttribute('data-source-line', String(i));
            p.setAttribute('data-source-line-end', String(i));
            p.textContent = `Paragraph ${i}`;
            root.appendChild(p);
        }
        rememberRenderedSource(root, lines.join('\n'), 0, false);

        let attrReads = 0;
        const origGetAttr = Element.prototype.getAttribute;
        jest.spyOn(Element.prototype, 'getAttribute').mockImplementation(function (this: Element, name: string) {
            if (name === 'data-source-line') attrReads++;
            return origGetAttr.call(this, name);
        });

        const range = document.createRange();
        range.selectNodeContents(root);
        const md = selectedContent(root, range, 'markdown');
        expect(md).toContain('Paragraph 1');
        expect(md).toContain(`Paragraph ${count}`);
        // O(N) means well under 10 reads per paragraph (O(N^2) would be > 14,400 reads for 120 paragraphs!).
        expect(attrReads).toBeLessThan(count * 10);
    });

    test('W5-10: findElementByExactId resolves exact heading ID before another heading data-heading-slug', () => {
        const root = setupShellDOM();
        const h1 = document.createElement('h1');
        h1.id = 'heading-title';
        h1.setAttribute('data-heading-slug', 'title');
        h1.textContent = 'Title';
        const h2 = document.createElement('h1');
        h2.id = 'heading-title-2';
        h2.setAttribute('data-heading-slug', 'heading-title');
        h2.textContent = 'Heading Title';
        root.append(h1, h2);

        // Internal state restore uses exact ID -> finds h1!
        expect(findElementByExactId('heading-title')).toBe(h1);
        // Author link lookup still resolves data-heading-slug -> finds h2!
        expect(findElementByAnchor('heading-title')).toBe(h2);
    });

    test('W5-11: CR-only line endings are detected by detectUnresolvedPrefixContext and computeLineDiff', () => {
        const crMath = 'One\r\r$$\r\rx+y\r';
        expect(detectUnresolvedPrefixContext(crMath, 5)).toBe(true);

        const diffs = computeLineDiff('AAA\r\rCCC', 'AAA\r\rBBB');
        const modified = diffs.filter(d => d.type === 'modified');
        expect(modified.length).toBe(1);
        expect(modified[0].newLineNumber).toBe(3);
        expect(modified[0].newContent).toBe('BBB');
    });

    test('W5-12 & W5-14: positioned module failures get distinct IDs and retry record registration after transient bridge throw', () => {
        const root = setupShellDOM();
        const messages: Array<Record<string, unknown>> = [];
        let failFirstRecord = true;
        (window as unknown as Record<string, unknown>).webkit = {
            messageHandlers: {
                errorFeedback: {
                    postMessage: (msg: Record<string, unknown>) => {
                        if (msg.action === 'record' && failFirstRecord) {
                            failFirstRecord = false;
                            throw new Error('transient bridge failure');
                        }
                        messages.push(msg);
                    },
                },
            },
        };
        const dispose = installErrorFeedback(root, { requireOwned: true });
        try {
            commitFeedbackGeneration('gen-r5');
            const v1 = document.createElement('pre');
            v1.className = 'vega-error module-load-error';
            v1.setAttribute('data-source-line', '1');
            v1.setAttribute('data-source-line-end', '3');
            markRendererOwned(v1, 'error-node');

            const v2 = document.createElement('pre');
            v2.className = 'vega-error module-load-error';
            v2.setAttribute('data-source-line', '7');
            v2.setAttribute('data-source-line-end', '9');
            markRendererOwned(v2, 'error-node');

            root.append(v1, v2);
            // Trigger synchronous scan via re-commit or mutation flush
            commitFeedbackGeneration('gen-r5');

            const triggers = Array.from(root.querySelectorAll<HTMLButtonElement>('.error-feedback-trigger'));
            expect(triggers.length).toBe(2);

            // Clicking first trigger retries its failed initial 'record' before sending direct 'report' (H6-18)!
            triggers[0].click();
            triggers[1].click();

            const records = messages.filter(m => m.action === 'record');
            const reports = messages.filter(m => m.action === 'report');
            expect(records.length).toBe(2);
            expect(reports.length).toBe(2);
            expect(reports[0].id).not.toBe(reports[1].id);
            expect(reports[0].lineStart).toBe(1);
            expect(reports[1].lineStart).toBe(7);

            // Optional review buttons also carry distinct positioned incident IDs.
            const inspectButtons = Array.from(root.querySelectorAll<HTMLButtonElement>('[data-feedback-action="inspect"]'));
            expect(inspectButtons.length).toBe(2);
            inspectButtons[0].click();
            inspectButtons[1].click();
            const inspects = messages.filter(m => m.action === 'inspect');
            expect(inspects.length).toBe(2);
            expect(inspects[0].id).toBe(reports[0].id);
            expect(inspects[1].id).toBe(reports[1].id);
        } finally {
            dispose();
        }
    });

    test('W5-16: clearOwnedDiffMarks preserves nested search-highlight nodes inside .diff-char-added', () => {
        const root = setupShellDOM();
        const animator = new DiffAnimator();
        const diffs = computeLineDiff('ABC', 'ABCxyz', { sourceView: true });
        root.innerHTML = animator.buildSourceHTML(diffs, 'default');
        animator.attachSourceMarkListeners(root);

        const engine = new SearchEngine();
        const searchOpts = { caseSensitive: false, wholeWord: false, useRegex: false };
        const count = engine.search('xyz', searchOpts);
        expect(count).toBe(1);
        expect(root.querySelectorAll('.search-highlight').length).toBe(1);

        clearOwnedDiffMarks(root);
        // Highlight node must STILL be connected in the DOM!
        const marks = root.querySelectorAll('.search-highlight');
        expect(marks.length).toBe(1);
        expect(marks[0].textContent).toBe('xyz');
        expect(root.querySelector('.diff-char-added')).toBeNull();
    });

    test('W5-17: SearchEngine skips SVG text hidden by presentation attribute display="none"', () => {
        const root = setupShellDOM();
        root.innerHTML = `
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100">
                <g display="none"><text>Hidden Label</text></g>
                <g><text>Shown Label</text></g>
            </svg>
        `;
        const engine = new SearchEngine();
        const searchOpts = { caseSensitive: false, wholeWord: false, useRegex: false };
        expect(engine.search('Hidden Label', searchOpts)).toBe(0);
        expect(engine.search('Shown Label', searchOpts)).toBe(1);
    });

    test('W5-18: cancelling a queued body zoom via diagram smart-magnify reverts pending zoom level', () => {
        const root = setupShellDOM();
        const rafQueue: FrameRequestCallback[] = [];
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            rafQueue.push(cb);
            return rafQueue.length;
        });

        const origElementFromPoint = (document as unknown as Record<string, unknown>).elementFromPoint;
        let hitTarget: Element | null = null;
        (document as unknown as Record<string, unknown>).elementFromPoint = () => hitTarget;
        try {
            setReadingZoom(1.0);
            expect(getCurrentReadingZoom()).toBe(1.0);

            // Queue a pinch zoom to 1.5 without running RAF yet (pointer over normal body text).
            requestPinchZoom(1.0, 0.5, { x: 10, y: 10, gesture: 1, finished: false });
            expect(getCurrentReadingZoom()).toBe(1.5);

            // Now smart-magnify / resetZoomAt over a registered diagram host: must cancel pending 1.5 body zoom
            // and revert reported reading zoom back to the last committed appliedZoomLevel (1.0).
            const host = document.createElement('div');
            host.className = 'svg-image-diagram';
            const viewport = document.createElement('div');
            viewport.className = 'svg-image-viewport';
            const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
            svg.setAttribute('viewBox', '0 0 100 100');
            viewport.appendChild(svg);
            host.appendChild(viewport);
            root.appendChild(host);
            const controls = createDiagramZoomControls('svg-zoom-tools', () => {});
            registerDiagramZoom(host, controls);
            host.appendChild(controls.element);
            try {
                hitTarget = svg;
                const res = resetZoomAt({ x: 10, y: 10 });
                expect(res).toBeNull();
                // Committed body zoom was STILL 1.0, so cancelling pending 1.5 must leave current zoom at 1.0!
                expect(getCurrentReadingZoom()).toBe(1.0);
            } finally {
                controls.dispose();
            }
        } finally {
            (document as unknown as Record<string, unknown>).elementFromPoint = origElementFromPoint;
        }
    });

    test('W5-19: plain-text full selection of line-numbered code block preserves trailing LF', () => {
        const root = setupShellDOM();
        root.innerHTML = '<pre class="hljs"><code class="language-js">\tx\ny\n</code></pre>';
        addLineNumbersToCodeBlocks([root]);

        const range = document.createRange();
        range.selectNodeContents(root);
        expect(selectedContent(root, range, 'plain')).toBe('\tx\ny\n');
    });

    test('W5-20: full Markdown selection with footnotes restores raw definition without extra hr or ordered list', () => {
        const root = setupShellDOM();
        const raw = 'before[^note] text\n\n[^note]: footnote content';
        root.innerHTML = `
            <p data-source-line="1" data-source-line-end="1">before<sup class="footnote-ref"><a href="#fn1" id="fnref1">[1]</a></sup> text</p>
            <hr class="footnotes-sep">
            <section class="footnotes"><ol class="footnotes-list">
                <li id="fn1" class="footnote-item"><p data-source-line="3" data-source-line-end="3">footnote content <a href="#fnref1" class="footnote-backref">↩︎</a></p></li>
            </ol></section>
        `;
        rememberRenderedSource(root, raw, 0, false);

        const range = document.createRange();
        range.selectNodeContents(root);
        const md = selectedContent(root, range, 'markdown');
        expect(md).toBe('before[^note] text\n\n[^note]: footnote content');
        expect(md).not.toContain('* * *');
        expect(md).not.toContain('1.');
    });

    test('W5-21: clearRenderedSource releases stored Markdown source snapshot for root', () => {
        const root = setupShellDOM();
        root.innerHTML = '<p data-source-line="1" data-source-line-end="1">hello</p>';
        rememberRenderedSource(root, '**hello**', 0, false);
        clearRenderedSource(root);

        const range = document.createRange();
        range.selectNodeContents(root);
        // Without remembered source, selection converts live DOM ('hello') instead of returning cleared raw '**hello**'.
        expect(selectedContent(root, range, 'markdown')).toBe('hello');
    });

    test('W5-22: narrow-window Escape closes Help overlay first without closing TOC overlay behind it', () => {
        setupShellDOM();
        Object.defineProperty(window, 'innerWidth', { value: 660, configurable: true });
        const toc = new TableOfContents('toc-container');
        try {
            toc.render([{ level: 1, text: 'Intro', id: 'intro', children: [] }]);
            toc.show();
            const nav = document.getElementById('toc-navigation')!;
            expect(nav.hidden).toBe(false);

            // Simulate visible Help overlay above TOC.
            const help = document.createElement('div');
            help.id = 'help-overlay';
            help.className = 'help-overlay-visible';
            document.body.appendChild(help);

            document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
            // TOC MUST still be open because Help is visible!
            expect(nav.hidden).toBe(false);

            // Once Help closes, a second Escape closes TOC.
            help.classList.remove('help-overlay-visible');
            document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
            expect(nav.hidden).toBe(true);
        } finally {
            toc.dispose();
        }
    });

    test('W5-23: TOC and ReadingStatus hoist root layout measurement to once per scroll frame and share visible headings', () => {
        const root = setupShellDOM();
        let rootRectReads = 0;
        root.getBoundingClientRect = () => {
            rootRectReads++;
            return { width: 800, height: 2000, top: 0, left: 0, right: 800, bottom: 2000, x: 0, y: 0, toJSON: () => ({}) } as DOMRect;
        };
        const headings = [];
        let headingRectReads = 0;
        for (let i = 1; i <= 50; i++) {
            const h = document.createElement('h2');
            h.id = `h-${i}`;
            h.textContent = `Heading ${i}`;
            h.getClientRects = () => {
                headingRectReads++;
                return [{ top: i * 40, bottom: i * 40 + 20, left: 0, right: 200, width: 200, height: 20 } as DOMRect] as unknown as DOMRectList;
            };
            h.getBoundingClientRect = () => ({ top: i * 40, bottom: i * 40 + 20, left: 0, right: 200, width: 200, height: 20, x: 0, y: i * 40, toJSON: () => ({}) } as DOMRect);
            root.appendChild(h);
            headings.push({ level: 2, text: `Heading ${i}`, id: `h-${i}`, children: [] });
        }

        const rafs: FrameRequestCallback[] = [];
        jest.spyOn(window, 'requestAnimationFrame').mockImplementation(cb => {
            rafs.push(cb);
            return rafs.length;
        });

        const statusEl = document.getElementById('reading-status')!;
        const status = new ReadingStatus(statusEl);
        const toc = new TableOfContents('toc-container');
        try {
            status.render('doc');
            toc.render(headings);
            // Flush initial frame.
            while (rafs.length) rafs.shift()!(0);

            // Reset counters and dispatch ONE scroll frame!
            rootRectReads = 0;
            headingRectReads = 0;
            window.dispatchEvent(new Event('scroll'));
            while (rafs.length) rafs.shift()!(0);

            // Root rect must be read at most a tiny constant number of times (NOT 2 * 50 = 100!),
            // and headings must be scanned at most ONCE (50), not duplicated by ReadingStatus (100)!
            expect(rootRectReads).toBeLessThanOrEqual(5);
            expect(headingRectReads).toBeLessThanOrEqual(50);
        } finally {
            toc.dispose();
            status.dispose();
        }
    });

    test('S5-12: FollowFile.notifyUserScroll pauses active Follow session', () => {
        const root = setupShellDOM();
        const follow = new FollowFile(root);
        try {
            follow.set(true);
            expect(follow.status().paused).toBe(false);
            follow.notifyUserScroll();
            expect(follow.status().paused).toBe(true);
        } finally {
            follow.dispose();
        }
    });

    test('W5-04 & H5-22/S5-24: waitForExportReady aborts immediately on AbortSignal and attributes specific diagram engine', async () => {
        const root = setupShellDOM();
        // 1. W13-21: Use controlled fake timers so abort correctness never depends on a wall-clock budget!
        const img = document.createElement('img');
        img.src = 'https://example.com/slow.png';
        Object.defineProperty(img, 'complete', { value: false });
        root.appendChild(img);

        jest.useFakeTimers();
        try {
            const controller = new AbortController();
            const waitPromise = waitForExportReady(5000, () => {}, false, controller.signal);
            controller.abort();
            // Rejects immediately via microtasks WITHOUT advancing the 5,000 ms timeout.
            await expect(waitPromise).rejects.toThrow('Document changed during export');
        } finally {
            jest.useRealTimers();
        }

        // 2. Single Vega failure reports engine: 'vega' (not mermaid); mixed failures omit specific engine.
        root.innerHTML = '<div class="vega-error">Vega failed</div>';
        markRendererOwned(root.firstElementChild!, 'error-node');
        const vegaPrep = await prepareExport(() => waitForExportReady(1000, () => {}, true));
        expect(vegaPrep).toEqual({ status: 'diagram', engine: 'vega' });

        const mixed = document.createElement('div');
        mixed.className = 'graphviz-error';
        markRendererOwned(mixed, 'error-node');
        root.appendChild(mixed);
        const mixedPrep = await prepareExport(() => waitForExportReady(1000, () => {}, true));
        expect(mixedPrep).toEqual({ status: 'diagram' });
        expect(new DiagramExportError('err', 'typst').engine).toBe('typst');
    });
});
