/**
 * Dedicated isolated Jest file for W9-28 (idle renderer export gating) so
 * module isolation never replaces window globals shared by sibling suites (R41 F-13).
 */
import { TextEncoder, TextDecoder } from 'util';
if (typeof globalThis.TextEncoder === 'undefined') {
    Object.assign(globalThis, { TextEncoder, TextDecoder });
}

function setupShell(): HTMLElement {
    document.body.innerHTML = `
        <div id="reading-controls">
            <div id="reading-toolbar">
                <div id="reading-status"></div>
                <div id="toc-button-container"></div>
                <div id="collapse-btn-container"></div>
            </div>
        </div>
        <div id="reading-layout">
            <div id="toc-container"></div>
            <div id="markdown-preview" class="markdown-body"></div>
        </div>
        <div id="search-container"></div>
        <div id="zoom-feedback"></div>
    `;
    window.webkit = {
        messageHandlers: {
            logger: { postMessage: jest.fn() },
            linkClicked: { postMessage: jest.fn() },
            errorFeedback: { postMessage: jest.fn() },
            domCommitted: { postMessage: jest.fn() },
            readingJourney: { postMessage: jest.fn() },
            blockCopy: { postMessage: jest.fn() },
            selectionCopy: { postMessage: jest.fn() },
        },
    };
    window.__fluxLang = 'en';
    return document.getElementById('markdown-preview')!;
}

test('W9-28: idle and invalidated renderer reject prepareExport, while rendered blank document succeeds', async () => {
    await jest.isolateModulesAsync(async () => {
        setupShell();
        await import('../src/index');
        expect(window.lastRenderStatus().status).toBe('idle');
        expect(window.lastRenderStatus().generation).toBe(0);
        await expect(window.prepareExport()).rejects.toThrow('did not complete');
        const pkgIdle = await window.exportHTMLPackage();
        expect(pkgIdle.status).toBe('failed');
        expect(pkgIdle.error).toBe('render-not-completed');
    });

    jest.resetModules();
    setupShell();
    await import('../src/index');
    window.resetDocumentSurface();
    await expect(window.prepareExport()).rejects.toThrow();

    await window.renderMarkdown('');
    expect(await window.prepareExport()).toEqual({ status: 'ready' });
    const pkgAfter = await window.exportHTMLPackage();
    expect(pkgAfter.status).toBe('ok');
});
