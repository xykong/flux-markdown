/**
 * Isolated regression tests for Round 44 Wave R44-1 (Web Renderer F-01..F-18).
 * (F-15 is verified directly in test/bundle-artifact.postbuild.test.ts.)
 */
import { TextDecoder, TextEncoder } from 'util';
if (typeof (globalThis as Record<string, unknown>).TextEncoder === 'undefined') {
    (globalThis as Record<string, unknown>).TextEncoder = TextEncoder;
}
if (typeof (globalThis as Record<string, unknown>).TextDecoder === 'undefined') {
    (globalThis as Record<string, unknown>).TextDecoder = TextDecoder;
}

const mermaidRenderMock = jest.fn(async (id: string) => ({
    svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="40" viewBox="0 0 120 40"><text>M</text></svg>`,
}));

jest.mock('mermaid', () => ({
    __esModule: true,
    default: {
        initialize: jest.fn(),
        render: (...args: [string]) => mermaidRenderMock(...args),
    },
}));

import '../src/index';
import { transpileTypstToLatex } from '../src/typst-renderer';
import { selectedContent } from '../src/selection-content';
import { blockPlainText } from '../src/block-copy';
import { captureReadingState, restoreReadingState } from '../src/reading-state';
import { resetReadingGeometryProbeForTesting } from '../src/reading-geometry';
import { markRendererOwned } from '../src/renderer-owned';

function mountShell(): HTMLElement {
    document.body.innerHTML = [
        '<div id="reading-controls"><div id="reading-toolbar">',
        '<div id="reading-status"></div>',
        '<div id="toc-button-container" hidden></div>',
        '<div id="collapse-btn-container" hidden></div>',
        '</div></div>',
        '<div id="search-container"></div>',
        '<div id="reading-layout"><div id="markdown-preview"></div><div id="toc-container"></div></div>',
        '<div id="link-status-bar"></div>',
    ].join('');
    return document.getElementById('markdown-preview')!;
}

async function flushMicrotasks(turns = 4): Promise<void> {
    for (let i = 0; i < turns; i++) {
        await Promise.resolve();
    }
}

describe('Round 44 Wave R44-1 web-renderer regressions (F-01..F-18)', () => {
    beforeEach(() => {
        jest.restoreAllMocks();
        jest.useRealTimers();
        window.hideHelp?.();
        window.hideSearch?.();
        window.setQuickLookFollow?.(false);
        window.resetDocumentSurface();
        mountShell();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        Element.prototype.scrollIntoView = jest.fn();
        window.__fluxLang = 'en';
        document.documentElement.lang = 'en';
        resetReadingGeometryProbeForTesting();
        mermaidRenderMock.mockReset();
        mermaidRenderMock.mockImplementation(async (id: string) => ({
            svg: `<svg id="${id}" xmlns="http://www.w3.org/2000/svg" width="120" height="40" viewBox="0 0 120 40"><text>M</text></svg>`,
        }));
        (window as unknown as { webkit: unknown }).webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: jest.fn() },
                errorFeedback: { postMessage: jest.fn() },
                selectionCopy: { postMessage: jest.fn() },
                blockCopy: { postMessage: jest.fn() },
                readingJourney: { postMessage: jest.fn() },
                readingToolsLayout: { postMessage: jest.fn() },
                diagramAction: { postMessage: jest.fn() },
                domCommitted: { postMessage: jest.fn() },
            },
        };
    });

    afterEach(() => {
        window.hideHelp?.();
        window.hideSearch?.();
        window.getSelection()?.removeAllRanges();
        jest.restoreAllMocks();
    });

    test('F-01: Typst fractions bind postfix factorials to their operands without disturbing != or literals', async () => {
        expect(transpileTypstToLatex('x^n/n!').replace(/\s+/g, '')).toBe('\\frac{x^n}{n!}');
        expect(transpileTypstToLatex('n!/k!').replace(/\s+/g, '')).toBe('\\frac{n!}{k!}');
        expect(transpileTypstToLatex('(a+b)!/c!').replace(/\s+/g, '')).toBe('\\frac{(a+b)!}{c!}');
        expect(transpileTypstToLatex('n != k')).toMatch(/\\not\s*=|\\neq/);

        // Full Quick Look render + MathML comparison against parenthesized equivalents.
        const renderQuickLookMml = async (expr: string) => {
            await window.renderMarkdown(`\`\`\`typst\n${expr}\n\`\`\``, {
                context: 'quicklook',
                documentGeneration: `gen-f01-${expr}`,
            });
            const preview = document.getElementById('markdown-preview')!;
            expect(preview.querySelector('.typst-error')).toBeNull();
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
            const mfrac = preview.querySelector('mjx-assistive-mml mfrac')!;
            expect(mfrac).not.toBeNull();
            // No stray outer `<mo>!</mo>` sibling immediately following `</mfrac>`.
            expect(mfrac.nextElementSibling?.textContent?.trim()).not.toBe('!');
            const pkg = await window.exportHTMLPackage!();
            expect(pkg.status).toBe('ok');
            return { liveMfrac: mfrac.innerHTML.replace(/\s+/g, ''), pkgHtml: pkg.html };
        };

        const compact1 = await renderQuickLookMml('x^n/n!');
        const grouped1 = await renderQuickLookMml('(x^n)/(n!)');
        expect(compact1.liveMfrac).toBe(grouped1.liveMfrac);

        const compact2 = await renderQuickLookMml('n!/k!');
        const grouped2 = await renderQuickLookMml('(n!)/(k!)');
        expect(compact2.liveMfrac).toBe(grouped2.liveMfrac);
    });

    test('F-02: permanently author-hidden missing images never emit required export slots while visible/revealable ones still do', async () => {
        await window.renderMarkdown(
            [
                '<div style="display:none">',
                '<img src="missing.png" alt="hidden">',
                '<svg width="40" height="40"><image href="missing-svg.png" width="40" height="40"></image></svg>',
                '<picture><source srcset="missing-2x.png 2x"><img src="missing-pic.png" alt="hidden-pic"></picture>',
                '</div>',
                '',
                '<details><summary>Open</summary><img src="revealable.png" alt="in-details"></details>',
                '',
                '![visible](visible.png)',
            ].join('\n'),
            {
                context: 'app',
                baseUrl: '/tmp/docs',
                renderVersion: 3,
                documentGeneration: 'gen-f02',
            }
        );

        const preview = document.getElementById('markdown-preview')!;
        // Dispatch errors on the hidden images — readiness skips them and passes.
        preview.querySelectorAll('div[style*="display:none"] img').forEach(img => {
            img.dispatchEvent(new Event('error'));
        });
        // Mark visible & revealable images loaded so export packaging runs cleanly.
        const setLoaded = (img: HTMLImageElement) => {
            Object.defineProperty(img, 'complete', { configurable: true, value: true });
            Object.defineProperty(img, 'naturalWidth', { configurable: true, value: 16 });
        };
        const visibleImg = preview.querySelector<HTMLImageElement>('img[alt="visible"]')!;
        const detailsImg = preview.querySelector<HTMLImageElement>('details img[alt="in-details"]')!;
        setLoaded(visibleImg);
        setLoaded(detailsImg);

        expect(await window.prepareExport()).toEqual({ status: 'ready' });
        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');

        const hiddenSlots = pkg.slots.filter(s =>
            s.candidates.some(c => /missing(?:|-svg|-2x|-pic)\.png/.test(c.url))
        );
        expect(hiddenSlots.length).toBeGreaterThanOrEqual(3);
        for (const slot of hiddenSlots) {
            expect(slot.required).toBe(false);
            expect(slot.groupId).toBeUndefined();
        }

        const visibleSlot = pkg.slots.find(s => s.candidates.some(c => c.url.includes('visible.png')));
        const detailsSlot = pkg.slots.find(s => s.candidates.some(c => c.url.includes('revealable.png')));
        expect(visibleSlot?.required).toBe(true);
        expect(detailsSlot?.required).toBe(true);
    });

    test('F-03: price with magnitude suffix or Unicode digits never steals a Markdown link destination containing $', async () => {
        const linkPosts: unknown[] = [];
        window.webkit!.messageHandlers!.linkClicked = { postMessage: (m: unknown) => linkPosts.push(m) };

        for (const [md, expectedHref, expectedLabel] of [
            ['Budget $5k. See [rates](rates/$USD.md).', 'rates/$USD.md', 'rates'],
            ['Price $٥. See [docs](rates/$USD.md).', 'rates/$USD.md', 'docs'],
            ['Budget $5. See [rates](rates/$USD.md).', 'rates/$USD.md', 'rates'],
        ] as const) {
            linkPosts.length = 0;
            await window.renderMarkdown(md, { context: 'app', documentGeneration: `gen-f03-${expectedLabel}` });
            const preview = document.getElementById('markdown-preview')!;
            expect(preview.querySelectorAll('.flux-math-source, mjx-container')).toHaveLength(0);
            const links = Array.from(preview.querySelectorAll<HTMLAnchorElement>('a'));
            expect(links).toHaveLength(1);
            expect(links[0].textContent).toBe(expectedLabel);
            expect(links[0].getAttribute('href')).toBe(expectedHref);
            links[0].click();
            expect(linkPosts).toHaveLength(1);
            expect(JSON.stringify(linkPosts[0])).toContain('rates/$USD.md');
        }

        // True math control: `$5k+x$` still renders as inline math!
        await window.renderMarkdown('Compute $5k+x$ here.', { context: 'app', documentGeneration: 'gen-f03-math' });
        const preview = document.getElementById('markdown-preview')!;
        expect(preview.querySelectorAll('mjx-container').length).toBeGreaterThanOrEqual(1);
    });

    test('F-04: copying part of an ordered list preserves the exact starting step ordinal', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // List starting at 7: select item 2 ("eight") and items 2-3 ("eight" + "nine").
        await window.renderMarkdown('7) seven\n8) eight\n9) nine', { context: 'app', documentGeneration: 'gen-f04-7' });
        const items7 = preview.querySelectorAll('ol > li');
        const rMid7 = document.createRange();
        rMid7.selectNodeContents(items7[1]);
        const copiedMid7 = selectedContent(preview, rMid7, 'markdown')!;
        expect(copiedMid7).toMatch(/^8\.\s+eight$/);

        const rTail7 = document.createRange();
        rTail7.setStart(items7[1], 0);
        rTail7.setEnd(items7[2], items7[2].childNodes.length);
        const copiedTail7 = selectedContent(preview, rTail7, 'markdown')!;
        expect(copiedTail7).toMatch(/^8\.\s+eight\n9\.\s+nine$/);

        // Reparse copied Markdown and verify `<ol start="8">`!
        await window.renderMarkdown(copiedTail7, { context: 'app', documentGeneration: 'gen-f04-reparse' });
        expect(preview.querySelector('ol')?.getAttribute('start')).toBe('8');

        // List starting at 1: selecting item 2 copies as `2.`.
        await window.renderMarkdown('1. one\n2. two\n3. three', { context: 'app', documentGeneration: 'gen-f04-1' });
        const items1 = preview.querySelectorAll('ol > li');
        const rMid1 = document.createRange();
        rMid1.selectNodeContents(items1[1]);
        expect(selectedContent(preview, rMid1, 'markdown')).toMatch(/^2\.\s+two$/);

        // Explicit `<li value="15">` + full-list control.
        await window.renderMarkdown('<ol start="2"><li>two</li><li value="15">fifteen</li><li>sixteen</li></ol>', {
            context: 'app',
            documentGeneration: 'gen-f04-val',
        });
        const itemsVal = preview.querySelectorAll('ol > li');
        const rVal = document.createRange();
        rVal.selectNodeContents(itemsVal[2]);
        expect(selectedContent(preview, rVal, 'markdown')).toMatch(/^16\.\s+sixteen$/);
    });

    test('F-05: promoting a Quick Look deferred replacement resolves its own completion/export waiters while rejection still fires on cancel or supersession', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const longDocA = 'a'.repeat(24500) + '\n\n' + 'b'.repeat(24500) + '\n\nA2';

        // Case 1: Start progressive Quick Look render A; once slice 0 publishes, start same-doc B and attach waiters BEFORE B commits.
        const renderA = window.renderMarkdown(longDocA, {
            context: 'quicklook',
            documentId: 'doc-f05',
            documentGeneration: 'g1',
        });
        for (let i = 0; i < 60 && !preview.textContent?.includes('aaaa'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }

        const renderB = window.renderMarkdown('B2', {
            context: 'quicklook',
            documentId: 'doc-f05',
            documentGeneration: 'g2',
        });
        const waitComplete = window.waitForRenderComplete();
        const waitExport = window.waitForExportReady(5000);

        await Promise.all([renderA, renderB]);
        await expect(waitComplete).resolves.toBeUndefined();
        await expect(waitExport).resolves.toBeUndefined();
        expect(preview.textContent?.trim()).toBe('B2');
        expect(await window.prepareExport()).toEqual({ status: 'ready' });

        // Case 2: Cancel B before commit while user holds selection -> waiters on B MUST reject.
        const renderA2 = window.renderMarkdown(longDocA, {
            context: 'quicklook',
            documentId: 'doc-f05-cancel',
            documentGeneration: 'g10',
        });
        for (let i = 0; i < 60 && !preview.textContent?.includes('aaaa'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }
        const firstText = preview.firstChild!;
        const selRange = document.createRange();
        selRange.selectNodeContents(firstText);
        const sel = window.getSelection()!;
        sel.removeAllRanges();
        sel.addRange(selRange);

        const renderB2 = window.renderMarkdown('B2_CANCELLED', {
            context: 'quicklook',
            documentId: 'doc-f05-cancel',
            documentGeneration: 'g11',
        });
        const waitCancelComplete = window.waitForRenderComplete();
        const waitCancelExport = window.waitForExportReady(5000);
        window.cancelPendingRender('g11');
        sel.removeAllRanges();
        await expect(waitCancelComplete).rejects.toThrow(/Document changed during export/);
        await expect(waitCancelExport).rejects.toThrow(/Document changed during export/);
        await Promise.all([renderA2, renderB2]);

        // Case 3: Supersede B with C while B waits -> waiters bound to B MUST reject while C resolves.
        const renderA3 = window.renderMarkdown(longDocA, {
            context: 'quicklook',
            documentId: 'doc-f05-sup',
            documentGeneration: 'g20',
        });
        for (let i = 0; i < 60 && !preview.textContent?.includes('aaaa'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }
        const firstText3 = preview.firstChild!;
        const selRange3 = document.createRange();
        selRange3.selectNodeContents(firstText3);
        sel.removeAllRanges();
        sel.addRange(selRange3);

        const renderB3 = window.renderMarkdown('B3_SUPERSEDED', {
            context: 'quicklook',
            documentId: 'doc-f05-sup',
            documentGeneration: 'g21',
        });
        const waitSupComplete = window.waitForRenderComplete();
        const waitSupExport = window.waitForExportReady(5000);
        const renderC3 = window.renderMarkdown('C3_WINNER', {
            context: 'quicklook',
            documentId: 'doc-f05-sup',
            documentGeneration: 'g22',
        });
        sel.removeAllRanges();
        await expect(waitSupComplete).rejects.toThrow(/Document changed during export/);
        await expect(waitSupExport).rejects.toThrow(/Document changed during export/);
        await Promise.all([renderA3, renderB3, renderC3]);
        expect(preview.textContent?.trim()).toBe('C3_WINNER');
    }, 15000);

    test('F-06: finalizing progressive render keeps active Find match visible through initial blockquote collapse unless superseded', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const filler = Array.from({ length: 6 }, () => 'X'.repeat(24500)).join('\n\n');
        const md = `# top-section\n\n> target\n\n${filler}\n\n# tail-section\n\nlast`;

        const renderPromise = window.renderMarkdown(md, {
            context: 'app',
            collapseBlockquotes: true,
            documentId: 'doc-f06',
            documentGeneration: 'g1',
        });
        for (let i = 0; i < 60 && !preview.querySelector('blockquote'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }
        window.showSearch();
        const input = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container .search-input')!;
        expect(input).not.toBeNull();
        input.value = 'target';
        input.dispatchEvent(new Event('input', { bubbles: true }));

        await renderPromise;
        await new Promise(r => setTimeout(r, 30));

        const quote = preview.querySelector<HTMLElement>('blockquote')!;
        expect(quote.style.display).not.toBe('none');
        expect(quote.getAttribute('data-flux-collapsed')).toBeNull();
        expect(document.querySelector('#search-container .search-match-counter')?.textContent?.trim()).toBe('1/1');

        // Control: a newer user navigation supersedes the earlier Find activation so quote stays collapsed.
        window.hideSearch();
        const renderPromise2 = window.renderMarkdown(md, {
            context: 'app',
            collapseBlockquotes: true,
            documentId: 'doc-f06-nav',
            documentGeneration: 'g2',
        });
        for (let i = 0; i < 60 && !preview.querySelector('blockquote'); i++) {
            await new Promise(r => setTimeout(r, 1));
        }
        window.showSearch();
        const input2 = document.querySelector<HTMLInputElement>('#search-container input[type="text"], #search-container .search-input')!;
        input2.value = 'target';
        input2.dispatchEvent(new Event('input', { bubbles: true }));
        expect(window.navigateDocumentPosition({ anchor: 'top-section' })).toBe(true);
        await renderPromise2;
        await new Promise(r => setTimeout(r, 30));
        const quote2 = preview.querySelector<HTMLElement>('blockquote')!;
        expect(quote2.getAttribute('data-flux-collapsed')).toBe('true');
    }, 15000);

    test('F-07: image error during open Help overlay keeps recovery controls anchored inside #markdown-preview without wrapping #reading-layout', async () => {
        await window.renderMarkdown(
            '![missing](missing.png)\n\n<div aria-hidden="true"><img src="authored-hidden.png" alt="a"></div>\n\nend',
            { context: 'app', documentGeneration: 'gen-f07' }
        );
        const layout = document.getElementById('reading-layout')!;
        const preview = document.getElementById('markdown-preview')!;
        const layoutOrigParent = layout.parentElement;

        window.showHelp();
        expect(layout.getAttribute('aria-hidden')).toBe('true');

        const missingImg = preview.querySelector<HTMLImageElement>('img[alt="missing"]')!;
        const authoredHiddenImg = preview.querySelector<HTMLImageElement>('img[alt="a"]')!;
        missingImg.dispatchEvent(new Event('error'));
        authoredHiddenImg.dispatchEvent(new Event('error'));
        await new Promise(r => setTimeout(r, 20));

        expect(layout.parentElement).toBe(layoutOrigParent);
        expect(layout.closest('.error-feedback-region')).toBeNull();
        expect(preview.contains(missingImg.closest('.error-feedback-region'))).toBe(true);
        // Authored `aria-hidden="true"` wrapper inside `#markdown-preview` still stays wrapped outside aria-hidden!
        const authoredWrap = authoredHiddenImg.closest('div[aria-hidden="true"]')!;
        expect(authoredWrap.parentElement?.classList.contains('error-feedback-region')).toBe(true);
        expect(preview.contains(authoredWrap.parentElement)).toBe(true);

        window.hideHelp();
        await new Promise(r => setTimeout(r, 20));
        expect(layout.parentElement).toBe(layoutOrigParent);
        expect(preview.contains(missingImg.closest('.error-feedback-region'))).toBe(true);

        // Successful image load removes the controls cleanly.
        missingImg.dispatchEvent(new Event('load'));
        await new Promise(r => setTimeout(r, 20));
        expect(missingImg.closest('.error-feedback-region')).toBeNull();
    });

    test('F-08: Contents omits permanently author-hidden headings while keeping revealable details and collapsed quote headings', async () => {
        const md = [
            '# Top',
            '',
            '<div hidden>',
            '',
            '## HiddenAttr',
            '',
            '</div>',
            '',
            '<div style="display:none">',
            '',
            '## DisplayNone',
            '',
            '</div>',
            '',
            '<div style="visibility:hidden">',
            '',
            '## VisibilityHidden',
            '',
            '</div>',
            '',
            '<details><summary>More</summary>',
            '',
            '## InDetails',
            '',
            '</details>',
            '',
            '> ## InQuote',
            '',
            '# End',
        ].join('\n');

        await window.renderMarkdown(md, {
            context: 'app',
            collapseBlockquotes: true,
            documentGeneration: 'gen-f08',
        });

        const tocLinks = Array.from(document.querySelectorAll<HTMLAnchorElement>('#toc-container a.toc-link'));
        const labels = tocLinks.map(a => a.textContent?.trim());
        expect(labels).toEqual(['Top', 'InDetails', 'InQuote', 'End']);

        // Clicking InDetails opens `<details>` and jumps cleanly.
        const detailsLink = tocLinks.find(a => a.textContent?.trim() === 'InDetails')!;
        detailsLink.click();
        expect(document.querySelector<HTMLDetailsElement>('#markdown-preview details')!.open).toBe(true);

        // Clicking InQuote expands collapsed blockquote.
        const quoteLink = tocLinks.find(a => a.textContent?.trim() === 'InQuote')!;
        quoteLink.click();
        expect(document.querySelector<HTMLElement>('#markdown-preview blockquote')!.getAttribute('data-flux-collapsed')).toBeNull();
    });

    test('F-09 & F-18: image-only paragraphs follow their image across insertions and renderVersion changes, and authored toolbar class names keep unique identity', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const stubRects = () => {
            const kids = Array.from(preview.children) as HTMLElement[];
            kids.forEach((el, idx) => {
                const rect = {
                    top: idx * 100, bottom: idx * 100 + 80, left: 0, right: 400,
                    width: 400, height: 80, x: 0, y: idx * 100, toJSON: () => ({}),
                };
                el.getBoundingClientRect = () => rect;
                el.getClientRects = () => ([rect] as unknown as DOMRectList);
            });
            preview.getBoundingClientRect = () => ({
                top: 0, bottom: 1000, left: 0, right: 400,
                width: 400, height: 1000, x: 0, y: 0, toJSON: () => ({}),
            });
        };

        // F-09: image-only blocks (`![](one.png)` vs `![](two.png)`) and same-alt distinct images!
        await window.renderMarkdown('# Report\n\n![](one.png)\n\n![](two.png)\n\n![same](a.png)\n\n![same](b.png)\n\nEnd', {
            context: 'app', baseUrl: '/tmp/docs', renderVersion: 1, documentGeneration: 'gen-f09-1',
        });
        stubRects();
        const twoP = preview.children[2] as HTMLElement;
        document.elementFromPoint = jest.fn(() => twoP);
        const snapImg = captureReadingState();
        expect(snapImg.hash).not.toBe('811c9dc5');

        const sameBP = preview.children[4] as HTMLElement;
        document.elementFromPoint = jest.fn(() => sameBP);
        const snapSameB = captureReadingState();
        const sameAP = preview.children[3] as HTMLElement;
        document.elementFromPoint = jest.fn(() => sameAP);
        const snapSameA = captureReadingState();
        expect(snapSameA.hash).not.toBe(snapSameB.hash);

        // Insert `![](zero.png)` above and bump `renderVersion` to 2 -> must follow `two.png` (scroll delta +100)!
        await window.renderMarkdown('# Report\n\n![](zero.png)\n\n![](one.png)\n\n![](two.png)\n\n![same](a.png)\n\n![same](b.png)\n\nEnd', {
            context: 'app', baseUrl: '/tmp/docs', renderVersion: 2, documentGeneration: 'gen-f09-2',
        });
        stubRects();
        const scrollBySpy = jest.fn();
        window.scrollBy = scrollBySpy;
        restoreReadingState(snapImg, { skipZoom: true });
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 100 }));

        // F-18: authored `<div class="block-copy-tools">` paragraphs keep distinct fingerprints,
        // while a renderer-owned `.block-copy-tools` toolbar is excluded from the fingerprint.
        await window.renderMarkdown(
            '# Report\n\n<div class="block-copy-tools">First distinct paragraph</div>\n\n<div class="block-copy-tools">Second distinct paragraph</div>',
            { context: 'app', documentGeneration: 'gen-f18-1' }
        );
        stubRects();
        const authored1 = preview.children[1] as HTMLElement;
        const authored2 = preview.children[2] as HTMLElement;
        document.elementFromPoint = jest.fn(() => authored1);
        const h1 = captureReadingState().hash;
        document.elementFromPoint = jest.fn(() => authored2);
        const snap2 = captureReadingState();
        expect(h1).not.toBe('811c9dc5');
        expect(snap2.hash).not.toBe('811c9dc5');
        expect(h1).not.toBe(snap2.hash);

        // Mounting a real renderer-owned `.block-copy-tools` inside authored2 must not change its hash.
        const ownedTools = document.createElement('div');
        ownedTools.className = 'block-copy-tools';
        ownedTools.textContent = 'Copy button text';
        markRendererOwned(ownedTools, 'ui-control');
        authored2.appendChild(ownedTools);
        expect(captureReadingState().hash).toBe(snap2.hash);

        // Prepend a third authored block -> restoration follows `Second` (scroll delta +100).
        await window.renderMarkdown(
            '# Report\n\n<div class="block-copy-tools">Zero paragraph</div>\n\n<div class="block-copy-tools">First distinct paragraph</div>\n\n<div class="block-copy-tools">Second distinct paragraph</div>',
            { context: 'app', documentGeneration: 'gen-f18-2' }
        );
        stubRects();
        scrollBySpy.mockClear();
        restoreReadingState(snap2, { skipZoom: true });
        expect(scrollBySpy).toHaveBeenCalledWith(expect.objectContaining({ top: 100 }));
    });

    test('F-10: line numbering keeps multiline <details> intact as a single disclosure across preview, copy, and HTML export', async () => {
        const md = '<pre class="hljs"><code>Start\n<details><summary>info</summary>line1\nline2\nline3</details>\nend</code></pre>';
        for (const showLineNumbers of [true, false]) {
            await window.renderMarkdown(md, {
                context: 'app',
                showLineNumbers,
                documentGeneration: `gen-f10-${showLineNumbers}`,
            });
            const preview = document.getElementById('markdown-preview')!;
            const detailsEls = preview.querySelectorAll<HTMLDetailsElement>('details');
            expect(detailsEls).toHaveLength(1);
            expect(preview.querySelectorAll('summary')).toHaveLength(1);

            detailsEls[0].open = true;
            const copied = blockPlainText(preview.querySelector('pre')!);
            expect(copied).toContain('line1');
            expect(copied).toContain('line2');
            expect(copied).toContain('line3');

            const pkg = await window.exportHTMLPackage!();
            expect(pkg.status).toBe('ok');
            const matches = pkg.html.match(/<details\b/gi) ?? [];
            expect(matches).toHaveLength(1);
        }
    });

    test('F-11: Copy as Markdown protects literal emoji shortcodes and typographer triggers on partial selection', async () => {
        const preview = document.getElementById('markdown-preview')!;
        for (const [src, targetText] of [
            ['prefix \\:rocket\\: suffix', ':rocket:'],
            ['prefix &#40;c&#41; suffix', '(c)'],
            ['prefix \\.\\.\\. suffix', '...'],
        ] as const) {
            await window.renderMarkdown(src, { context: 'app', documentGeneration: `gen-f11-${targetText}` });
            const p = preview.querySelector('p')!;
            expect(p.textContent).toBe(`prefix ${targetText} suffix`);
            const textNode = p.firstChild as Text;
            const idx = textNode.data.indexOf(targetText);
            expect(idx).toBeGreaterThanOrEqual(0);
            const r = document.createRange();
            r.setStart(textNode, idx);
            r.setEnd(textNode, idx + targetText.length);
            const copiedMd = selectedContent(preview, r, 'markdown')!;

            await window.renderMarkdown(copiedMd, { context: 'app', documentGeneration: `gen-f11-roundtrip-${targetText}` });
            expect(preview.querySelector('p')?.textContent).toBe(targetText);
        }

        // Control: actual rendered emoji stays an emoji and inline code stays literal.
        await window.renderMarkdown('Hi :rocket: and `:rocket:`', { context: 'app', documentGeneration: 'gen-f11-ctrl' });
        const pCtrl = preview.querySelector('p')!;
        expect(pCtrl.textContent).toContain('🚀');
        const fullRange = document.createRange();
        fullRange.selectNodeContents(pCtrl);
        expect(selectedContent(preview, fullRange, 'markdown')).toBe('Hi :rocket: and `:rocket:`');
    });

    test('F-12: links at the start of a blockquote stay interactive links rather than GitHub alert headings', async () => {
        const preview = document.getElementById('markdown-preview')!;

        await window.renderMarkdown('> [!NOTE](https://example.org/note)\n> document', {
            context: 'app',
            documentGeneration: 'gen-f12-inline',
        });
        expect(preview.querySelector('.markdown-alert')).toBeNull();
        expect(preview.querySelector('blockquote')).not.toBeNull();
        const inlineLink = preview.querySelector<HTMLAnchorElement>('blockquote a')!;
        expect(inlineLink).not.toBeNull();
        expect(inlineLink.textContent).toBe('!NOTE');
        expect(inlineLink.getAttribute('href')).toBe('https://example.org/note');

        await window.renderMarkdown('> [!TIP][id]\n> document\n\n[id]: https://example.org/tip', {
            context: 'app',
            documentGeneration: 'gen-f12-ref',
        });
        expect(preview.querySelector('.markdown-alert')).toBeNull();
        const refLink = preview.querySelector<HTMLAnchorElement>('blockquote a')!;
        expect(refLink).not.toBeNull();
        expect(refLink.textContent).toBe('!TIP');
        expect(refLink.getAttribute('href')).toBe('https://example.org/tip');

        // Positive controls: genuine alerts (standalone and custom title) still render as alerts!
        await window.renderMarkdown('> [!NOTE]\n> body\n\n> [!TIP] Custom\n> body2', {
            context: 'app',
            documentGeneration: 'gen-f12-alerts',
        });
        const alerts = preview.querySelectorAll('.markdown-alert');
        expect(alerts).toHaveLength(2);
        expect(alerts[0].querySelector('.markdown-alert-title')?.textContent?.trim()).toBe('Note');
        expect(alerts[1].querySelector('.markdown-alert-title')?.textContent?.trim()).toBe('Custom');
    });

    test('F-13: Vega signal-driven dark background receives readable light text defaults before and after theme refresh while honoring explicit fill', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const signalSpec = JSON.stringify({
            background: { signal: 'pageBg' },
            signals: [{ name: 'pageBg', value: '#000000' }],
            width: 120,
            height: 60,
            marks: [{ type: 'text', encode: { enter: { text: { value: 'TOTAL' }, x: { value: 10 }, y: { value: 20 } } } }],
        });
        const literalSpec = JSON.stringify({
            background: '#000000',
            width: 120,
            height: 60,
            marks: [{ type: 'text', encode: { enter: { text: { value: 'TOTAL' }, x: { value: 10 }, y: { value: 20 } } } }],
        });
        const explicitFillSpec = JSON.stringify({
            background: { signal: 'pageBg' },
            signals: [{ name: 'pageBg', value: '#000000' }],
            width: 120,
            height: 60,
            marks: [{ type: 'text', encode: { enter: { text: { value: 'FIXED' }, fill: { value: '#ff00aa' }, x: { value: 10 }, y: { value: 20 } } } }],
        });

        const vegaMod = await import('vega');
        const parseMock = vegaMod.parse as unknown as jest.Mock;
        const origParseImpl = parseMock.getMockImplementation();
        const capturedSpecs: Array<Record<string, unknown>> = [];
        parseMock.mockImplementation((spec: Record<string, unknown>) => {
            capturedSpecs.push(JSON.parse(JSON.stringify(spec)));
            return origParseImpl ? origParseImpl(spec) : spec;
        });

        try {
            await window.renderMarkdown(
                `\`\`\`vega\n${signalSpec}\n\`\`\`\n\n\`\`\`vega\n${literalSpec}\n\`\`\`\n\n\`\`\`vega\n${explicitFillSpec}\n\`\`\``,
                { context: 'app', theme: 'light', documentGeneration: 'gen-f13' }
            );

            expect(preview.querySelectorAll('.vega-diagram')).toHaveLength(3);
            expect(capturedSpecs).toHaveLength(3);
            const textFill = (s: Record<string, unknown>) =>
                ((s.config as Record<string, Record<string, unknown>> | undefined)?.text?.fill as string | undefined)?.toLowerCase();
            const explicitMarkFill = (s: Record<string, unknown>) =>
                (((s.marks as Array<Record<string, Record<string, Record<string, Record<string, unknown>>>>>)?.[0]?.encode?.enter?.fill?.value) as string | undefined)?.toLowerCase();

            expect(textFill(capturedSpecs[0])).toBe('#e6edf3');
            expect(textFill(capturedSpecs[0])).toBe(textFill(capturedSpecs[1]));
            expect(explicitMarkFill(capturedSpecs[2])).toBe('#ff00aa');

            capturedSpecs.length = 0;
            window.updateTheme('dark');
            await new Promise(r => setTimeout(r, 80));
            await expect(window.prepareExport()).resolves.toEqual({ status: 'ready' });
            expect(capturedSpecs).toHaveLength(3);
            expect(textFill(capturedSpecs[0])).toBe('#e6edf3');
            expect(textFill(capturedSpecs[0])).toBe(textFill(capturedSpecs[1]));
            expect(explicitMarkFill(capturedSpecs[2])).toBe('#ff00aa');
        } finally {
            if (origParseImpl) parseMock.mockImplementation(origParseImpl);
            else parseMock.mockReset();
        }
    });

    test('F-14: chained Typst scripts, adjacent ellipses, and unquoted Unicode escapes transpile identically while malformed inputs fail visibly', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const pairs: Array<[string, string]> = [
            ['x^2^3', 'x^(2^3)'],
            ['a_b_c', 'a_(b_c)'],
            ['a...b', 'a ... b'],
            ['\\u{03B1} + 1', 'α + 1'],
        ];
        for (const [compact, canonical] of pairs) {
            await window.renderMarkdown(`\`\`\`typst\n${compact}\n\`\`\``, {
                context: 'quicklook',
                documentGeneration: `gen-f14-a-${compact}`,
            });
            expect(preview.querySelector('.typst-error')).toBeNull();
            expect(await window.prepareExport()).toEqual({ status: 'ready' });
            const compactMml = preview.querySelector('mjx-assistive-mml')?.innerHTML.replace(/\s+/g, '') ?? '';

            await window.renderMarkdown(`\`\`\`typst\n${canonical}\n\`\`\``, {
                context: 'quicklook',
                documentGeneration: `gen-f14-b-${canonical}`,
            });
            expect(preview.querySelector('.typst-error')).toBeNull();
            const canonicalMml = preview.querySelector('mjx-assistive-mml')?.innerHTML.replace(/\s+/g, '') ?? '';
            expect(compactMml).toBe(canonicalMml);
        }

        // Negative controls: invalid Unicode scalar and incomplete scripts must fail cleanly.
        for (const bad of ['\\u{110000} + 1', '\\u{D800} + 1', '\\u{ZZZZ} + 1', 'x^', 'a__b']) {
            expect(() => transpileTypstToLatex(bad)).toThrow(/Typst syntax error/i);
        }
    });

    test('F-16: Follow punctuation append preserves RTL direction identically across prefix reuse and fresh renders', async () => {
        const preview = document.getElementById('markdown-preview')!;
        const baseDoc = '![<strong>مرحبا</strong>](img.png)\n\nEnglish';

        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-f16',
            documentGeneration: 'g1',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
        window.setQuickLookFollow(true);
        await window.renderMarkdown(baseDoc, {
            context: 'quicklook',
            followFile: true,
            documentId: 'doc-f16',
            documentGeneration: 'g2',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
        const firstPBefore = preview.querySelector('p');

        const appendedDoc = `${baseDoc}!`;
        // R45 F-13: Send the native suffix-only payload with matching `documentGeneration: 'g2'`
        // and verify incremental reuse actually accepted the append rather than rejecting it.
        const followResult = await window.renderMarkdown('!', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: baseDoc.length,
            documentId: 'doc-f16',
            documentGeneration: 'g2',
        });
        expect(followResult && 'needsFullRender' in followResult && followResult.needsFullRender).toBeFalsy();
        expect(followResult && 'paused' in followResult && followResult.paused).toBeFalsy();
        const paragraphs = preview.querySelectorAll('p');
        expect(paragraphs).toHaveLength(2);
        expect(paragraphs[0]).toBe(firstPBefore);
        expect(paragraphs[1].textContent).toBe('English!');
        expect(preview.getAttribute('dir')).toBe('rtl');
        const pkgFollow = await window.exportHTMLPackage!();
        expect(pkgFollow.status).toBe('ok');

        // Negative control: mismatched generation must reject incremental append without mutating DOM.
        const mismatchedResult = await window.renderMarkdown('?', {
            context: 'quicklook',
            followFile: true,
            followAppendBase: appendedDoc.length,
            documentId: 'doc-f16',
            documentGeneration: 'g3',
        });
        expect(mismatchedResult).toEqual({ needsFullRender: true });
        expect(preview.querySelectorAll('p')[1].textContent).toBe('English!');

        // Fresh render of identical final text must match identically.
        window.setQuickLookFollow(false);
        await window.renderMarkdown(appendedDoc, {
            context: 'quicklook',
            documentId: 'doc-f16-fresh',
            documentGeneration: 'g4',
        });
        expect(preview.getAttribute('dir')).toBe('rtl');
        const pkgFresh = await window.exportHTMLPackage!();
        expect(pkgFresh.status).toBe('ok');
        expect(pkgFollow.html.includes('dir="rtl"')).toBe(pkgFresh.html.includes('dir="rtl"'));

        // Control: RTL UI with LTR prose keeps explicit dir="ltr".
        window.__fluxLang = 'ar';
        await window.renderMarkdown('![<strong>Hello</strong>](img.png)\n\nWorld', {
            context: 'quicklook',
            uiLanguage: 'ar',
            documentId: 'doc-f16-ar',
            documentGeneration: 'g5',
        });
        expect(preview.getAttribute('dir')).toBe('ltr');
    });

    test('F-17: inline MathML inside image alt descriptions keeps its visible text or authored alttext', async () => {
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown(
            [
                '![Area <math><mi>x</mi></math> square](img1.png)',
                '',
                '![Formula <math alttext="x squared"><msup><mi>x</mi><mn>2</mn></msup></math> end](img2.png)',
                '',
                '![Area $x$ square](img3.png)',
            ].join('\n'),
            { context: 'app', baseUrl: '/tmp/docs', documentGeneration: 'gen-f17' }
        );
        const imgs = Array.from(preview.querySelectorAll<HTMLImageElement>('img'));
        expect(imgs).toHaveLength(3);
        expect(imgs[0].getAttribute('alt')).toBe('Area x square');
        expect(imgs[1].getAttribute('alt')).toBe('Formula x squared end');
        expect(imgs[2].getAttribute('alt')).toBe('Area $x$ square');

        imgs.forEach(img => {
            Object.defineProperty(img, 'complete', { configurable: true, value: true });
            Object.defineProperty(img, 'naturalWidth', { configurable: true, value: 10 });
        });
        const pkg = await window.exportHTMLPackage!();
        expect(pkg.status).toBe('ok');
        expect(pkg.html).toContain('alt="Area x square"');
        expect(pkg.html).toContain('alt="Formula x squared end"');
        await flushMicrotasks();
    });
});
