/**
 * Round 36 Web Renderer regression tests (WR-01..WR-18 + H-09 JS toggleSearchWithStatus).
 */
import { TextDecoder, TextEncoder } from 'util';
Object.assign(globalThis, { TextDecoder, TextEncoder });

const mermaidRenderMock = jest.fn(async (id: string, code: string) => {
    if (code.includes('error-feedback-controls')) {
        return {
            svg: `<svg id="${id}" viewBox="0 0 200 60" width="200" height="60">` +
                `<g class="node"><text x="10" y="20">Start</text></g>` +
                `<g class="node error-feedback-controls"><text x="100" y="20">Destination</text></g>` +
                `<g class="error-feedback-region"><text x="160" y="20">AuthoredRegion</text></g>` +
                `</svg>`,
        };
    }
    return {
        svg: `<svg id="${id}" viewBox="0 0 100 40" width="100" height="40"><rect width="100" height="40"/></svg>`,
    };
});

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: mermaidRenderMock,
    },
}));

const typstNativeMock = jest.fn(async (src: string) => {
    const label = src.includes('b/a') ? 'B/A' : 'A/B';
    return `<div class="typst-math-block typst-native"><svg width="44" height="22" viewBox="0 0 44 22"><defs><path id="g6TFdZA4L" d="M0 0h10v10z"/><path id="g6TFdZA8L" d="M0 0h5v5z"/></defs><use href="#g6TFdZA4L"/><use href="#g6TFdZA8L"/><text>${label}</text></svg></div>`;
});

jest.mock('../src/typst-native', () => {
    const actual = jest.requireActual<typeof import('../src/typst-native')>('../src/typst-native');
    return {
        ...actual,
        renderTypstViaNative: typstNativeMock,
    };
});

import fs from 'fs';
import path from 'path';
import { diagramSVG } from '../src/diagram-actions';
import { markRendererOwned } from '../src/renderer-owned';
import { selectedContent } from '../src/selection-content';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { computeLineDiff } from '../src/diff-engine';
import { DiffAnimator } from '../src/diff-animator';
import { SearchEngine } from '../src/search';
import '../src/index';

