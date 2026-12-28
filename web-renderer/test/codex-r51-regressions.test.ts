/**
 * @jest-environment jsdom
 */
import {
    clearBundledFontCacheForTesting,
    exportDocumentHTMLPackage,
    setExportResourceTimeoutForTesting,
} from '../src/html-export';

describe('Web renderer audit regressions (76f95710)', () => {
    const originalFetch = globalThis.fetch;

    beforeEach(() => {
        document.head.innerHTML = '';
        document.body.innerHTML = '<div id="markdown-preview"></div>';
        clearBundledFontCacheForTesting();
        setExportResourceTimeoutForTesting(60);
    });

    afterEach(() => {
        globalThis.fetch = originalFetch;
        clearBundledFontCacheForTesting();
        setExportResourceTimeoutForTesting(null);
        jest.restoreAllMocks();
    });

    test('F-01: Stalled response.arrayBuffer() during blob image or KaTeX font export settles with timeout error and aborts', async () => {
        const preview = document.getElementById('markdown-preview')!;

        // 1) Blob image whose fetch() resolves headers immediately but arrayBuffer() stalls indefinitely.
        preview.innerHTML = '<p><img src="blob:https://example.test/stalled-image"></p>';
        let blobSignal: AbortSignal | undefined;
        globalThis.fetch = jest.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
            blobSignal = init?.signal ?? undefined;
            return {
                ok: true,
                headers: { get: (k: string) => (k.toLowerCase() === 'content-type' ? 'image/png' : null) },
                arrayBuffer: () => new Promise<ArrayBuffer>(() => {
                    // Intentionally never settles.
                }),
            } as unknown as Response;
        }) as typeof fetch;

        const blobPkg = await exportDocumentHTMLPackage();
        expect(blobPkg.status).toBe('failed');
        expect(blobPkg.error).toBe('blob-image-timeout');
        expect(blobSignal?.aborted).toBe(true);

        // 2) Bundled KaTeX WOFF2 font whose fetch() resolves headers immediately but arrayBuffer() stalls indefinitely.
        const style = document.createElement('style');
        style.textContent = '@font-face { font-family: "KaTeX_Main"; src: url("/assets/KaTeX_Main-Regular.woff2") format("woff2"); }';
        document.head.appendChild(style);
        preview.innerHTML = '<span class="katex">x</span>';

        let fontSignal: AbortSignal | undefined;
        globalThis.fetch = jest.fn(async (_input: RequestInfo | URL, init?: RequestInit) => {
            fontSignal = init?.signal ?? undefined;
            return {
                ok: true,
                headers: { get: () => 'font/woff2' },
                arrayBuffer: () => new Promise<ArrayBuffer>(() => {
                    // Intentionally never settles.
                }),
            } as unknown as Response;
        }) as typeof fetch;

        const fontPkg = await exportDocumentHTMLPackage();
        expect(fontPkg.status).toBe('failed');
        expect(fontPkg.error).toBe('font-load-timeout');
        expect(fontSignal?.aborted).toBe(true);

        // 3) Positive control: healthy font body completes and inlines WOFF2 cleanly within deadline.
        const fakeWoff2 = new Uint8Array([0x77, 0x4f, 0x46, 0x32, 0x00, 0x01, 0x02, 0x03]).buffer;
        globalThis.fetch = jest.fn(async () => ({
            ok: true,
            headers: { get: () => 'font/woff2' },
            arrayBuffer: async () => fakeWoff2,
        } as unknown as Response)) as typeof fetch;

        const okPkg = await exportDocumentHTMLPackage();
        expect(okPkg.status).toBe('ok');
        expect(okPkg.html).toContain('data:font/woff2;base64,');
    });
});
