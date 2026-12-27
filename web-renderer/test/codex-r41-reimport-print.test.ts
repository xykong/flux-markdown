/**
 * Dedicated isolated Jest file for R41 F-12: re-importing the renderer entry on the same
 * Document disposes prior print and selection listeners and undoes active print mutations
 * before relinquishing ownership.
 */
function buildShellDOM(): void {
    document.head.innerHTML = '';
    document.body.innerHTML = `
        <div id="loading-status">Loading...</div>
        <div id="reading-controls" hidden>
            <div id="reading-toolbar" role="group">
                <div id="reading-status" hidden></div>
                <div id="collapse-btn-container" hidden></div>
                <div id="toc-toggle-container"></div>
            </div>
        </div>
        <div id="search-container" style="display:none"></div>
        <div id="reading-layout">
            <article id="markdown-preview" class="markdown-body"></article>
            <aside id="toc-container"></aside>
        </div>
        <div id="link-status-bar"></div>
    `;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
        },
    };
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
    Element.prototype.scrollIntoView = jest.fn();
}

describe('R41 F-12: Re-imported print and selection listeners', () => {
    test('re-importing renderer does not let previous print listeners overwrite later source view or selection', async () => {
        jest.resetModules();
        buildShellDOM();
        await import('../src/index');
        await window.renderSource('Source A line 1\nSource A line 2', 'light', undefined, {
            context: 'app',
            documentId: 'doc-a',
            documentGeneration: 'gen-a',
            showLineNumbers: true,
        });

        // Re-import renderer entry on the same Document and render Source B.
        jest.resetModules();
        buildShellDOM();
        await import('../src/index');
        await window.renderSource('Source B line 1\nSource B line 2', 'light', undefined, {
            context: 'app',
            documentId: 'doc-b',
            documentGeneration: 'gen-b',
            showLineNumbers: true,
        });

        const preview = document.getElementById('markdown-preview')!;
        const rowsBefore = Array.from(preview.querySelectorAll('.source-diff-line'));
        expect(rowsBefore.length).toBeGreaterThanOrEqual(2);
        const firstTextNode = rowsBefore[0].firstChild;
        expect(firstTextNode).toBeTruthy();

        const sel = window.getSelection()!;
        const range = document.createRange();
        range.setStart(firstTextNode!, 0);
        range.setEnd(firstTextNode!, 8);
        sel.removeAllRanges();
        sel.addRange(range);

        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));

        const rowsAfter = Array.from(preview.querySelectorAll('.source-diff-line'));
        expect(rowsAfter).toHaveLength(rowsBefore.length);
        expect(rowsAfter[0]).toBe(rowsBefore[0]);
        expect(preview.textContent).toContain('Source B line 1');
        expect(preview.textContent).not.toContain('Source A line 1');
        expect(window.getSelection()?.toString()).toBe('Source B');
        expect(window.lastRenderStatus().status).toBe('completed');
    });

    test('re-importing while a print session is active restores active print mutations before relinquishing ownership', async () => {
        jest.resetModules();
        buildShellDOM();
        await import('../src/index');
        await window.renderSource('Active print A', 'light', undefined, {
            context: 'app',
            documentId: 'doc-print-a',
            documentGeneration: 'gen-print-a',
            showLineNumbers: true,
        });
        const preview = document.getElementById('markdown-preview')!;
        window.dispatchEvent(new Event('beforeprint'));
        expect(preview.querySelectorAll('.source-diff-line')).toHaveLength(0);

        // Re-import WITHOUT dispatching afterprint first: prior instance must restore its
        // print mutations before disposing listeners.
        jest.resetModules();
        await import('../src/index');
        expect(preview.querySelectorAll('.source-diff-line').length).toBeGreaterThan(0);
        expect(preview.textContent).toContain('Active print A');

        // Rendering Source B and printing must remain completely isolated to Source B.
        await window.renderSource('Fresh B after interrupted print', 'light', undefined, {
            context: 'app',
            documentId: 'doc-print-b',
            documentGeneration: 'gen-print-b',
            showLineNumbers: true,
        });
        const bRows = Array.from(preview.querySelectorAll('.source-diff-line'));
        window.dispatchEvent(new Event('beforeprint'));
        window.dispatchEvent(new Event('afterprint'));
        expect(Array.from(preview.querySelectorAll('.source-diff-line'))[0]).toBe(bRows[0]);
        expect(preview.textContent).toContain('Fresh B after interrupted print');
        expect(preview.textContent).not.toContain('Active print A');
    });
});
