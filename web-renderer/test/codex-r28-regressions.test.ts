/**
 * Isolated regression tests for Round 28 Codex Astra Max 6.3 blind audit (Web Renderer W28-01..W28-15).
 * (W28-16 is verified in mermaid-limit-real.test.ts;
 *  W28-17 is verified in bundle-artifact.postbuild.test.ts.)
 */
import MarkdownIt from 'markdown-it';
import { TextDecoder, TextEncoder } from 'util';
import * as fs from 'fs';
import * as path from 'path';

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: jest.fn(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="60" viewBox="0 0 120 60"><rect width="120" height="60"/></svg>`,
        })),
    },
}));

Object.assign(globalThis, { TextDecoder, TextEncoder });

const actualMathEngine = jest.requireActual('../src/math-engine') as typeof import('../src/math-engine');
const renderMathSourcesMock = jest.fn((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
    actualMathEngine.renderMathSources(...args)
);
jest.mock('../src/math-engine', () => ({
    ...jest.requireActual('../src/math-engine'),
    renderMathSources: (...args: Parameters<typeof actualMathEngine.renderMathSources>) => renderMathSourcesMock(...args),
}));

import '../src/index';
import { installMathSyntax } from '../src/math-syntax';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { applyPinchZoom, setReadingZoom } from '../src/reading-zoom';
import { createDiagramZoomControls, registerDiagramZoom } from '../src/diagram-zoom-controls';
import { rebindMermaidSVG } from '../src/mermaid-layout';
import { selectedContent } from '../src/selection-content';
import * as blockCopyModule from '../src/block-copy';

describe('Round 28 Codex audit regressions (W28-01..W28-15)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        document.documentElement.lang = 'en';
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualMathEngine.renderMathSources>) =>
            actualMathEngine.renderMathSources(...args)
        );

        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="toc-button-container"></div>
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="collapse-btn-container"></div>
            <div id="reading-controls"></div>
            <div id="reading-status"></div>
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="loading-status"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.removeAttribute('data-line-numbers');
        document.documentElement.style.removeProperty('--zoom-scale');
        window.getSelection()?.removeAllRanges();
        delete (window as unknown as { webkit?: unknown }).webkit;
        (window as unknown as { __fluxContext?: string }).__fluxContext = 'app';
        window.setQuickLookFollow(false);
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
    });

    test('W28-01: unfinished display opener before ATX heading does not swallow heading or later paired display block', () => {
        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md, 'w28-01');
        const doc = '$$unfinished\n# Results\n\n$$\nx+1\n$$\n';
        const tokens = md.parse(doc, {});

        const headingOpenIdx = tokens.findIndex(t => t.type === 'heading_open');
        expect(headingOpenIdx).toBeGreaterThan(-1);
        expect(tokens[headingOpenIdx + 1]?.content).toBe('Results');
        expect(sources).toHaveLength(1);
        expect(sources[0].payload.trim()).toBe('x+1');
        expect(sources[0].firstLine).toBe(4);
        expect(sources[0].lastLine).toBe(6);
        const leadingParagraph = tokens.find(t => t.type === 'inline' && t.content.includes('$$unfinished'));
        expect(leadingParagraph).toBeDefined();

        // Control: a single valid multiline display block still parses intact.
        const controlMd = new MarkdownIt({ html: true });
        const controlSources = installMathSyntax(controlMd, 'w28-01-ctrl');
        controlMd.parse('$$\na + b\nc + d\n$$\n', {});
        expect(controlSources).toHaveLength(1);
        expect(controlSources[0].payload.trim()).toBe('a + b\nc + d');
    });

    test('W28-02: HTML comment containing [ does not poison inline math interval bracket depth', () => {
        for (const [withComment, withoutComment] of [
            ['Range <!-- [ --> is $(0,1]$ today.', 'Range is $(0,1]$ today.'],
            ['Range <!-- [ --> is \\((0,1]\\) today.', 'Range is \\((0,1]\\) today.'],
        ] as const) {
            const mdA = new MarkdownIt({ html: true });
            const sourcesA = installMathSyntax(mdA, 'w28-02-a');
            mdA.parse(withComment, {});
            expect(sourcesA).toHaveLength(1);
            expect(sourcesA[0].payload).toBe('(0,1]');

            const mdB = new MarkdownIt({ html: true });
            const sourcesB = installMathSyntax(mdB, 'w28-02-b');
            mdB.parse(withoutComment, {});
            expect(sourcesB).toHaveLength(1);
            expect(sourcesB[0].payload).toBe('(0,1]');
        }

        // Negative control: a real unclosed Markdown bracket still prevents crossing the label boundary.
        const negMd = new MarkdownIt({ html: true });
        const negSources = installMathSyntax(negMd, 'w28-02-neg');
        negMd.parse('[unclosed label $(0,1]$', {});
        expect(negSources).toHaveLength(0);

        // Positive link control: an HTML comment with `]` inside a real link label does not reset depth.
        const linkMd = new MarkdownIt({ html: true });
        const linkSources = installMathSyntax(linkMd, 'w28-02-link');
        linkMd.parse('[label <!-- ] --> $(0,1]$](https://example.com)', {});
        expect(linkSources).toHaveLength(0);
    });

    test('W28-03: Source View restores reassigned heading ID to the matching fingerprint row while keeping rename fallback', () => {
        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('# Chapter 1\n\nBody text\n', 'default', undefined, {
            context: 'app',
            documentId: 'doc-w28-03',
        });
        const firstHeadingRow = preview.querySelector<HTMLElement>('.source-diff-line#chapter-1')!;
        expect(firstHeadingRow).not.toBeNull();
        firstHeadingRow.getBoundingClientRect = () => new DOMRect(0, 24, 600, 20);
        document.elementFromPoint = jest.fn(() => firstHeadingRow);
        const saved = captureReadingState();
        expect(saved.id).toBe('chapter-1');
        expect(saved.mode).toBe('source');

        window.renderSource('# Chapter-1\n\nLong intro\n\n# Chapter 1\n\nBody text\n', 'default', undefined, {
            context: 'app',
            documentId: 'doc-w28-03',
        });
        const newCollisionRow = preview.querySelector<HTMLElement>('.source-diff-line#chapter-1')!;
        const shiftedOriginalRow = preview.querySelector<HTMLElement>('.source-diff-line#chapter-1-1')!;
        expect(newCollisionRow).not.toBeNull();
        expect(shiftedOriginalRow).not.toBeNull();
        newCollisionRow.getBoundingClientRect = () => new DOMRect(0, 100, 600, 20);
        shiftedOriginalRow.getBoundingClientRect = () => new DOMRect(0, 724, 600, 20);

        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        restoreReadingState(saved);
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 700 }));

        // Control: genuine rename without a matching fingerprint still falls back to exact ID.
        window.renderSource('# Chapter 1 Revised\n\nBody text\n', 'default', undefined, {
            context: 'app',
            documentId: 'doc-w28-03',
        });
        const renamedRow = preview.querySelector<HTMLElement>('.source-diff-line')!;
        renamedRow.id = 'chapter-1';
        renamedRow.getBoundingClientRect = () => new DOMRect(0, 124, 600, 20);
        scrollBySpy.mockClear();
        restoreReadingState(saved);
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 100 }));
    });

    test('W28-04: Source View honors native fontSize, setFontSize, and adjustFontSize with synchronized row height', () => {
        const diffCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/diff-animations.css'), 'utf8');
        const sourceCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/source-view.css'), 'utf8');
        const styleEl = document.createElement('style');
        styleEl.textContent = `${diffCss}\n${sourceCss}`;
        document.head.appendChild(styleEl);

        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('alpha\nbeta\n', 'default', undefined, {
            context: 'quicklook',
            fontSize: 20,
            documentId: 'doc-w28-04',
        });

        expect(preview.style.fontSize).toBe('20px');
        expect(preview.style.getPropertyValue('--source-font-size')).toBe('20px');
        const wrap = preview.querySelector<HTMLElement>('.source-diff-wrap')!;
        const line = preview.querySelector<HTMLElement>('.source-diff-line')!;
        const gutter = preview.querySelector<HTMLElement>('.source-diff-line-num')!;
        expect(wrap).not.toBeNull();
        expect(line).not.toBeNull();
        expect(gutter).not.toBeNull();
        expect(diffCss).toMatch(/\.source-diff-wrap\s*\{[^}]*font-size:\s*var\(--source-font-size,\s*13px\)/);
        expect(diffCss).toMatch(/--line-row-height:\s*calc\(var\(--source-font-size,\s*13px\)\s*\*\s*1\.5\)/);
        expect(diffCss).toMatch(/\.source-diff-line-num\s*\{[^}]*height:\s*var\(--line-row-height/);
        expect(diffCss).toMatch(/\.source-diff-line\s*\{[^}]*min-height:\s*var\(--line-row-height/);
        expect(sourceCss).toMatch(/\.source-view\s+\.source-pre\s*\{[^}]*font-size:\s*var\(--source-font-size,\s*13px\)/);
        expect(getComputedStyle(line).lineHeight).toBe(getComputedStyle(gutter).lineHeight);

        window.setFontSize(24);
        expect(preview.style.fontSize).toBe('24px');
        expect(preview.style.getPropertyValue('--source-font-size')).toBe('24px');

        window.adjustFontSize(2);
        expect(preview.style.fontSize).toBe('26px');
        expect(preview.style.getPropertyValue('--source-font-size')).toBe('26px');
    });

    test('W28-05: Mermaid SVG replacement between pinch samples preserves base factor and never transfers pinch to page', () => {
        document.body.innerHTML = '<div id="markdown-preview"><p>Body</p><div class="mermaid"><div class="mermaid-viewport"><svg></svg></div></div></div>';
        const preview = document.getElementById('markdown-preview')!;
        const host = preview.querySelector<HTMLElement>('.mermaid')!;
        const viewport = host.querySelector<HTMLElement>('.mermaid-viewport')!;
        const initialSvg = host.querySelector<SVGSVGElement>('svg')!;
        initialSvg.getBoundingClientRect = () => new DOMRect(0, 100, 100, 100);
        const controls = createDiagramZoomControls('mermaid-tools', jest.fn());
        host.prepend(controls.element);
        registerDiagramZoom(host, controls);

        document.elementFromPoint = jest.fn(() => initialSvg);
        expect(applyPinchZoom(1, 0.2, { x: 40, y: 140, gesture: 2805 })).toBeNull();
        expect(controls.factor).toBeCloseTo(1.2);

        // Simulate theme refresh replacing the SVG in place inside the still-connected host.
        const replacementSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        replacementSvg.getBoundingClientRect = () => new DOMRect(0, 100, 100, 100);
        viewport.replaceChildren(replacementSvg);
        rebindMermaidSVG(host, replacementSvg);

        // Even if the pointer now hits page prose, the gesture must stay on the diagram and apply 1.6 (not 1.92).
        document.elementFromPoint = jest.fn(() => preview.querySelector('p'));
        expect(applyPinchZoom(1, 0.6, { x: 40, y: 140, gesture: 2805, finished: true })).toBeNull();
        expect(controls.factor).toBeCloseTo(1.6);
        expect(preview.style.getPropertyValue('zoom')).toBe('');

        // Disappearing host mid-gesture suppresses the remainder without transferring to page.
        document.elementFromPoint = jest.fn(() => replacementSvg);
        expect(applyPinchZoom(1, 0.2, { x: 40, y: 140, gesture: 2806 })).toBeNull();
        host.remove();
        document.elementFromPoint = jest.fn(() => preview.querySelector('p'));
        expect(applyPinchZoom(1, 0.8, { x: 40, y: 140, gesture: 2806, finished: true })).toBeNull();
        expect(preview.style.getPropertyValue('zoom')).toBe('');
    });

    test('W28-06: cancelling a pending reload immediately aborts stale waitForExportReady without waiting for timeout', async () => {
        jest.useFakeTimers();
        const committedGenerations: string[] = [];
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                domCommitted: {
                    postMessage: (payload: { generation: string }) => { committedGenerations.push(payload.generation); },
                },
            },
        };

        await window.renderMarkdown('Plain document A', {
            context: 'quicklook',
            documentId: 'doc-w28-06',
            documentGeneration: 'gen-A',
        });
        expect(committedGenerations).toEqual(['gen-A']);

        let releaseMath!: () => void;
        let mathEntered!: () => void;
        const enteredPromise = new Promise<void>(resolve => { mathEntered = resolve; });
        const mathHold = new Promise<void>(resolve => { releaseMath = resolve; });
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            mathEntered();
            await mathHold;
            return actualMathEngine.renderMathSources(...args);
        });

        const renderB = window.renderMarkdown('$$E=mc^2$$', {
            context: 'quicklook',
            documentId: 'doc-w28-06',
            documentGeneration: 'gen-B',
        });
        await enteredPromise;

        const staleWait = window.waitForExportReady(15_000);
        const cancelResult = window.cancelPendingRender('gen-B');
        expect(cancelResult).toEqual({ cancelled: true, committed: false });

        // Old export wait must reject promptly without advancing timers or releasing math.
        await expect(staleWait).rejects.toThrow(/Document changed during export/i);
        // New export on restored A must succeed promptly.
        await expect(window.prepareExport()).resolves.toMatchObject({ status: 'ready' });

        releaseMath();
        await renderB;
        expect(committedGenerations).toEqual(['gen-A']);
    });

    test('W28-07: cancelling a deferred Source reload between beforeprint and afterprint restores live Source DOM', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const committedGenerations: string[] = [];
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                domCommitted: {
                    postMessage: (payload: { generation: string }) => { committedGenerations.push(payload.generation); },
                },
            },
        };

        window.renderSource('# Heading A\nBody line A\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w28-07',
            documentGeneration: 'gen-src-A',
        });
        const originalWrap = preview.querySelector<HTMLElement>('.source-diff-wrap')!;
        const headingRow = preview.querySelector<HTMLElement>('.source-diff-line#heading-a')!;
        expect(originalWrap).not.toBeNull();
        expect(headingRow).not.toBeNull();

        // Create an active selection inside Source A so same-file Source B defers.
        const selRange = document.createRange();
        selRange.selectNodeContents(headingRow);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(selRange);

        const deferredB = window.renderSource('# Heading B\nBody line B\n', 'default', undefined, {
            context: 'quicklook',
            documentId: 'doc-w28-07',
            documentGeneration: 'gen-src-B',
        });
        expect(deferredB).toBeInstanceOf(Promise);

        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelector('.source-print-wrap')).not.toBeNull();

        expect(window.cancelPendingRender('gen-src-B')).toEqual({ cancelled: true, committed: false });

        window.dispatchEvent(new Event('afterprint'));
        expect(preview.querySelector('.source-print-wrap')).toBeNull();
        expect(preview.querySelector('.source-diff-wrap')).toBe(originalWrap);
        expect(preview.querySelector('.source-diff-line#heading-a')).toBe(headingRow);

        sel.removeAllRanges();
        await deferredB;
        expect(committedGenerations).toEqual(['gen-src-A']);
    });

    test('W28-08: stopping Follow during pre-commit plain update preserves visible equation and MathJax stylesheet', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const copyCallbacks: Array<{ id: string; generation: string }> = [];
        (window as unknown as { webkit?: unknown }).webkit = {
            messageHandlers: {
                blockCopy: {
                    postMessage: (payload: { id: string; generation: string }) => { copyCallbacks.push(payload); },
                },
            },
        };
        let liveController: blockCopyModule.CopyController | undefined;
        const realInstallBlockCopy = blockCopyModule.installBlockCopy;
        const installSpy = jest.spyOn(blockCopyModule, 'installBlockCopy').mockImplementation((...args) => {
            const ctrl = realInstallBlockCopy(...args);
            liveController = ctrl;
            return ctrl;
        });

        try {
            const baseOpts = {
                context: 'quicklook' as const,
                followFile: true,
                showCopyButtons: true,
                documentId: 'doc-w28-08',
                documentGeneration: 'gen-math-1',
            };
            await window.renderMarkdown('$$E=mc^2$$\n', baseOpts);
            window.setQuickLookFollow(true);

            const eqBefore = preview.querySelector<HTMLElement>('.flux-math-source')!;
            const styleBefore = document.head.querySelector<HTMLStyleElement>('#flux-math-styles')!;
            expect(eqBefore).not.toBeNull();
            expect(styleBefore).not.toBeNull();
            const cssBefore = styleBefore.textContent || '';
            expect(cssBefore.length).toBeGreaterThan(0);

            // Start a pending block-copy request on the equation so the automatic plain update pauses at waitForSafeCommit.
            expect(liveController).toBeDefined();
            const copyPromise = liveController!.copy(eqBefore);
            await Promise.resolve();
            expect(copyCallbacks.length).toBe(1);

            const updatePromise = window.renderMarkdown('Plain text only\n', {
                ...baseOpts,
                documentGeneration: 'gen-plain-2',
                followAutomaticUpdate: true,
            });
            await Promise.resolve();

            // Turn Follow off while waiting on the pending block copy, then finish the copy.
            window.setQuickLookFollow(false);
            window.blockCopyResult(copyCallbacks[0].id, copyCallbacks[0].generation, true);
            await copyPromise;

            const result = await updatePromise;
            expect(result).toEqual({ followInactive: true });
            expect(preview.querySelector('.flux-math-source')).toBe(eqBefore);
            const styleAfterAbort = document.head.querySelector<HTMLStyleElement>('#flux-math-styles');
            expect(styleAfterAbort).not.toBeNull();
            expect(styleAfterAbort?.textContent).toBe(cssBefore);

            // Subsequent committed plain render DOES remove #flux-math-styles.
            await window.renderMarkdown('Plain text only\n', {
                ...baseOpts,
                documentGeneration: 'gen-plain-3',
            });
            expect(document.head.querySelector('#flux-math-styles')).toBeNull();
        } finally {
            installSpy.mockRestore();
        }
    });

    test('W28-09: partial Markdown copy in <pre> excludes unselected trailing or leading <img> while full copy preserves raw block', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const tinyPng = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

        for (const html of [
            '<pre>alpha<img alt="chart" src="chart.png"></pre>',
            '<pre><img alt="chart" src="chart.png">alpha</pre>',
        ]) {
            await window.renderMarkdown(html, {
                context: 'app',
                showCopyButtons: false,
                imageData: { 'chart.png': tinyPng },
                documentId: 'doc-w28-09',
            });
            const pre = preview.querySelector<HTMLElement>('pre')!;
            const textNode = Array.from(pre.childNodes).find(n => n.nodeType === Node.TEXT_NODE && n.textContent === 'alpha') as Text;
            expect(textNode).toBeDefined();

            const partial = document.createRange();
            partial.setStart(textNode, 0);
            partial.setEnd(textNode, 5);
            const partialMd = selectedContent(preview, partial, 'markdown');
            expect(partialMd).not.toBeNull();
            expect(partialMd!).toContain('alpha');
            expect(partialMd!).not.toContain('chart.png');
            expect(partialMd!).not.toContain('<img');
            expect(partialMd!).not.toContain('![chart]');

            const full = document.createRange();
            full.selectNodeContents(pre);
            const fullMd = selectedContent(preview, full, 'markdown');
            expect(fullMd).toBe(html);
        }
    });

    test('W28-10: early Contents click during progressive rendering defers until exact heading mounts and cancels on supersede', async () => {
        const preview = document.getElementById('markdown-preview')!;
        Object.defineProperty(window, 'innerWidth', { value: 1200, configurable: true });
        const longPara = 'word '.repeat(5500);
        const doc = `<div id="a_b">Intro</div>\n\n${longPara}\n\n# A-B\n\nTail text\n`;

        const origSetTimeout = window.setTimeout.bind(window);
        const queuedTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                queuedTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const scrolledTargets: Element[] = [];
        const origScrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = function (this: Element) {
            scrolledTargets.push(this);
        };

        try {
            const renderPromise = window.renderMarkdown(doc, {
                context: 'app',
                progressive: true,
                documentId: 'doc-w28-10',
            });
            for (let i = 0; i < 8; i++) await Promise.resolve();

            // Wait for first slice to mount while second slice is queued.
            expect(preview.querySelector('#a_b')).not.toBeNull();
            expect(preview.querySelector('h1#a-b')).toBeNull();

            const tocLink = document.querySelector<HTMLAnchorElement>('#toc-container a.toc-link[data-target="a-b"]')!;
            expect(tocLink).not.toBeNull();
            tocLink.click();

            // Must NOT jump to fuzzy match `<div id="a_b">Intro</div>`.
            expect(scrolledTargets).toEqual([]);

            // Release progressive slice tasks; heading mounts and receives the deferred scroll once.
            timeoutSpy.mockRestore();
            while (queuedTasks.length > 0) {
                const task = queuedTasks.shift()!;
                task();
                await new Promise(resolve => origSetTimeout(resolve, 0));
            }
            await renderPromise;
            const mountedHeading = preview.querySelector<HTMLElement>('h1#a-b')!;
            expect(mountedHeading).not.toBeNull();
            expect(scrolledTargets).toEqual([mountedHeading]);

            // Superseding render cancels a pending provisional TOC click so it never replays.
            scrolledTargets.length = 0;
            const queuedTasks2: Array<() => void> = [];
            const timeoutSpy2 = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
                if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                    queuedTasks2.push(() => fn(...args));
                    return 99999 as unknown as number;
                }
                return origSetTimeout(fn, delay, ...args);
            }) as unknown as typeof window.setTimeout);
            try {
                const render2 = window.renderMarkdown(doc, {
                    context: 'app',
                    progressive: true,
                    documentId: 'doc-w28-10-b',
                });
                for (let i = 0; i < 8; i++) await Promise.resolve();
                const tocLink2 = document.querySelector<HTMLAnchorElement>('#toc-container a.toc-link[data-target="a-b"]')!;
                expect(tocLink2).not.toBeNull();
                tocLink2.click();
                expect(scrolledTargets).toEqual([]);

                const render3 = window.renderMarkdown('# Replaced\n', {
                    context: 'app',
                    progressive: false,
                    documentId: 'doc-w28-10-c',
                });
                timeoutSpy2.mockRestore();
                while (queuedTasks2.length > 0) {
                    const task = queuedTasks2.shift()!;
                    task();
                    await new Promise(resolve => origSetTimeout(resolve, 0));
                }
                await Promise.all([render2, render3]);
                expect(scrolledTargets).toEqual([]);
            } finally {
                timeoutSpy2.mockRestore();
            }
        } finally {
            timeoutSpy.mockRestore();
            Element.prototype.scrollIntoView = origScrollIntoView;
        }
    });

    test('W28-11: Follow append preserves RTL direction for authored .markdown-alert-title prose while still ignoring generated alert labels', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseline = '<div class="markdown-alert-title">تنبيه هام للغاية</div>\n\nA\n\n';
        const suffix = 'B\n';
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w28-11',
            documentGeneration: 'gen-w28-11',
        };

        await window.renderMarkdown('Seed', opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseline, opts);
        const titleElBefore = preview.querySelector('.markdown-alert-title')!;
        expect(titleElBefore).not.toBeNull();
        expect(preview.getAttribute('dir')).toBe('rtl');

        await window.renderMarkdown(suffix, { ...opts, followAppendBase: baseline.length });
        expect(preview.querySelector('.markdown-alert-title')).toBe(titleElBefore);
        const dirAfterAppend = preview.getAttribute('dir');

        // Compare against a fresh full render of the exact same combined bytes.
        window.setQuickLookFollow(false);
        await window.renderMarkdown(baseline + suffix, { ...opts, documentId: 'doc-w28-11-full' });
        expect(dirAfterAppend).toBe(preview.getAttribute('dir'));
        expect(dirAfterAppend).toBe('rtl');

        // Control: generated Markdown GitHub alert title (`> [!NOTE]`) stays excluded on Follow append.
        const alertBase = '> [!NOTE]\n> مرحبا بالعالم\n\n';
        await window.renderMarkdown('Seed', { ...opts, documentId: 'doc-w28-11-ctrl' });
        window.setQuickLookFollow(true);
        await window.renderMarkdown(alertBase, { ...opts, documentId: 'doc-w28-11-ctrl' });
        expect(preview.getAttribute('dir')).toBe('rtl');
        await window.renderMarkdown('!\n', { ...opts, documentId: 'doc-w28-11-ctrl', followAppendBase: alertBase.length });
        expect(preview.getAttribute('dir')).toBe('rtl');
    });

    test('W28-12: disabling Mermaid preserves line numbers on mermaid fences while enabled Mermaid stays diagram-hosted without gutter', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = '```mermaid\ngraph TD\n  A --> B\n  B --> C\n```\n';

        await window.renderMarkdown(doc, {
            context: 'app',
            enableMermaid: false,
            showLineNumbers: true,
            showCopyButtons: false,
            documentId: 'doc-w28-12-off',
        });
        const pre = preview.querySelector<HTMLElement>('pre.hljs')!;
        expect(pre).not.toBeNull();
        expect(pre.classList.contains('line-numbers')).toBe(true);
        const codeLines = Array.from(pre.querySelectorAll<HTMLElement>('.code-line'));
        expect(codeLines.map(el => el.getAttribute('data-line'))).toEqual(['1', '2', '3']);
        expect(codeLines.map(el => el.textContent).join('\n')).toBe('graph TD\n  A --> B\n  B --> C');

        // Control: with Mermaid enabled, it renders as a diagram host with no code line-number gutter.
        await window.renderMarkdown(doc, {
            context: 'app',
            enableMermaid: true,
            showLineNumbers: true,
            showCopyButtons: false,
            documentId: 'doc-w28-12-on',
        });
        const diagramHost = preview.querySelector<HTMLElement>('.mermaid')!;
        expect(diagramHost).not.toBeNull();
        expect(diagramHost.querySelector('svg')).not.toBeNull();
        expect(diagramHost.querySelector('.code-line')).toBeNull();
    });

    test('W28-13: same-file reload during print preserves active Find match index and discards it when query changes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const doc = 'alpha one\n\nalpha two\n\nalpha three\n';
        await window.renderMarkdown(doc, { context: 'app', documentId: 'doc-w28-13' });

        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container input.search-input')!;
        expect(input).not.toBeNull();
        input.value = 'alpha';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        expect(counter).not.toBeNull();
        expect(counter.textContent).toContain('2/3');

        window.dispatchEvent(new Event('beforeprint'));
        await window.renderMarkdown(doc + '\nunrelated fourth\n', { context: 'app', documentId: 'doc-w28-13' });
        window.dispatchEvent(new Event('afterprint'));

        expect(counter.textContent).toContain('2/3');
        const activeMark = preview.querySelector<HTMLElement>('.search-highlight-active');
        expect(activeMark?.closest('p')?.textContent).toContain('alpha two');

        // Negative control: changing query during print resets index to 1/N.
        window.dispatchEvent(new Event('beforeprint'));
        input.value = 'beta';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await window.renderMarkdown('beta one\n\nbeta two\n\nbeta three\n', { context: 'app', documentId: 'doc-w28-13' });
        window.dispatchEvent(new Event('afterprint'));
        expect(counter.textContent).toContain('1/3');
    });

    test('W28-14: disabled math fence preserves multiline formatting and indentation while keeping inline math unchanged', async () => {
        const mathCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/math.css'), 'utf8');
        const styleEl = document.createElement('style');
        styleEl.textContent = mathCss;
        document.head.appendChild(styleEl);

        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Inline $x+1$ here.\n\n```math\na = 1\n  b = 2\n```\n', {
            context: 'app',
            enableKatex: false,
            documentId: 'doc-w28-14',
        });

        const blockMath = preview.querySelector<HTMLElement>('div.flux-math-source')!;
        const inlineMath = preview.querySelector<HTMLElement>('span.flux-math-source')!;
        expect(blockMath).not.toBeNull();
        expect(inlineMath).not.toBeNull();
        expect(blockMath.classList.contains('flux-math')).toBe(false);
        expect(blockMath.querySelector('mjx-container')).toBeNull();
        expect(blockMath.textContent).toContain('a = 1\n  b = 2');
        expect(getComputedStyle(blockMath).whiteSpace).toBe('pre-wrap');
        expect(getComputedStyle(blockMath).textAlign).toBe('left');
        expect(getComputedStyle(inlineMath).whiteSpace).not.toBe('pre-wrap');
    });

    test('W28-15: dark Source print stylesheet switches print wrapper and line numbers to light palette without mutating screen theme', () => {
        const sourceCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/source-view.css'), 'utf8');
        const printCss = fs.readFileSync(path.resolve(__dirname, '../src/styles/print.css'), 'utf8');
        // Extract inner @media print block so jsdom can evaluate computed print styles directly.
        const printInner = printCss.replace(/^[\s\S]*?@media\s+print\s*\{/, '').replace(/\}\s*$/, '');
        expect(printInner.length).toBeGreaterThan(100);

        const preview = document.getElementById('markdown-preview')!;
        window.renderSource('line one\nline two\n', 'dark', undefined, {
            context: 'app',
            showLineNumbers: true,
            documentId: 'doc-w28-15',
        });
        expect(document.documentElement.getAttribute('data-theme')).toBe('dark');

        // Screen mode keeps dark source palette.
        const screenStyle = document.createElement('style');
        screenStyle.textContent = sourceCss;
        document.head.appendChild(screenStyle);
        const screenWrap = preview.querySelector<HTMLElement>('.source-diff-wrap')!;
        expect(screenWrap.classList.contains('source-view-dark')).toBe(true);

        // Enter print and apply the extracted @media print rules.
        window.dispatchEvent(new Event('beforeprint'));
        const printStyle = document.createElement('style');
        printStyle.textContent = printInner;
        document.head.appendChild(printStyle);

        const printWrap = preview.querySelector<HTMLElement>('.source-print-wrap')!;
        const printNum = preview.querySelector<HTMLElement>('.source-print-num')!;
        expect(printWrap).not.toBeNull();
        expect(printNum).not.toBeNull();
        const wrapStyle = getComputedStyle(printWrap);
        const numStyle = getComputedStyle(printNum);
        expect(wrapStyle.backgroundColor).toBe('rgb(255, 255, 255)');
        expect(wrapStyle.color).toBe('rgb(0, 0, 0)');
        expect(numStyle.backgroundColor).toBe('rgb(255, 255, 255)');
        expect(numStyle.color).toBe('rgb(89, 99, 110)');

        // Leave print: dark screen theme and dark wrapper return intact.
        printStyle.remove();
        window.dispatchEvent(new Event('afterprint'));
        expect(document.documentElement.getAttribute('data-theme')).toBe('dark');
        expect(preview.querySelector('.source-diff-wrap')?.classList.contains('source-view-dark')).toBe(true);
    });

    test('H28-06: bindReadingDocumentIdentity binds resolved documentId onto mounted source render, enables native Back and saves, and rejects stale generations', () => {
        const readingMessages: Array<Record<string, unknown>> = [];
        window.webkit = {
            ...(window.webkit || {}),
            messageHandlers: {
                ...(window.webkit?.messageHandlers || {}),
                readingJourney: {
                    postMessage: (msg: unknown) => {
                        readingMessages.push(msg as Record<string, unknown>);
                    },
                },
            },
        };

        // Mount an uncached Source render with NO initial documentId (mirrors uncached source render before storage answers).
        window.setFeedbackGeneration('gen-source-1', { sameDocument: false });
        window.renderSource('# Source Page\n\nLine 1\nLine 2\n', 'light', undefined, {
            context: 'app',
            documentGeneration: 'gen-source-1',
        });
        window.updateReadingNavigation(true, false);

        // Before delayed binding completes, navigating Back cannot post a native message with empty documentId.
        window.navigateReadingHistory(-1);
        expect(readingMessages).toHaveLength(0);

        // Wrong generation is rejected cleanly.
        expect(window.bindReadingDocumentIdentity('doc-id-A', 'gen-wrong')).toBe(false);
        expect(readingMessages).toHaveLength(0);

        // Matching generation binds documentId cleanly; Back posts exactly one native navigate message with doc-id-A & gen-source-1.
        expect(window.bindReadingDocumentIdentity('doc-id-A', 'gen-source-1')).toBe(true);
        window.navigateReadingHistory(-1);
        const navMessages = readingMessages.filter(m => m.action === 'navigate');
        expect(navMessages).toHaveLength(1);
        expect(navMessages[0].documentId).toBe('doc-id-A');
        expect(navMessages[0].generation).toBe('gen-source-1');
        expect(navMessages[0].direction).toBe(-1);

        // Subsequent reading saves carry doc-id-A as well.
        window.dispatchEvent(new Event('pagehide'));
        const saveMessages = readingMessages.filter(m => m.action === 'save');
        expect(saveMessages.length).toBeGreaterThanOrEqual(1);
        expect(saveMessages[saveMessages.length - 1].documentId).toBe('doc-id-A');
        expect(saveMessages[saveMessages.length - 1].generation).toBe('gen-source-1');

        // After switching documents (new generation), binding the old document onto the old generation is rejected.
        window.setFeedbackGeneration('gen-source-2', { sameDocument: false });
        window.renderSource('# Second Document\n', 'light', undefined, {
            context: 'app',
            documentGeneration: 'gen-source-2',
        });
        expect(window.bindReadingDocumentIdentity('doc-id-A', 'gen-source-1')).toBe(false);
    });
});
