const renderMathSourcesMock = jest.fn();
let actualRenderMathSources: typeof import('../src/math-engine').renderMathSources;

jest.mock('../src/math-engine', () => {
    const actual = jest.requireActual('../src/math-engine');
    actualRenderMathSources = actual.renderMathSources;
    return {
        __esModule: true,
        ...actual,
        renderMathSources: (...args: Parameters<typeof actual.renderMathSources>) => renderMathSourcesMock(...args),
    };
});

import '../src/index';
import { TextDecoder, TextEncoder } from 'util';
import { constrainSVGImage } from '../src/svg-image-layout';
import { detectUnresolvedPrefixContext } from '../src/follow-file';
import { selectedContent } from '../src/selection-content';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { setReadingZoom } from '../src/reading-zoom';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { prepareMathPrint } from '../src/math-print';
import { rememberMathSource } from '../src/math-source-store';
import { rememberDiagramSource } from '../src/diagram-source-store';
import { installSelectionCopy } from '../src/selection-copy';
import { HelpOverlay } from '../src/help-overlay';
import { resolveImageSource, splitLocalImageSuffix, preservedSVGFragment } from '../src/image-source';

Object.assign(globalThis, { TextDecoder, TextEncoder });

if (typeof Range !== 'undefined' && typeof Range.prototype.getClientRects !== 'function') {
    Range.prototype.getClientRects = (() => [
        { top: 10, left: 10, right: 80, bottom: 26, width: 70, height: 16, x: 10, y: 10, toJSON: () => ({}) },
    ]) as unknown as typeof Range.prototype.getClientRects;
}
if (typeof window !== 'undefined') {
    window.scrollTo = jest.fn();
    window.scrollBy = jest.fn();
}
if (typeof Element !== 'undefined' && typeof Element.prototype.scrollIntoView !== 'function') {
    Element.prototype.scrollIntoView = jest.fn();
}

function selectTextNode(node: Text): Range {
    const range = document.createRange();
    range.setStart(node, 0);
    range.setEnd(node, node.data.length);
    const sel = window.getSelection()!;
    sel.removeAllRanges();
    sel.addRange(range);
    return range;
}