function setupDom(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status"></div>
        <div id="reading-controls"><div id="reading-toolbar"><div id="reading-status"></div><div id="toc-button-container"></div><div id="collapse-btn-container"></div></div></div>
        <div id="markdown-preview"></div>
        <div id="search-container"></div>
        <div id="toc-container"></div>
        <div id="link-status-bar"></div>
    `;
    Element.prototype.scrollIntoView = jest.fn();
    window.scrollTo = jest.fn();
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
            diagramAction: { postMessage: jest.fn() },
        },
    };
}

describe('Round 36 Web Renderer regressions (WR-01..WR-18)', () => {
    beforeEach(() => {
        setupDom();
        window.setQuickLookFollow?.(false);
        mermaidRenderMock.mockClear();
        typstNativeMock.mockClear();
    });

    test('WR-01: real Mermaid 11 test passes fixture JSON via stdin rather than argv', () => {
        const src = fs.readFileSync(path.resolve(__dirname, 'mermaid-limit-real.test.ts'), 'utf8');
        expect(src).toContain('fs.readFileSync(0');
        expect(src).toContain('input: JSON.stringify(cases)');
        expect(src).not.toContain('JSON.parse(process.argv[1])');
    });

    test('WR-02: image recovery derives button label and recoveryAction from one decision across ambiguous, untitled, and folder-eligible cases', async () => {
        const feedback = jest.fn();
        window.webkit!.messageHandlers!.errorFeedback = { postMessage: feedback };

        // Case 1: Saved file + ambiguous local/remote responsive img with empty currentSrc -> Open in Editor + openDocument
        await window.renderMarkdown(
            '<img id="ambig" src="local.png" srcset="https://example.org/hi.png 2x">',
            {
                context: 'app',
                baseUrl: '/docs',
                isFileBacked: true,
                canChooseImageFolder: true,
                documentGeneration: 'gen-wr02-ambig',
            }
        );
        const ambig = document.getElementById('ambig') as HTMLImageElement;
        Object.defineProperty(ambig, 'currentSrc', { value: '', configurable: true });
        ambig.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        const ambigBtn = ambig.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(ambigBtn?.textContent).toBe('Open in Editor');
        ambigBtn?.click();
        const ambigRecord = feedback.mock.calls.find(c => c[0]?.action === 'record' && c[0]?.kind === 'images')?.[0];
        const ambigRecover = feedback.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'images')?.[0];
        expect(ambigRecord?.recoveryAction).toBe('openDocument');
        expect(ambigRecover?.recoveryAction).toBe('openDocument');

        // Case 2: Untitled file + local img -> Save As… + openDocument (never chooseImageFolder)
        feedback.mockClear();
        await window.renderMarkdown(
            '<img id="untitled-img" src="local.png">',
            {
                context: 'app',
                isFileBacked: false,
                canChooseImageFolder: false,
                documentGeneration: 'gen-wr02-untitled',
            }
        );
        const untitledImg = document.getElementById('untitled-img') as HTMLImageElement;
        untitledImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        const untitledBtn = untitledImg.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(untitledBtn?.textContent).toBe('Save As…');
        untitledBtn?.click();
        const untitledRecover = feedback.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'images')?.[0];
        expect(untitledRecover?.recoveryAction).toBe('openDocument');

        // Case 3: Genuine folder-eligible local img in saved file -> Choose Image Folder… + chooseImageFolder
        feedback.mockClear();
        await window.renderMarkdown(
            '<img id="local-img" src="local.png">',
            {
                context: 'app',
                baseUrl: '/docs',
                isFileBacked: true,
                canChooseImageFolder: true,
                documentGeneration: 'gen-wr02-folder',
            }
        );
        const localImg = document.getElementById('local-img') as HTMLImageElement;
        localImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 10));
        const folderBtn = localImg.closest('.error-feedback-region')?.querySelector<HTMLButtonElement>('[data-feedback-action="recover"]');
        expect(folderBtn?.textContent).toBe('Choose Image Folder…');
        folderBtn?.click();
        const folderRecover = feedback.mock.calls.find(c => c[0]?.action === 'recover' && c[0]?.kind === 'images')?.[0];
        expect(folderRecover?.recoveryAction).toBe('chooseImageFolder');
    });

    test('WR-03: diagramSVG preserves authored Mermaid nodes using classDef error-feedback-controls while stripping owned feedback chrome', async () => {
        await window.renderMarkdown(
            '```mermaid\nflowchart LR\n A[Start] --> B[Destination]\n classDef error-feedback-controls fill:#fac\n class B error-feedback-controls\n```\n',
            { context: 'app', documentGeneration: 'gen-wr03' }
        );
        const host = document.querySelector<HTMLElement>('#markdown-preview .mermaid')!;
        const liveSvg = host.querySelector<SVGSVGElement>('svg')!;
        // Mount a genuine renderer-owned feedback control inside the SVG to confirm it IS stripped.
        const ownedCtrl = document.createElementNS('http://www.w3.org/2000/svg', 'g');
        ownedCtrl.setAttribute('class', 'error-feedback-controls');
        ownedCtrl.textContent = 'OWNED_CHROME';
        markRendererOwned(ownedCtrl, 'ui-control');
        liveSvg.appendChild(ownedCtrl);

        const exportedSvg = diagramSVG(host);
        expect(exportedSvg).toContain('Start');
        expect(exportedSvg).toContain('Destination');
        expect(exportedSvg).toContain('AuthoredRegion');
        expect(exportedSvg).not.toContain('OWNED_CHROME');
        const parsed = new DOMParser().parseFromString(exportedSvg, 'image/svg+xml');
        expect(parsed.querySelectorAll('g.node').length).toBe(2);
    });

    test('WR-04: Copy as Markdown excludes hidden inline-footnote descendants for paragraph and full-document selections', async () => {
        const md = 'Alpha^[visible <span hidden>hidden text</span> and <span style="display:none">secret</span>]\n\nBeta\n';
        await window.renderMarkdown(md, { context: 'app', documentGeneration: 'gen-wr04' });
        const preview = document.getElementById('markdown-preview')!;
        const p = preview.querySelector('p')!;

        // Paragraph-only selection
        const pRange = document.createRange();
        pRange.selectNodeContents(p);
        const pMd = selectedContent(preview, pRange, 'markdown')!;
        expect(pMd).toContain('Alpha');
        expect(pMd).toContain('visible');
        expect(pMd).not.toContain('hidden text');
        expect(pMd).not.toContain('secret');

        // Select All
        const allRange = document.createRange();
        allRange.selectNodeContents(preview);
        const allMd = selectedContent(preview, allRange, 'markdown')!;
        expect(allMd).toContain('Alpha');
        expect(allMd).toContain('visible');
        expect(allMd).toContain('Beta');
        expect(allMd).not.toContain('hidden text');
        expect(allMd).not.toContain('secret');
    });

    test('WR-05 & WR-12: Typst transpilation preserves norm in subscripts, maps #sym.* symbols, preserves quoted literals, and rejects unsupported # evaluation', () => {
        // WR-05: x_norm(y) matches x_(norm(y)) while xnorm(y) stays an identifier
        const subDirect = transpileTypstToLatex('x_norm(y)');
        const subGrouped = transpileTypstToLatex('x_(norm(y))');
        expect(subDirect).toContain('\\left\\lVert');
        expect(subDirect).toContain('\\right\\rVert');
        expect(subDirect).toBe(subGrouped);
        expect(transpileTypstToLatex('xnorm(y)')).not.toContain('\\left\\lVert');

        // WR-12: #sym.alpha maps identically to alpha; quoted "#sym.alpha" stays literal; unsupported # throws
        expect(transpileTypstToLatex('x #sym.alpha y')).toBe(transpileTypstToLatex('x alpha y'));
        expect(transpileTypstToLatex('x #sym.arrow.r y')).toBe(transpileTypstToLatex('x arrow.r y'));
        expect(transpileTypstToLatex('"#sym.alpha"')).toContain('\\#sym.alpha');
        expect(() => transpileTypstToLatex('#sym.nonexistent_xyz')).toThrow(/does not support/i);
        expect(() => transpileTypstToLatex('#let a = 1; a')).toThrow(/does not support/i);
    });

    test('WR-07: selecting a single indented code block preserves its final trailing tab in Copy as Markdown', async () => {
        const md = 'intro\n\n    key\tvalue\n    total\t';
        for (const showLineNumbers of [false, true]) {
            await window.renderMarkdown(md, { context: 'app', showLineNumbers, documentGeneration: `gen-wr07-${showLineNumbers}` });
            const preview = document.getElementById('markdown-preview')!;
            const pre = preview.querySelector('pre')!;
            const range = document.createRange();
            range.selectNodeContents(pre);
            const copied = selectedContent(preview, range, 'markdown');
            expect(copied).toBe('    key\tvalue\n    total\t');
        }
    });

    test('WR-08: authored <section class="footnotes"> survives Markdown copy and does not corrupt real footnote IDs or backlinks', async () => {
        const preview = document.getElementById('markdown-preview')!;
        // 1. Authored section without real footnotes survives Copy as Markdown
        await window.renderMarkdown('<section class="footnotes">literal text</section>\n\nnext', {
            context: 'app',
            documentGeneration: 'gen-wr08-a',
        });
        const allRange = document.createRange();
        allRange.selectNodeContents(preview);
        const copied = selectedContent(preview, allRange, 'markdown')!;
        expect(copied).toContain('literal text');
        expect(copied).toContain('next');

        // 2. Authored section before real footnotes + colliding headings (# fn1, # fnref1)
        await window.renderMarkdown(
            '<section class="footnotes">literal text</section>\n\n# fn1\n\n# fnref1\n\nnote[^a]\n\n[^a]: here\n',
            { context: 'app', documentGeneration: 'gen-wr08-b' }
        );
        expect(preview.querySelectorAll('#fn1').length).toBe(1);
        expect(preview.querySelectorAll('#fnref1').length).toBe(1);
        const realRef = preview.querySelector<HTMLAnchorElement>('sup.footnote-ref > a')!;
        const realItem = preview.querySelector<HTMLElement>('li.footnote-item')!;
        const realBackref = realItem.querySelector<HTMLAnchorElement>('a.footnote-backref')!;
        expect(realItem.id).not.toBe('fn1');
        expect(realRef.getAttribute('href')).toBe(`#${realItem.id}`);
        expect(realRef.id).not.toBe('fnref1');
        expect(realBackref.getAttribute('href')).toBe(`#${realRef.id}`);
    });

    test('WR-09: selecting many inline footnotes scales linearly without O(N^2) root anchor scans', async () => {
        const count = 80;
        const md = Array.from({ length: count }, (_, i) => `Word${i}^[note ${i}]`).join(' ') + '\n';
        await window.renderMarkdown(md, { context: 'quicklook', showCopyButtons: false, documentGeneration: 'gen-wr09' });
        const preview = document.getElementById('markdown-preview')!;
        const qsaSpy = jest.spyOn(preview, 'querySelectorAll');
        const range = document.createRange();
        range.selectNodeContents(preview);
        const mdOut = selectedContent(preview, range, 'markdown')!;
        expect(mdOut).toContain('Word0^[note 0]');
        expect(mdOut).toContain(`Word${count - 1}^[note ${count - 1}]`);
        // With single-pass indexing, root.querySelectorAll is called O(1) times (well below count).
        expect(qsaSpy.mock.calls.length).toBeLessThan(15);
        qsaSpy.mockRestore();
    });

    test('WR-10: printing does not reorder visible prose text node sitting between a heading and a formula', async () => {
        await window.renderMarkdown('<h2>Heading</h2>Intro\n\n$$\nx+1\n$$\n', {
            context: 'app',
            documentGeneration: 'gen-wr10',
        });
        const preview = document.getElementById('markdown-preview')!;
        const snapshotOrder = () => Array.from(preview.childNodes).map(n =>
            n.nodeType === Node.TEXT_NODE ? `TEXT:${(n.textContent || '').trim()}` : `EL:${(n as Element).tagName}`
        ).filter(s => s !== 'TEXT:');
        const beforeOrder = snapshotOrder();
        expect(beforeOrder.indexOf('TEXT:Intro')).toBeGreaterThan(beforeOrder.indexOf('EL:H2'));

        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelector('.math-print-group')).toBeNull();
        expect(snapshotOrder()).toEqual(beforeOrder);

        window.dispatchEvent(new Event('afterprint'));
        expect(snapshotOrder()).toEqual(beforeOrder);

        // Second cycle stays identical
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(snapshotOrder()).toEqual(beforeOrder);
    });

    test('WR-11: currency amount does not consume bare linkified URL or resolved reference link containing $', async () => {
        await window.renderMarkdown('Cost $5. See https://example.com/rates/$USD.\n\nCost $5. Read [docs][foo$bar].\n\n[foo$bar]: /docs\n\nGenuine math: $5 + x$.\n', {
            context: 'app',
            documentGeneration: 'gen-wr11',
        });
        const preview = document.getElementById('markdown-preview')!;
        const links = Array.from(preview.querySelectorAll<HTMLAnchorElement>('a'));
        expect(links.some(a => a.getAttribute('href') === 'https://example.com/rates/$USD')).toBe(true);
        expect(links.some(a => a.getAttribute('href') === '/docs' && a.textContent === 'docs')).toBe(true);
        const mathNodes = Array.from(preview.querySelectorAll('.flux-math-source, .flux-math'));
        expect(mathNodes.length).toBeGreaterThanOrEqual(1);
        expect(preview.textContent).toContain('Cost $5.');
    });

    test('WR-13: large pure deletions in Source View omit exiting DOM nodes and timers while small deletions animate', () => {
        const oldBig = 'keep\n' + 'gone\n'.repeat(1600);
        const diffsOverBudget = computeLineDiff(oldBig, 'keep\n', { sourceView: true });
        expect(diffsOverBudget.every(d => d.type === 'equal')).toBe(true);

        // Even below 1500 (e.g. 120 deleted lines > 40 threshold), DiffAnimator omits exiting rows & timers
        const oldMedium = 'keep\n' + 'gone\n'.repeat(120);
        const diffsMedium = computeLineDiff(oldMedium, 'keep\n', { sourceView: true });
        const animator = new DiffAnimator();
        const container = document.createElement('div');
        container.innerHTML = animator.buildSourceHTML(diffsMedium, 'light');
        expect(container.querySelectorAll('.diff-exiting').length).toBe(0);
        const timerSpy = jest.spyOn(globalThis, 'setTimeout');
        animator.attachSourceMarkListeners(container);
        expect(timerSpy).not.toHaveBeenCalled();
        timerSpy.mockRestore();

        // Small deletion (<= 40 lines) still animates cleanly
        const smallDiffs = computeLineDiff('keep\ngone1\ngone2\n', 'keep\n', { sourceView: true });
        const smallContainer = document.createElement('div');
        smallContainer.innerHTML = animator.buildSourceHTML(smallDiffs, 'light');
        expect(smallContainer.querySelectorAll('.diff-exiting').length).toBe(4);
    });

    test('WR-15: hidden descendants inside a heading are excluded from Contents links, titles, and reading breadcrumb without altering anchor ID', async () => {
        await window.renderMarkdown(
            '# First Heading\n\n## Visible <span hidden>HIDDEN</span> <span style="display:none">NONE</span> text\n\n## Third\n',
            { context: 'app', documentGeneration: 'gen-wr15' }
        );
        const preview = document.getElementById('markdown-preview')!;
        const h2 = preview.querySelector('h2')!;
        expect(h2.id).toBeTruthy();

        const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('.toc-link'));
        expect(tocLinks.length).toBeGreaterThanOrEqual(2);
        const secondTocLink = tocLinks[1];
        expect(secondTocLink.textContent).toBe('Visible text');
        expect(secondTocLink.title).toBe('Visible text');
        expect(secondTocLink.getAttribute('href')).toBe(`#${h2.id}`);

        // Dispatch the real reading-heading event for the second heading (WR-05).
        document.dispatchEvent(new CustomEvent('reading-heading', { detail: h2.id }));
        const readingCurrent = document.querySelector<HTMLElement>('.reading-current')!;
        expect(readingCurrent).not.toBeNull();
        expect(readingCurrent.textContent).toBe('Visible text');
        expect(readingCurrent.textContent).not.toContain('HIDDEN');
    });

    test('WR-17: multiple native Typst blocks and authored anchor sharing a glyph ID get unique IDs with working local use refs', async () => {
        await window.renderMarkdown(
            '<div id="g6TFdZA4L">Anchor</div>\n\n```typst\na/b\n```\n\n```typst\nb/a\n```\n',
            { context: 'app', enableTypst: true, documentGeneration: 'gen-wr17' }
        );
        const preview = document.getElementById('markdown-preview')!;
        const allIds = Array.from(preview.querySelectorAll('[id]')).map(el => el.id);
        expect(new Set(allIds).size).toBe(allIds.length);
        const anchors = preview.querySelectorAll('#g6TFdZA4L');
        expect(anchors.length).toBe(1);
        expect(anchors[0].tagName).toBe('DIV');
        expect(anchors[0].textContent).toBe('Anchor');
        // Every SVG keeps BOTH `<use href="#...">` references, resolving in order to two distinct local `<path>` glyphs (WR-10).
        const svgs = Array.from(preview.querySelectorAll<SVGSVGElement>('.typst-native svg'));
        expect(svgs.length).toBe(2);
        for (const svg of svgs) {
            const uses = Array.from(svg.querySelectorAll('use'));
            expect(uses.length).toBe(2);
            const resolvedPaths = uses.map(useEl => {
                const ref = (useEl.getAttribute('href') || '').slice(1);
                expect(ref).not.toBe('g6TFdZA4L');
                const target = svg.querySelector<SVGPathElement>(`path[id="${ref}"]`);
                expect(target).not.toBeNull();
                return target!;
            });
            expect(resolvedPaths[0]).not.toBe(resolvedPaths[1]);
            expect(resolvedPaths.map(p => p.getAttribute('d'))).toEqual([
                'M0 0h10v10z',
                'M0 0h5v5z',
            ]);
        }
    });

    test('WR-18: Find treats zero-valued SVG dx/dy offset lists and signed zero as continuous text while splitting real offsets', () => {
        const preview = document.getElementById('markdown-preview')!;
        const engine = new SearchEngine();

        const opts = { caseSensitive: false, useRegex: false, wholeWord: false };
        for (const attrs of ['dx="0 0"', 'dx="-0"', 'dx="0, +0px"', 'dy="0 0.0em"']) {
            preview.innerHTML = `<svg><text>co<tspan ${attrs}>de</tspan></text></svg>`;
            expect(engine.search('code', opts)).toBe(1);
            engine.clear();
        }
        // Non-zero offset list still splits words
        preview.innerHTML = '<svg><text>co<tspan dx="0 10">de</tspan></text></svg>';
        expect(engine.search('code', opts)).toBe(0);
        engine.clear();
    });

    test('H-09 JS side: toggleSearchWithStatus distinguishes closed, blocked, and opened states', async () => {
        await window.renderMarkdown('# Hello\n\nBody text\n', { context: 'app', documentGeneration: 'gen-h09-js' });
        expect(window.toggleSearchWithStatus?.()).toBe('opened');
        expect(window.toggleSearchWithStatus?.()).toBe('closed');
        window.showHelp();
        expect(window.toggleSearchWithStatus?.()).toBe('blocked');
        window.hideHelp();
        expect(window.toggleSearchWithStatus?.()).toBe('opened');
    });
});
