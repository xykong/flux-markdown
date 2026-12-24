/**
 * Isolated regression tests for Round 27 Codex Astra Max 6.3 blind audit (Web Renderer W27-01..W27-10).
 * (W27-11 is verified in codex-r25-regressions.test.ts and codex-r26-regressions.test.ts;
 *  W27-12 is verified in bundle-artifact.postbuild.test.ts and typst-native.test.ts.)
 */
import MarkdownIt from 'markdown-it';
import footnotePlugin from 'markdown-it-footnote';
import { TextDecoder, TextEncoder } from 'util';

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
import { detectUnresolvedPrefixContext } from '../src/follow-file';
import { installMathSyntax, type MathSource } from '../src/math-syntax';
import { canExportDiagramHost, diagramSVG, diagramActionResult, requestDiagramAction } from '../src/diagram-actions';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { setReadingZoom } from '../src/reading-zoom';
import { constrainSVGImage, parseSVGLengthPx } from '../src/svg-image-layout';
import { SearchEngine } from '../src/search';
import * as fs from 'fs';
import * as path from 'path';

describe('Round 27 Codex audit regressions (W27-01..W27-10)', () => {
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
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
    });

    test('W27-01: Follow prefix scan respects escaped \\$$ closer and forces full render when closing $$ arrives', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseline = '$$x=\\$$\n\n+y\n';
        const suffix = '$$\n';
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w27-01',
            documentGeneration: 'gen-w27-01',
        };
        // Control: `$$x=\$$$\n` genuinely closes on the last two unescaped dollars!
        expect(detectUnresolvedPrefixContext('$$x=\\$$$\n\nBody\n', 2)).toBe(false);
        expect(detectUnresolvedPrefixContext(baseline, 2)).toBe(true);

        await window.renderMarkdown('Seed', baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseline, baseOpts);

        const appendRes = await window.renderMarkdown(suffix, {
            ...baseOpts,
            followAppendBase: baseline.length,
            followAutomaticUpdate: true,
        });
        expect(appendRes).toEqual({ needsFullRender: true });

        // Independent full parse vs full re-render must agree on one display equation spanning lines 1-4!
        const md = new MarkdownIt({ html: true });
        const expectedSources: MathSource[] = installMathSyntax(md);
        md.render(baseline + suffix);
        expect(expectedSources).toHaveLength(1);
        expect(expectedSources[0].firstLine).toBe(1);
        expect(expectedSources[0].lastLine).toBe(4);

        await window.renderMarkdown(baseline + suffix, baseOpts);
        expect(preview.querySelectorAll('.flux-math')).toHaveLength(1);
    });

    test('W27-02: cancelling a Quick Look refresh preserves connected pending diagram actions and receipts for generation A', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const posted: Array<{ id: string; generation: string; action: string }> = [];
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                diagramAction: {
                    postMessage: (msg: { id: string; generation: string; action: string }) => {
                        posted.push({ id: msg.id, generation: msg.generation, action: msg.action });
                    },
                },
            },
        };

        await window.renderMarkdown('```mermaid\ngraph LR\nA-->B\n```\n', {
            context: 'quicklook',
            documentId: 'doc-w27-02',
            documentGeneration: 'gen-A',
        });
        const hostA = preview.querySelector('.mermaid')!;
        expect(hostA).not.toBeNull();

        requestDiagramAction(hostA, 'copy');
        expect(posted).toHaveLength(1);
        const reqIdA = posted[0].id;
        expect(posted[0].generation).toBe('gen-A');

        // Start refresh B with delayed math rendering, then cancel B before it commits!
        let releaseMathB!: () => void;
        const mathHeld = new Promise<void>(resolve => { releaseMathB = resolve; });
        renderMathSourcesMock.mockImplementationOnce(async (...args) => {
            await mathHeld;
            return actualMathEngine.renderMathSources(...args);
        });

        const renderB = window.renderMarkdown('Changed B\n\n$$\nx^2\n$$\n', {
            context: 'quicklook',
            documentId: 'doc-w27-02',
            documentGeneration: 'gen-B',
        });
        for (let i = 0; i < 6; i++) await Promise.resolve();
        expect(window.cancelPendingRender('gen-B')).toEqual({ cancelled: true, committed: false });
        releaseMathB();
        await renderB;

        // Clicking Copy PNG again while A's request is still pending MUST NOT post a duplicate!
        requestDiagramAction(hostA, 'copy');
        expect(posted).toHaveLength(1);

        // Delivering A's `copied` receipt MUST still succeed and re-enable subsequent clicks!
        diagramActionResult(reqIdA, 'gen-A', 'copied');
        requestDiagramAction(hostA, 'copy');
        expect(posted).toHaveLength(2);
        const reqIdA2 = posted[1].id;

        // Now let a real publication C commit; late receipt from A MUST be ignored!
        await window.renderMarkdown('# Published C\n', {
            context: 'quicklook',
            documentId: 'doc-w27-02',
            documentGeneration: 'gen-C',
        });
        expect(() => diagramActionResult(reqIdA2, 'gen-A', 'copied')).not.toThrow();
        expect(preview.textContent).toContain('Published C');
    });

    test('W27-03: progressive navigation defers provisional/superseded matches and replays link clicks onto the exact heading', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const origSetTimeout = window.setTimeout.bind(window);

        const runProgressiveCase = async (doc: string, href: string, targetHeadingText: string, anchorId: string) => {
            const heldTasks: Array<() => void> = [];
            const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
                if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                    heldTasks.push(() => fn(...args));
                    return 99999 as unknown as number;
                }
                return origSetTimeout(fn, delay, ...args);
            }) as unknown as typeof window.setTimeout);

            const scrolledTargets: string[] = [];
            const origScrollIntoView = Element.prototype.scrollIntoView;
            Element.prototype.scrollIntoView = function (this: Element) {
                scrolledTargets.push(this.textContent || this.id);
            };
            try {
                const renderPromise = window.renderMarkdown(doc, {
                    context: 'app',
                    documentId: `doc-w27-03-${anchorId}`,
                    progressive: true,
                });
                for (let i = 0; i < 8; i++) await Promise.resolve();

                // Native position navigation MUST return false while the exact heading is unmounted!
                expect(window.navigateDocumentPosition({ anchor: anchorId })).toBe(false);
                expect(scrolledTargets).toEqual([]);

                // Activating the in-page anchor link MUST NOT jump to the provisional heading!
                const link = preview.querySelector<HTMLAnchorElement>(`a[href="${href}"]`)!;
                expect(link).not.toBeNull();
                link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
                expect(scrolledTargets).toEqual([]);

                // Release remaining progressive batches -> single jump to the exact intended heading!
                timeoutSpy.mockRestore();
                while (heldTasks.length > 0) {
                    const next = heldTasks.shift()!;
                    next();
                    await new Promise(resolve => origSetTimeout(resolve, 0));
                }
                await renderPromise;
                expect(scrolledTargets).toEqual([targetHeadingText]);
                expect(window.navigateDocumentPosition({ anchor: anchorId })).toBe(true);
            } finally {
                timeoutSpy.mockRestore();
                Element.prototype.scrollIntoView = origScrollIntoView;
            }
        };

        // Case 1: `# A_B` mounted vs `# A-B` unmounted with `[Go](#a-b)`
        await runProgressiveCase(
            `# A_B\n\n[Go](#a-b)\n\n${'x'.repeat(25_000)}\n\n# A-B\n`,
            '#a-b',
            'A-B',
            'a-b'
        );

        // Case 2: `# Title` (`id="heading-title"`, `data-heading-slug="title"`) vs unmounted `# Heading Title` (`data-heading-slug="heading-title"`)
        await runProgressiveCase(
            `# Title\n\n[Go](#heading-title)\n\n${'x'.repeat(25_000)}\n\n# Heading Title\n`,
            '#heading-title',
            'Heading Title',
            'heading-title'
        );

        // Case 3: Document supersession before slice 1 mounts cancels pending click!
        const heldTasks: Array<() => void> = [];
        const timeoutSpy = jest.spyOn(window, 'setTimeout').mockImplementation(((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
            if (typeof fn === 'function' && (delay === 0 || delay === undefined)) {
                heldTasks.push(() => fn(...args));
                return 99999 as unknown as number;
            }
            return origSetTimeout(fn, delay, ...args);
        }) as unknown as typeof window.setTimeout);
        const scrolledTargets: string[] = [];
        const origScrollIntoView = Element.prototype.scrollIntoView;
        Element.prototype.scrollIntoView = function (this: Element) {
            scrolledTargets.push(this.textContent || this.id);
        };
        try {
            const p1 = window.renderMarkdown(`# A_B\n\n[Go](#a-b)\n\n${'x'.repeat(25_000)}\n\n# A-B\n`, {
                context: 'app',
                documentId: 'doc-w27-03-old',
                progressive: true,
            });
            for (let i = 0; i < 8; i++) await Promise.resolve();
            preview.querySelector<HTMLAnchorElement>('a[href="#a-b"]')!.dispatchEvent(
                new MouseEvent('click', { bubbles: true, cancelable: true })
            );
            timeoutSpy.mockRestore();
            await window.renderMarkdown('# Replacement Doc\n', {
                context: 'app',
                documentId: 'doc-w27-03-new',
            });
            while (heldTasks.length > 0) heldTasks.shift()!();
            await p1;
            expect(scrolledTargets).toEqual([]);
        } finally {
            timeoutSpy.mockRestore();
            Element.prototype.scrollIntoView = origScrollIntoView;
        }
    });

    test('W27-04: restoring numbered heading `# Chapter 1` follows original when `# Chapter-1` is inserted above', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const rectAt = (top: number) => ({
            top, bottom: top + 30, left: 0, right: 800, width: 800, height: 30, x: 0, y: top, toJSON: () => ({}),
        });
        await window.renderMarkdown('# Chapter 1\n\nOriginal body.\n', {
            context: 'app',
            documentId: 'doc-w27-04',
        });
        const origHeading = preview.querySelector<HTMLElement>('h1')!;
        expect(origHeading.id).toBe('chapter-1');
        origHeading.getBoundingClientRect = () => rectAt(24);
        const origEfp = document.elementFromPoint;
        document.elementFromPoint = (() => origHeading) as unknown as typeof document.elementFromPoint;
        const snap = captureReadingState();
        document.elementFromPoint = origEfp;
        expect(snap.id).toBe('chapter-1');
        expect(snap.top).toBe(24);

        // Insert `# Chapter-1` above `# Chapter 1` -> original moves to `chapter-1-1`!
        await window.renderMarkdown('# Chapter-1\n\nNew intro.\n\n# Chapter 1\n\nOriginal body.\n', {
            context: 'app',
            documentId: 'doc-w27-04',
        });
        const headings = Array.from(preview.querySelectorAll<HTMLElement>('h1'));
        expect(headings.map(h => h.id)).toEqual(['chapter-1', 'chapter-1-1']);
        headings[0].getBoundingClientRect = () => rectAt(100);
        headings[1].getBoundingClientRect = () => rectAt(724);
        (window.scrollBy as jest.Mock).mockClear();
        expect(restoreReadingState(snap, { skipZoom: true })).toBe(true);
        expect(window.scrollBy).toHaveBeenCalledWith(expect.objectContaining({ top: 700 }));

        // Control: genuine rename with no matching fingerprint still restores by ID!
        await window.renderMarkdown('# Chapter 1 Revised\n\nBody.\n', {
            context: 'app',
            documentId: 'doc-w27-04',
        });
        const renamed = preview.querySelector<HTMLElement>('h1')!;
        renamed.id = 'chapter-1';
        renamed.getBoundingClientRect = () => rectAt(324);
        (window.scrollBy as jest.Mock).mockClear();
        expect(restoreReadingState(snap, { skipZoom: true })).toBe(true);
        expect(window.scrollBy).toHaveBeenCalledWith(expect.objectContaining({ top: 300 }));
    });

    test('W27-05: Follow append during beforeprint restores truncated YAML node and keeps prepareExport ready', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseOpts = {
            context: 'quicklook' as const,
            followFile: true,
            documentId: 'doc-w27-05',
            documentGeneration: 'gen-w27-05',
        };
        const longYamlDoc = `---\n${'y'.repeat(70_000)}\n---\n\nBody\n`;
        await window.renderMarkdown('Seed', baseOpts);
        window.setQuickLookFollow(true);
        await window.renderMarkdown(longYamlDoc, baseOpts);

        const preBefore = preview.querySelector('pre[data-frontmatter-truncated="true"]');
        expect(preBefore).not.toBeNull();

        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelector('pre[data-frontmatter-truncated="true"]')).toBeNull();

        const appendRes = await window.renderMarkdown('\nNext\n', {
            ...baseOpts,
            followAppendBase: longYamlDoc.length,
            followAutomaticUpdate: true,
        });
        expect(appendRes).toBeUndefined();

        window.dispatchEvent(new Event('afterprint'));
        const preAfter = preview.querySelector('pre[data-frontmatter-truncated="true"]');
        expect(preAfter).toBe(preBefore);
        expect(preAfter!.textContent).toContain('…');
        expect(preview.textContent).toContain('Next');

        const prep = await window.prepareExport();
        expect(prep.status).toBe('ready');

        // Control: full document switch between beforeprint and afterprint leaves new DOM intact!
        window.dispatchEvent(new Event('beforeprint'));
        await window.renderMarkdown('# Switched Doc\n\nClean body.\n', {
            context: 'quicklook',
            documentId: 'doc-w27-05-switched',
            documentGeneration: 'gen-w27-05-switched',
        });
        window.dispatchEvent(new Event('afterprint'));
        expect(preview.textContent).toContain('Switched Doc');
    });

    test('W27-06: unclosed $$ does not swallow an ATX heading interrupting prose or the next paired equation', () => {
        const md = new MarkdownIt({ html: true });
        const sources = installMathSyntax(md);
        const tokens = md.parse('$$unclosed\n\nSome prose\n# Results\n\n$$\nx+1\n$$\n', {});
        const headingIdx = tokens.findIndex(t => t.type === 'heading_open');
        expect(headingIdx).toBeGreaterThanOrEqual(0);
        expect(tokens[headingIdx + 1]?.content).toBe('Results');
        expect(sources).toHaveLength(1);
        expect(sources[0].payload.trim()).toBe('x+1');
        expect(sources[0].firstLine).toBe(6);
        expect(sources[0].lastLine).toBe(8);

        // Control: valid multiline display with no later independent pair still parses cleanly!
        const md2 = new MarkdownIt({ html: true });
        const sources2 = installMathSyntax(md2);
        md2.parse('$$\na + b\n\nc + d\n$$\n', {});
        expect(sources2).toHaveLength(1);
        expect(sources2[0].payload.trim()).toContain('c + d');
    });

    test('W27-07: copying math from an inline table footnote preserves escaped pipe \\| and row source line', () => {
        const md = new MarkdownIt({ html: true }).use(footnotePlugin);
        const sources = installMathSyntax(md);
        const tableDoc = [
            '| Note |',
            '| --- |',
            '| `code` $a\\|b$ and ^[Value $a\\|b$] |',
        ].join('\n');
        md.render(tableDoc);
        expect(sources).toHaveLength(2);
        expect(sources[0].raw).toBe('$a\\|b$');
        expect(sources[1].raw).toBe('$a\\|b$');
        expect(sources[0].firstLine).toBe(3);
        expect(sources[1].firstLine).toBe(3);
    });

    test('W27-08: Find joins formatted XHTML words inside SVG foreignObject labels without merging separate labels', () => {
        const preview = document.getElementById('markdown-preview')!;
        preview.innerHTML = [
            '<div class="mermaid"><svg xmlns="http://www.w3.org/2000/svg" width="200" height="80">',
            '  <foreignObject width="100" height="30"><div xmlns="http://www.w3.org/1999/xhtml"><b>key</b>board</div></foreignObject>',
            '  <foreignObject width="100" height="30"><div xmlns="http://www.w3.org/1999/xhtml"><span>part</span></div></foreignObject>',
            '  <foreignObject width="100" height="30"><div xmlns="http://www.w3.org/1999/xhtml"><span>two</span></div></foreignObject>',
            '  <text><tspan x="0" y="10">svgA</tspan><tspan x="50" y="10">svgB</tspan></text>',
            '</svg></div>',
        ].join('');

        const engine = new SearchEngine();
        expect(engine.search('keyboard', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(1);
        expect(engine.search('key', { caseSensitive: false, wholeWord: true, useRegex: false })).toBe(0);
        // Separate foreignObject labels must NOT merge across labels!
        expect(engine.search('parttwo', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        // Positioned SVG tspans remain separate!
        expect(engine.search('svgAsvgB', { caseSensitive: false, wholeWord: false, useRegex: false })).toBe(0);
        engine.clear();
    });

    test('W27-09: SVG dimensions in picas (pc) preserve 16px/pc aspect ratio and remain exportable without viewBox', async () => {
        const preview = document.getElementById('markdown-preview')!;
        expect(parseSVGLengthPx('12pc')).toBe(192);
        expect(parseSVGLengthPx('6pc')).toBe(96);

        const withViewBox = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="12pc" height="6pc" viewBox="0 0 100 100" preserveAspectRatio="none"><rect width="100" height="100"/></svg>'
        );
        const img1 = document.createElement('img');
        const constrained = constrainSVGImage(img1, withViewBox);
        const decoded = decodeURIComponent(constrained.slice(constrained.indexOf(',') + 1));
        expect(decoded).toContain('width="192"');
        expect(decoded).toContain('height="96"');
        expect(decoded).toContain('viewBox="0 0 100 100"');

        // Without viewBox: end-to-end render creates an exportable `.svg-image-diagram` and synthesizes `0 0 192 96` viewBox!
        const withoutViewBox = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(
            '<svg xmlns="http://www.w3.org/2000/svg" width="12pc" height="6pc"><rect width="192" height="96"/></svg>'
        );
        await window.renderMarkdown('![plot](plot.svg)\n', {
            context: 'app',
            documentId: 'doc-w27-09',
            imageData: { 'plot.svg': withoutViewBox },
        });
        const host = preview.querySelector('.svg-image-diagram')!;
        expect(host).not.toBeNull();
        expect(canExportDiagramHost(host)).toBe(true);
        const exported = diagramSVG(host);
        expect(exported).toContain('viewBox="0 0 192 96"');
    });

    test('W27-10: diagram export failure notice keeps embedded feedback controls in normal flow below diagram tools', () => {
        const css = fs.readFileSync(path.resolve(__dirname, '../src/styles/error-feedback.css'), 'utf8');
        expect(css).toMatch(/\.diagram-action-error\s*>\s*\.error-feedback-controls\s*\{[^}]*position\s*:\s*static/i);
        expect(css).toMatch(/\.diagram-action-error\s*\{[^}]*display\s*:\s*flex/i);
    });

    test('Q27-03: automatic Follow tail render refuses to replace DOM after setQuickLookFollow(false)', async () => {
        const preview = document.getElementById('markdown-preview')!;
        window.setQuickLookFollow(true);
        await window.renderMarkdown('# Tail One\n\nVisible tail content.\n', {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-q27-03',
            documentGeneration: 'gen-q27-03-1',
        });
        expect(preview.textContent).toContain('Visible tail content.');

        // Stop Following before submitting an automatic tail update -> returns followInactive without changing DOM!
        window.setQuickLookFollow(false);
        const result = await window.renderMarkdown('# Tail Two Unwanted\n\nShould not appear.\n', {
            context: 'quicklook',
            followFile: true,
            followAutomaticUpdate: true,
            documentId: 'doc-q27-03',
            documentGeneration: 'gen-q27-03-2',
        });
        expect(result).toEqual({ followInactive: true });
        expect(preview.textContent).toContain('Visible tail content.');
        expect(preview.textContent).not.toContain('Tail Two Unwanted');
    });
});
