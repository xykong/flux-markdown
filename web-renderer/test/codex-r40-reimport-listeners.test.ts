/**
 * Dedicated isolated Jest file for R40 F-15 (re-importing renderer entry across module resets)
 * so resetModules() never replaces window globals shared with another suite (R41 F-13).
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
    window.scrollTo = jest.fn() as unknown as typeof window.scrollTo;
    window.scrollBy = jest.fn() as unknown as typeof window.scrollBy;
    Element.prototype.scrollIntoView = jest.fn();
}

test('F-15: Re-importing renderer entry across module resets never accumulates duplicate document click handlers', async () => {
    const linkSpy = jest.fn();
    for (let i = 0; i < 3; i++) {
        jest.resetModules();
        buildShellDOM();
        window.webkit = {
            messageHandlers: {
                logger: { postMessage: jest.fn() },
                linkClicked: { postMessage: linkSpy },
            },
        };
        await import('../src/index');
    }
    await window.renderMarkdown('[Example](https://example.org)', { context: 'app' });
    const link = document.querySelector<HTMLAnchorElement>('#markdown-preview a')!;
    linkSpy.mockClear();
    link.click();
    expect(linkSpy).toHaveBeenCalledTimes(1);
    expect(linkSpy).toHaveBeenCalledWith('https://example.org');
});

test('R43 F-18: Re-evaluating entry module on the same DOM aborts outgoing progressive render and disposes shell UI', async () => {
    jest.resetModules();
    buildShellDOM();
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
        },
    };
    await import('../src/index');

    const longOldDoc = `${'A'.repeat(25_000)}\n\nOLDTAIL`;
    const oldPromise = window.renderMarkdown(longOldDoc, { context: 'app', progressive: true });
    expect(window.lastRenderStatus().status).toBe('pending');

    // Re-evaluate the entry module against the SAME live DOM without rebuilding document.body!
    jest.resetModules();
    await import('../src/index');

    const newPromise = window.renderMarkdown('# Fresh\n\n> Quoted\n\nB', { context: 'app', progressive: true });
    await Promise.all([oldPromise, newPromise]);

    const preview = document.getElementById('markdown-preview')!;
    expect(preview.textContent).toContain('Fresh');
    expect(preview.textContent).toContain('B');
    expect(preview.textContent).not.toContain('OLDTAIL');
    expect(document.querySelectorAll('#search-container .search-toolbar')).toHaveLength(1);
    expect(document.querySelectorAll('#collapse-btn-container .blockquote-collapse-toggle')).toHaveLength(1);
    expect(document.querySelectorAll('#help-overlay')).toHaveLength(1);
    expect(document.querySelectorAll('#toc-container .toc-nav')).toHaveLength(1);
    expect(document.querySelector('#toc-container .toc-nav')?.textContent).toContain('Fresh');
});
