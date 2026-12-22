import * as fs from 'fs';
import * as path from 'path';

const htmlTemplate = fs.readFileSync(path.join(__dirname, '../index.html'), 'utf8');

function mountIndexHTML(): void {
    document.open();
    document.write(htmlTemplate);
    document.close();
}

describe('Round 5 Codex Web Renderer Integration Regressions (W5-02, W5-03, W5-08, W5-13, W5-15, W5-24)', () => {
    beforeEach(() => {
        jest.resetModules();
        mountIndexHTML();
        window.scrollTo = jest.fn();
        window.scrollBy = jest.fn();
        Element.prototype.scrollIntoView = jest.fn();
        if (typeof Range !== 'undefined' && !Range.prototype.getClientRects) {
            Range.prototype.getClientRects = (() => [] as unknown as DOMRectList);
        }
    });

    afterEach(() => {
        delete (window as unknown as Record<string, unknown>).webkit;
        jest.restoreAllMocks();
    });

    test('W5-02 & W5-03: theme change during Follow selection wait re-renders all diagrams, and partial refresh failure keeps old batch + blocks export', async () => {
        let renderCount = 0;
        let failSecondRender = false;
        const initializedThemes: string[] = [];
        jest.doMock('mermaid', () => ({
            __esModule: true,
            default: {
                initialize: (cfg: { theme: string }) => { initializedThemes.push(cfg.theme); },
                render: async (id: string, code: string) => {
                    renderCount++;
                    const theme = initializedThemes[initializedThemes.length - 1] || 'default';
                    if (failSecondRender && code.includes('Second')) {
                        throw new Error('simulated second diagram theme refresh failure');
                    }
                    return { svg: `<svg id="${id}" data-theme-fill="${theme === 'dark' ? '#1f2020' : '#ECECFF'}" viewBox="0 0 100 40"><text>${code}</text></svg>` };
                },
            },
        }));

        await import('../src/index');
        const preview = document.getElementById('markdown-preview')!;

        // 1. W5-02: Follow mode in light theme -> select text -> start append -> switch theme to dark -> clear selection!
        window.setQuickLookFollow(true);
        await window.renderMarkdown('```mermaid\ngraph TD\nFirst\n```\n\nTail line\n', {
            context: 'quicklook',
            theme: 'default',
            followFile: true,
            documentId: 'doc-w5-02',
            documentGeneration: 'g1',
        });
        expect(preview.querySelectorAll('.mermaid svg[data-theme-fill="#ECECFF"]').length).toBe(1);

        // Select text so second render pauses in waitForSafeCommit.
        const textNode = preview.querySelector('p')!.firstChild!;
        const range = document.createRange();
        range.setStart(textNode, 0);
        range.setEnd(textNode, 4);
        window.getSelection()?.removeAllRanges();
        window.getSelection()?.addRange(range);

        const appendPromise = window.renderMarkdown('```mermaid\ngraph TD\nFirst\n```\n\nTail line\n\n```mermaid\ngraph TD\nSecond\n```\n', {
            context: 'quicklook',
            theme: 'default',
            followFile: true,
            documentId: 'doc-w5-02',
            documentGeneration: 'g2',
        });
        await new Promise(r => setTimeout(r, 20));
        window.updateTheme('dark');
        window.getSelection()?.removeAllRanges();
        await appendPromise;

        // BOTH diagrams must be dark (#1f2020), NEVER mixed light + dark!
        const svgs = Array.from(preview.querySelectorAll('.mermaid svg'));
        expect(svgs.length).toBe(2);
        expect(svgs.every(s => s.getAttribute('data-theme-fill') === '#1f2020')).toBe(true);

        // 2. W5-03: Now switch back to light while failing ONLY the second diagram ->
        //    NEITHER diagram may be replaced (stay all dark), error notice appears, and prepareExport() blocks!
        const firstIdBefore = svgs[0].id;
        const secondIdBefore = svgs[1].id;
        failSecondRender = true;
        window.updateTheme('default');
        const prep = await window.prepareExport();
        expect(prep.status).toBe('diagram');
        expect((prep as { engine?: string }).engine).toBe('mermaid');
        const svgsAfter = Array.from(preview.querySelectorAll('.mermaid svg'));
        expect(svgsAfter[0].id).toBe(firstIdBefore);
        expect(svgsAfter[1].id).toBe(secondIdBefore);
        expect(svgsAfter.every(s => s.getAttribute('data-theme-fill') === '#1f2020')).toBe(true);
        expect(renderCount).toBeGreaterThan(0);
    });

    test('W5-08: Quick Look same-document reload with setFeedbackGeneration preserves selection copy while waiting for selection', async () => {
        await import('../src/index');
        const preview = document.getElementById('markdown-preview')!;
        await window.renderMarkdown('Select this word\n\n```js\nconst a = 1;\n```\n', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
            documentId: 'doc-w5-08',
            documentGeneration: 'gen-1',
        });
        expect(typeof window.copyQuickLookSelection).toBe('function');
        expect(preview.querySelectorAll('.block-copy-tools').length).toBeGreaterThan(0);

        // User selects text in paragraph.
        const pText = preview.querySelector('p')!.firstChild!;
        const range = document.createRange();
        range.setStart(pText, 0);
        range.setEnd(pText, 6);
        window.getSelection()?.removeAllRanges();
        window.getSelection()?.addRange(range);

        // Native full reload calls setFeedbackGeneration BEFORE renderMarkdown.
        window.setFeedbackGeneration('gen-2');
        const pendingRender = window.renderMarkdown('Select this word updated\n\n```js\nconst a = 2;\n```\n', {
            context: 'quicklook',
            selectionCopy: true,
            showCopyButtons: true,
            documentId: 'doc-w5-08',
            documentGeneration: 'gen-2',
        });

        await new Promise(r => setTimeout(r, 65));
        // Selection copy entry point and block copy tools MUST STILL be alive during wait!
        expect(typeof window.copyQuickLookSelection).toBe('function');
        expect(preview.querySelectorAll('.block-copy-tools').length).toBeGreaterThan(0);

        // Clear selection so reload commits cleanly under gen-2.
        window.getSelection()?.removeAllRanges();
        await pendingRender;
        expect(preview.textContent).toContain('updated');
        expect(typeof window.copyQuickLookSelection).toBe('function');
    });

    test('W5-13: Typst module import failure replaces loading placeholder with localized error and expandable source in all 6 languages', async () => {
        jest.doMock('../src/typst-renderer', () => {
            throw new Error('simulated missing typst-renderer module');
        });
        await import('../src/index');
        const preview = document.getElementById('markdown-preview')!;

        for (const lang of ['en', 'zh', 'de', 'fr', 'es', 'ar']) {
            await window.renderMarkdown('```typst\na/b\n```\n', {
                context: 'app',
                enableTypst: true,
                uiLanguage: lang,
                documentId: `doc-typst-${lang}`,
                documentGeneration: `gen-typst-${lang}`,
            });
            expect(preview.querySelector('.typst-loading')).toBeNull();
            expect(preview.querySelector('.typst-error.module-load-error')).not.toBeNull();
            expect(preview.querySelector('.typst-error-source')?.textContent).toContain('a/b');
            const prep = await window.prepareExport();
            expect(prep).toEqual({ status: 'diagram', engine: 'typst' });
        }
    });

    test('W5-15 & W5-24: same-document re-render preserves active search match index and empty # link scrolls to top', async () => {
        await import('../src/index');
        const preview = document.getElementById('markdown-preview')!;

        // 1. W5-15: Search 'aa', move to 2/3, re-render same document with appended paragraph -> stays 2/3!
        await window.renderMarkdown('aa one\n\naa two\n\naa three\n', {
            context: 'app',
            documentId: 'doc-w5-15',
            documentGeneration: 'gs1',
        });
        document.dispatchEvent(new KeyboardEvent('keydown', { key: 'f', metaKey: true, bubbles: true, cancelable: true }));
        const input = document.querySelector<HTMLInputElement>('#search-container .search-input')!;
        input.value = 'aa';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await new Promise(r => setTimeout(r, 180));
        const nextBtn = Array.from(document.querySelectorAll<HTMLButtonElement>('#search-container button')).find(b => b.textContent === '↓')!;
        nextBtn.click();
        const counter = document.querySelector<HTMLElement>('#search-container .search-match-counter')!;
        expect(counter.textContent).toBe('2/3');

        await window.renderMarkdown('aa one\n\naa two\n\naa three\n\nplain tail\n', {
            context: 'app',
            documentId: 'doc-w5-15',
            documentGeneration: 'gs2',
        });
        expect(counter.textContent).toBe('2/3');

        // 2. W5-24: Clicking `[Back to top](#)` scrolls to top (0) and records reading jump!
        await window.renderMarkdown('# Top\n\n[Back to top](#)\n', {
            context: 'app',
            documentId: 'doc-w5-24',
            documentGeneration: 'gt1',
        });
        Object.defineProperty(window, 'scrollY', { value: 300, configurable: true });
        (window.scrollTo as jest.Mock).mockClear();
        const link = preview.querySelector<HTMLAnchorElement>('a[href="#"]')!;
        link.click();
        expect(window.scrollTo).toHaveBeenCalledWith(expect.objectContaining({ top: 0 }));
    });
});