describe('Round 26 Codex audit regressions (W26-01..W26-13)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        resetReadingGeometryProbeForTesting();
        setReadingZoom(1, undefined, { silent: true, skipScrollAnchor: true });
        document.documentElement.lang = 'en';
        renderMathSourcesMock.mockReset();
        renderMathSourcesMock.mockImplementation((...args: Parameters<typeof actualRenderMathSources>) => actualRenderMathSources(...args));

        document.head.innerHTML = '';
        document.body.innerHTML = `
            <div id="toc-container"></div>
            <div id="search-container"></div>
            <div id="collapse-btn-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
            <div id="loading-status"></div>
        `;
        document.documentElement.removeAttribute('data-theme');
        document.documentElement.style.removeProperty('--zoom-scale');
        window.getSelection()?.removeAllRanges();
        delete (window as unknown as { webkit?: unknown }).webkit;
        (window as unknown as { __fluxContext?: string }).__fluxContext = 'app';
        window.setQuickLookFollow(false);
        (window.scrollTo as jest.Mock).mockClear();
        (window.scrollBy as jest.Mock).mockClear();
    });

    test('W26-01: SVG data URI without SVG namespace does not crash constrainSVGImage or abort preview render', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const noNsSvg = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg viewBox="0 0 40 20"><rect width="40" height="20"/></svg>');
        const withNsSvg = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 20"><rect width="40" height="20"/></svg>');

        const imgNoNs = document.createElement('img');
        expect(() => constrainSVGImage(imgNoNs, noNsSvg)).not.toThrow();
        expect(constrainSVGImage(imgNoNs, noNsSvg)).toBe(noNsSvg);

        const imgWithNs = document.createElement('img');
        expect(() => constrainSVGImage(imgWithNs, withNsSvg)).not.toThrow();

        for (const [label, uri] of [['without-ns', noNsSvg], ['with-ns', withNsSvg]] as const) {
            await window.renderMarkdown(`# Heading ${label}\n\n![plot](plot.svg)\n\nSurrounding paragraph.`, {
                context: 'app',
                documentId: `w26-01-${label}`,
                imageData: { 'plot.svg': uri },
            });
            expect(window.lastRenderStatus().status).toBe('completed');
            expect(preview.querySelector('h1')?.textContent).toContain(`Heading ${label}`);
            expect(preview.textContent).toContain('Surrounding paragraph.');
        }
    });

    test('W26-02: cancelling a selection-deferred replacement while progressive render A is mid-slice lets A finish cleanly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // Warm Quick Look context so same-document protectSelection is active.
        await window.renderMarkdown('Warm', {
            context: 'quicklook',
            documentId: 'w26-02-doc',
            documentGeneration: 'gen-0',
        });

        // Hold setTimeout(fn, 0) tasks so progressive render A pauses after slice 0 publishes.
        const origSetTimeout = window.setTimeout.bind(window);
        const heldTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const longPara = 'A'.repeat(25_000);
        const renderA = window.renderMarkdown(`${longPara}\n\nFINAL_PARAGRAPH_MARKER`, {
            context: 'quicklook',
            documentId: 'w26-02-doc',
            documentGeneration: 'gen-A',
            progressive: true,
        });
        // Flush microtasks so renderA passes its async selection check and publishes slice 0,
        // pausing at its held setTimeout(0) continuation before slice 1!
        for (let i = 0; i < 10; i++) await Promise.resolve();
        expect(preview.textContent).toContain('AAAA');
        expect(preview.textContent).not.toContain('FINAL_PARAGRAPH_MARKER');
        expect(window.lastRenderStatus().status).toBe('pending');

        // Select text in paragraph 1, start replacement B, then cancel B while A is still paused.
        const firstText = preview.querySelector('p')!.firstChild as Text;
        selectTextNode(firstText);
        const renderB = window.renderMarkdown('Replacement B text', {
            context: 'quicklook',
            documentId: 'w26-02-doc',
            documentGeneration: 'gen-B',
        });
        expect(window.cancelPendingRender('gen-B')).toEqual({ cancelled: true, committed: false });
        await renderB;

        // Release all held continuation tasks of A and verify A completes with the final paragraph!
        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            const next = heldTasks.shift()!;
            next();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await renderA;
        window.getSelection()?.removeAllRanges();

        expect(preview.textContent).toContain('FINAL_PARAGRAPH_MARKER');
        expect(window.lastRenderStatus().status).toBe('completed');
        await expect(window.waitForRenderComplete()).resolves.toBeUndefined();
        expect(window.navigateDocumentPosition({ line: 3 })).toBe(true);
    });

    test('W26-03 & W27-11: tail-first Follow token batching publishes tail first and registers truncated YAML frontmatter for HTML export and beforeprint', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // Warm the SAME documentId with Follow enabled so the long render preserves the active
        // Follow controller and genuinely executes tail-first token batching!
        const docOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'w26-03-long',
            documentGeneration: 'gen-long',
            progressive: true,
        };
        await window.renderMarkdown('Seed', docOpts);
        window.setQuickLookFollow(true);

        const longYamlVal = 'y'.repeat(270_000);
        const yamlDoc = [
            '---',
            `blob: "${longYamlVal}"`,
            'last: END_MARKER_W26_03',
            '---',
            '',
            ...Array.from({ length: 420 }, (_, i) => `Paragraph ${i} ${'p'.repeat(1000)}`),
        ].join('\n\n');

        const origSetTimeout = window.setTimeout.bind(window);
        const heldTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        const renderPromise = window.renderMarkdown(yamlDoc, docOpts);
        for (let i = 0; i < 12; i++) await Promise.resolve();
        // Assert tail-first publication actually occurred: the last paragraph is mounted BEFORE
        // the truncated YAML frontmatter batch!
        expect(preview.textContent).toContain('Paragraph 419');
        expect(preview.querySelector('pre[data-frontmatter-truncated="true"]')).toBeNull();

        timeoutSpy.mockRestore();
        while (heldTasks.length > 0) {
            const next = heldTasks.shift()!;
            next();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await renderPromise;

        expect(window.lastRenderStatus().status).toBe('completed');
        expect(window.lastRenderStatus().frontMatterTruncated).toBe(true);
        const pre = preview.querySelector('pre[data-frontmatter-truncated="true"]');
        expect(pre).not.toBeNull();
        expect(pre!.textContent).toContain('…');
        expect(pre!.textContent).not.toContain('END_MARKER_W26_03');

        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');

        const htmlPkg = await window.exportHTMLPackage();
        expect(htmlPkg.status).toBe('ok');
        expect(htmlPkg.html).toContain('END_MARKER_W26_03');

        const rawHtml = await window.exportHTML();
        expect(rawHtml).toContain('END_MARKER_W26_03');

        // beforeprint expands full YAML, afterprint restores the truncated preview!
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.textContent).toContain('END_MARKER_W26_03');
        window.dispatchEvent(new Event('afterprint'));
        const restoredPre = preview.querySelector('pre[data-frontmatter-truncated="true"]');
        expect(restoredPre).not.toBeNull();
        expect(restoredPre!.textContent).not.toContain('END_MARKER_W26_03');
    });

    test('W26-04: example fence inside an HTML comment does not hide an unfinished Follow display equation', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseline = '<!--\n~~~\n-->\n\n$$\nx\n\n+y\n';
        const suffix = '$$\n';

        // Direct scanner check (without tokens) also skips multiline HTML comment!
        expect(detectUnresolvedPrefixContext(baseline, 7)).toBe(true);

        // Stable Follow setup: warm -> enable Follow -> render baseline -> append suffix!
        const opts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'w26-04-doc',
            documentGeneration: 'w26-04-gen',
        };
        await window.renderMarkdown('Seed\n', opts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseline, opts);

        const appendRes = await window.renderMarkdown(suffix, {
            ...opts,
            followAppendBase: baseline.length,
            followAutomaticUpdate: true,
        });
        // Rejecting reuse returns needsFullRender or re-renders full; in either case final render has 1 formula!
        if (appendRes && typeof appendRes === 'object' && 'needsFullRender' in appendRes && appendRes.needsFullRender) {
            await window.renderMarkdown(baseline + suffix, opts);
        }
        const followMathCount = preview.querySelectorAll('.flux-math-source, mjx-container').length;
        expect(followMathCount).toBeGreaterThanOrEqual(1);

        // Positive control: ordinary prose after HTML comment containing `~~~` DOES retain prefix node on Follow append!
        const proseBase = '<!--\n~~~\n-->\n\nRetained intro.\n\nTail start\n';
        const proseSuffix = 'and more.\n';
        const proseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'w26-04-prose',
            documentGeneration: 'w26-04-prose-gen',
        };
        await window.renderMarkdown('Seed prose\n', proseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(proseBase, proseOpts);
        const retainedPara = preview.querySelector('p')!;
        const proseAppend = await window.renderMarkdown(proseSuffix, {
            ...proseOpts,
            followAppendBase: proseBase.length,
            followAutomaticUpdate: true,
        });
        expect(proseAppend).toBeUndefined();
        expect(preview.querySelector('p')).toBe(retainedPara);
    });

    test('W26-05: progressive navigation refuses fuzzy anchor and relocated-footnote fallbacks until remaining slices mount', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origSetTimeout = window.setTimeout.bind(window);
        const heldTasks: Array<() => void> = [];
        const holdZeroTimers = () => jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 88888 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);

        // 1. Anchor variant: `# A_B` in slice 0, `# A-B` in slice 1.
        const spy1 = holdZeroTimers();
        const longPara = 'X'.repeat(25_000);
        const anchorRender = window.renderMarkdown(`# A_B\n\n${longPara}\n\n# A-B`, {
            context: 'app',
            documentId: 'w26-05-anchor',
            progressive: true,
        });
        const headingUnderscore = preview.querySelector<HTMLElement>('#a_b')!;
        const scrollUnderscore = jest.fn();
        headingUnderscore.scrollIntoView = scrollUnderscore;
        expect(window.navigateDocumentPosition({ anchor: 'a-b' })).toBe(false);
        expect(scrollUnderscore).not.toHaveBeenCalled();

        spy1.mockRestore();
        while (heldTasks.length) {
            heldTasks.shift()!();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await anchorRender;
        const headingHyphen = preview.querySelector<HTMLElement>('#a-b')!;
        const scrollHyphen = jest.fn();
        headingHyphen.scrollIntoView = scrollHyphen;
        expect(window.navigateDocumentPosition({ anchor: 'a-b' })).toBe(true);
        expect(scrollHyphen).toHaveBeenCalledTimes(1);
        expect(scrollUnderscore).not.toHaveBeenCalled();

        // 2. Relocated footnote variant: `[^n]: Note` on line 1, blank line 2, long paragraph on line 3.
        const spy2 = holdZeroTimers();
        const fnRender = window.renderMarkdown(`[^n]: Note\n\nRef[^n] ${'Y'.repeat(25_000)}`, {
            context: 'app',
            documentId: 'w26-05-fn',
            progressive: true,
        });
        const paraLine3 = preview.querySelector<HTMLElement>('p')!;
        const scrollPara3 = jest.fn();
        paraLine3.scrollIntoView = scrollPara3;
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(false);
        expect(scrollPara3).not.toHaveBeenCalled();

        spy2.mockRestore();
        while (heldTasks.length) {
            heldTasks.shift()!();
            await new Promise(resolve => origSetTimeout(resolve, 0));
        }
        await fnRender;
        const fnItem = preview.querySelector<HTMLElement>('section.footnotes li.footnote-item')!;
        const fnInnerP = fnItem.querySelector<HTMLElement>('p');
        const scrollFn = jest.fn();
        fnItem.scrollIntoView = scrollFn;
        if (fnInnerP) fnInnerP.scrollIntoView = scrollFn;
        expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
        expect(scrollFn).toHaveBeenCalledTimes(1);
        expect(scrollPara3).not.toHaveBeenCalled();
    });

    test('W26-06: Copy as Markdown preserves reference-link destinations inside inline footnotes', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('A^[See [docs][d]].\n\n[d]: guide.md\n', {
            context: 'quicklook',
            documentId: 'w26-06',
        });
        const range = document.createRange();
        range.selectNodeContents(preview);
        const copiedMd = selectedContent(preview, range, 'markdown');
        expect(copiedMd).not.toBeNull();
        expect(copiedMd!).toContain('guide.md');

        // Round-trip copied Markdown through a fresh render and verify the link survives inside 1 inline footnote!
        await window.renderMarkdown(copiedMd!, {
            context: 'quicklook',
            documentId: 'w26-06-roundtrip',
        });
        const fnItems = preview.querySelectorAll('section.footnotes li.footnote-item');
        expect(fnItems.length).toBe(1);
        const link = fnItems[0].querySelector('a[href="guide.md"]');
        expect(link).not.toBeNull();
        expect(link!.textContent).toBe('docs');
    });

    test('W26-07: same-file refresh preserves pre-commit scrolling while still restoring untouched control runs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const docText = '# Top\n\nFirst block.\n\n$$x + y$$\n\nBottom block.\n';
        let currentScrollY = 0;
        Object.defineProperty(window, 'scrollY', { configurable: true, get: () => currentScrollY });
        (window.scrollBy as jest.Mock).mockImplementation((arg1: number | ScrollToOptions, arg2?: number) => {
            if (typeof arg1 === 'object' && arg1 !== null) {
                currentScrollY += Number(arg1.top || 0);
            } else {
                currentScrollY += Number(arg2 || 0);
            }
        });
        (window.scrollTo as jest.Mock).mockImplementation((arg1: number | ScrollToOptions, arg2?: number) => {
            if (typeof arg1 === 'object' && arg1 !== null) {
                currentScrollY = Number(arg1.top || 0);
            } else {
                currentScrollY = Number(arg2 || 0);
            }
        });

        await window.renderMarkdown(docText, { context: 'app', documentId: 'w26-07' });

        // Give blocks distinct scroll-dependent rects so captureReadingState/restoreReadingState reflect currentScrollY.
        const attachScrollRects = () => {
            const children = Array.from(preview.children);
            children.forEach((el, idx) => {
                el.getBoundingClientRect = () => ({
                    top: idx * 400 - currentScrollY,
                    bottom: (idx + 1) * 400 - currentScrollY,
                    left: 0, right: 600, width: 600, height: 400, x: 0, y: idx * 400 - currentScrollY,
                    toJSON: () => ({}),
                });
            });
        };
        attachScrollRects();

        // 1. Hold MathJax during same-file refresh, scroll 900px BEFORE DOM commits!
        let releaseMath!: () => void;
        renderMathSourcesMock.mockImplementationOnce(async (...args: Parameters<typeof actualRenderMathSources>) => {
            await new Promise<void>(resolve => { releaseMath = resolve; });
            return actualRenderMathSources(...args);
        });
        const refresh1 = window.renderMarkdown(docText, { context: 'app', documentId: 'w26-07' });
        await new Promise(resolve => setTimeout(resolve, 10));
        window.scrollReadingSurface(0, 900);
        window.dispatchEvent(new Event('scroll'));
        expect(currentScrollY).toBe(900);

        releaseMath();
        await refresh1;
        attachScrollRects();
        // Scroll position must stay near 900 (NOT snapped back to 0)!
        expect(currentScrollY).toBeGreaterThanOrEqual(800);

        // 2. Control run: no scroll during refresh -> preserves original reading position cleanly.
        currentScrollY = 400;
        let releaseMath2!: () => void;
        renderMathSourcesMock.mockImplementationOnce(async (...args: Parameters<typeof actualRenderMathSources>) => {
            await new Promise<void>(resolve => { releaseMath2 = resolve; });
            return actualRenderMathSources(...args);
        });
        const refresh2 = window.renderMarkdown(docText, { context: 'app', documentId: 'w26-07' });
        await new Promise(resolve => setTimeout(resolve, 10));
        releaseMath2();
        await refresh2;
        expect(currentScrollY).toBeGreaterThanOrEqual(350);
    });

    test('W26-08: same-view reading restoration prefers matching heading fingerprint over reassigned heading ID', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('# Intro\n\n# Data Import\n\nBody.\n', {
            context: 'app',
            documentId: 'w26-08',
        });
        const origHeading = preview.querySelector<HTMLElement>('#data-import')!;
        origHeading.getBoundingClientRect = () => ({
            top: 24, bottom: 56, left: 0, right: 600, width: 600, height: 32, x: 0, y: 24, toJSON: () => ({}),
        });
        const origEfp = document.elementFromPoint;
        document.elementFromPoint = (() => origHeading) as unknown as typeof document.elementFromPoint;
        const saved = captureReadingState();
        document.elementFromPoint = origEfp;
        expect(saved.id).toBe('data-import');

        // Re-render with `# Data-Import` inserted above `# Data Import`!
        await window.renderMarkdown('# Intro\n\n# Data-Import\n\nExtra 1.\n\nExtra 2.\n\n# Data Import\n\nBody.\n', {
            context: 'app',
            documentId: 'w26-08',
        });
        const newInserted = preview.querySelector<HTMLElement>('#data-import')!;
        const shiftedOrig = preview.querySelector<HTMLElement>('#data-import-1')!;
        expect(newInserted.textContent).toBe('Data-Import');
        expect(shiftedOrig.textContent).toBe('Data Import');
        newInserted.getBoundingClientRect = () => ({
            top: 100, bottom: 132, left: 0, right: 600, width: 600, height: 32, x: 0, y: 100, toJSON: () => ({}),
        });
        shiftedOrig.getBoundingClientRect = () => ({
            top: 724, bottom: 756, left: 0, right: 600, width: 600, height: 32, x: 0, y: 724, toJSON: () => ({}),
        });

        (window.scrollBy as jest.Mock).mockClear();
        restoreReadingState(saved);
        // Delta must be 724 - 24 = 700 (targeting shifted `# Data Import`), NOT 100 - 24 = 76!
        expect(window.scrollBy).toHaveBeenCalledWith(expect.objectContaining({ top: 700 }));

        // Control: genuine rename (`# Data Import` -> `# Data Import v2`) with no matching fingerprint still uses `#data-import`.
        await window.renderMarkdown('# Intro\n\n# Data Import v2\n\nBody.\n', {
            context: 'app',
            documentId: 'w26-08',
        });
        const renamed = preview.querySelector<HTMLElement>('h1:nth-of-type(2)')!;
        renamed.id = 'data-import';
        renamed.getBoundingClientRect = () => ({
            top: 224, bottom: 256, left: 0, right: 600, width: 600, height: 32, x: 0, y: 224, toJSON: () => ({}),
        });
        (window.scrollBy as jest.Mock).mockClear();
        restoreReadingState(saved);
        expect(window.scrollBy).toHaveBeenCalledWith(expect.objectContaining({ top: 200 }));
    });

    test('W26-09: narrow print containers scale display equations and transpiled Typst blocks and add readable source fallback', () => {
        const root = document.createElement('div');
        document.body.appendChild(root);

        for (const [kind, cls] of [
            ['display-math', 'flux-math-source'],
            ['typst-transpiled', 'typst-math-block typst-transpiled'],
        ] as const) {
            root.innerHTML = `<blockquote><div class="${cls}"><mjx-container><svg width="900px"></svg></mjx-container></div></blockquote>`;
            const bq = root.querySelector('blockquote')!;
            Object.defineProperty(bq, 'clientWidth', { configurable: true, value: 240 });
            const node = root.querySelector<HTMLElement>('blockquote > div')!;
            const svg = node.querySelector<SVGSVGElement>('svg')!;
            svg.getBoundingClientRect = () => ({
                width: 900, height: 40, top: 0, left: 0, right: 900, bottom: 40, x: 0, y: 0, toJSON: () => ({}),
            });
            if (kind === 'display-math') {
                rememberMathSource(node, '$$a + b + c$$');
            } else {
                rememberDiagramSource(node, 'typst-math', '$a + b + c$');
            }

            const undo = prepareMathPrint(root, 600);
            expect(svg.style.width).toBe('240px');
            expect(Number(node.getAttribute('data-math-print-scale'))).toBeCloseTo(240 / 900, 3);
            expect(node.getAttribute('data-math-print-overflow')).toBe('true');
            const fallback = node.querySelector('.math-print-overflow-source');
            expect(fallback).not.toBeNull();

            undo();
            expect(node.querySelector('.math-print-overflow-source')).toBeNull();
            expect(node.getAttribute('data-math-print-scale')).toBeNull();
            expect(node.getAttribute('data-math-print-overflow')).toBeNull();
        }
    });

    test('W26-10: indented single-root HTML blocks (0..3 spaces) keep source-line mapping while 4 spaces stays code', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const spaces of [0, 1, 2, 3]) {
            const pad = ' '.repeat(spaces);
            await window.renderMarkdown(`${pad}<div>Target</div>\n\n# Next`, {
                context: 'app',
                documentId: `w26-10-${spaces}`,
            });
            const div = preview.querySelector<HTMLElement>('div')!;
            expect(div.getAttribute('data-source-line')).toBe('1');
            expect(div.getAttribute('data-source-line-end')).toBe('1');
            const scrollDiv = jest.fn();
            const heading = preview.querySelector<HTMLElement>('#next')!;
            const scrollHeading = jest.fn();
            div.scrollIntoView = scrollDiv;
            heading.scrollIntoView = scrollHeading;
            expect(window.navigateDocumentPosition({ line: 1 })).toBe(true);
            expect(scrollDiv).toHaveBeenCalledTimes(1);
            expect(scrollHeading).not.toHaveBeenCalled();
        }

        // 4 leading spaces retains indented code block behavior.
        await window.renderMarkdown('    <div>Code</div>\n\n# Next', {
            context: 'app',
            documentId: 'w26-10-4',
        });
        expect(preview.querySelector('pre code')?.textContent).toContain('<div>Code</div>');
    });

    test('W26-11: Follow incremental RTL detection preserves Arabic prose inside author diagram-named divs', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const cls of ['mermaid', 'vega-diagram', 'graphviz-diagram', 'typst-math-block']) {
            const base = `<div class="${cls}">مرحبا بالعالم العربي الجميل</div>\n\nA\n\n`;
            const suffix = 'B\n';
            const opts = {
                context: 'quicklook' as const,
                followFile: true,
                documentId: `w26-11-${cls}`,
                documentGeneration: `w26-11-gen-${cls}`,
            };
            await window.renderMarkdown('Seed\n', opts);
            window.setQuickLookFollow(true);
            await window.renderMarkdown(base, opts);
            expect(preview.getAttribute('dir')).toBe('rtl');
            const retainedDiv = preview.querySelector(`div.${cls}`)!;

            const appendRes = await window.renderMarkdown(suffix, {
                ...opts,
                followAppendBase: base.length,
                followAutomaticUpdate: true,
            });
            expect(appendRes).toBeUndefined();
            expect(preview.querySelector(`div.${cls}`)).toBe(retainedDiv);
            expect(preview.getAttribute('dir')).toBe('rtl');
        }
    });

    test('W26-12: Option+C focuses copy toolbar when Option transforms event.key to ç while code is KeyC', async () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = '<p>Selectable prose</p>';
        const dispose = installSelectionCopy(preview, 'gen-w26-12', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: false,
        });
        try {
            const textNode = preview.querySelector('p')!.firstChild as Text;
            selectTextNode(textNode);
            document.dispatchEvent(new Event('selectionchange'));
            await new Promise(resolve => requestAnimationFrame(() => resolve(undefined)));

            // Command+Option+C must NOT be intercepted.
            const cmdAltEvt = new KeyboardEvent('keydown', { key: 'ç', code: 'KeyC', altKey: true, metaKey: true, cancelable: true });
            document.dispatchEvent(cmdAltEvt);
            expect(cmdAltEvt.defaultPrevented).toBe(false);

            // Option+C with macOS transformed character `ç` and `code: 'KeyC'` MUST focus toolbar!
            const optCEvt = new KeyboardEvent('keydown', { key: 'ç', code: 'KeyC', altKey: true, cancelable: true });
            document.dispatchEvent(optCEvt);
            expect(optCEvt.defaultPrevented).toBe(true);
            const tools = preview.querySelector<HTMLElement>('.selection-copy-tools')!;
            expect(tools.hidden).toBe(false);
            expect(tools.contains(document.activeElement)).toBe(true);
        } finally {
            dispose();
        }
    });

    test('W26-13: Quick Look Help does not mark supported zoom/view/find shortcuts as app-only across all 6 languages', () => {
        (window as unknown as { __fluxContext?: string }).__fluxContext = 'quicklook';
        for (const lang of ['en', 'zh', 'de', 'fr', 'es', 'ar'] as const) {
            document.getElementById('help-overlay')?.remove();
            document.documentElement.lang = lang;
            const help = new HelpOverlay();
            try {
                const overlay = document.getElementById('help-overlay')!;
                const items = Array.from(overlay.querySelectorAll<HTMLLIElement>('.help-item'));
                const findItem = (keysText: string) => items.find(li =>
                    Array.from(li.querySelectorAll('kbd')).map(k => k.textContent).join('+') === keysText
                );
                // Native Quick Look-supported shortcuts must NOT carry App badge or dimmed styling!
                for (const combo of ['⌘+F', '⌘++', '⌘+-', '⌘+0', '⌘+⇧+M']) {
                    const row = findItem(combo);
                    expect(row).toBeDefined();
                    expect(row!.classList.contains('help-item-dimmed')).toBe(false);
                    expect(row!.querySelector('.help-badge-app')).toBeNull();
                }
                // Genuinely app-only export/settings rows MUST keep the App badge!
                for (const combo of ['⌘+⇧+E', '⌘+⇧+P', '⌘+,', '⌘+U']) {
                    const row = findItem(combo);
                    expect(row).toBeDefined();
                    expect(row!.classList.contains('help-item-dimmed')).toBe(true);
                    expect(row!.querySelector('.help-badge-app')).not.toBeNull();
                }
            } finally {
                help.dispose();
            }
        }
    });

    test('Q26-16: percent-encoded SVG extensions preserve named view fragments while keeping %23 in filenames', () => {
        const svgMarkup = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><view id="detail" viewBox="10 10 20 20"/></svg>';
        const dataUrl = `data:image/svg+xml;base64,${Buffer.from(svgMarkup, 'utf8').toString('base64')}`;

        const cases = ['map.svg#detail', 'map%2Esvg#detail', 'map.%73vg#detail'];
        for (const raw of cases) {
            const split = splitLocalImageSuffix(raw);
            expect(split.suffix).toBe('#detail');
            expect(preservedSVGFragment(split.path, split.suffix)).toBe('#detail');

            // Simulate MarkdownImageDataCollector's asset + raw/stripped alias payload!
            const resolved = resolveImageSource(raw, {
                context: 'quicklook',
                imageAssets: { a0: dataUrl },
                imageAliases: {
                    [raw]: 'a0',
                    [split.path]: 'a0',
                },
            });
            expect(resolved).toBe(`${dataUrl}#detail`);

            // Also verify local-md:// fallback preserves `#detail`.
            const resolvedLocal = resolveImageSource(raw, {
                context: 'app',
                baseUrl: '/tmp/docs',
            });
            expect(resolvedLocal.endsWith('#detail')).toBe(true);
        }

        // Percent-encoded `%23` inside a filename must remain part of the path, never split as a fragment.
        const encodedHash = splitLocalImageSuffix('chart%231%2Esvg#detail');
        expect(encodedHash).toEqual({ path: 'chart%231%2Esvg', suffix: '#detail' });
        expect(preservedSVGFragment(encodedHash.path, encodedHash.suffix)).toBe('#detail');

        const encodedHashNoFrag = splitLocalImageSuffix('chart%231.png');
        expect(encodedHashNoFrag).toEqual({ path: 'chart%231.png', suffix: '' });

        // Non-SVG percent-encoded extension splits suffix but does NOT emit an SVG fragment.
        const pngEncoded = splitLocalImageSuffix('photo%2Epng#top');
        expect(pngEncoded).toEqual({ path: 'photo%2Epng', suffix: '#top' });
        expect(preservedSVGFragment(pngEncoded.path, pngEncoded.suffix)).toBe('');

        // GitHub theme fragments on percent-encoded SVG still strip cleanly without appending fragment.
        const ghDark = splitLocalImageSuffix('logo%2Esvg#gh-dark-mode-only');
        expect(ghDark).toEqual({ path: 'logo%2Esvg', suffix: '#gh-dark-mode-only' });
        expect(preservedSVGFragment(ghDark.path, ghDark.suffix)).toBe('');
    });
});
