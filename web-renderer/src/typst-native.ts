import mathFontUrl from './assets/typst/NewCMMath-Regular.otf?url';
import textFontUrl from './assets/typst/NewCM10-Regular.otf?url';
import compilerWasmUrl from '@myriaddreamin/typst-ts-web-compiler/wasm?url';
import rendererWasmUrl from '@myriaddreamin/typst-ts-renderer/wasm?url';
import { sanitizeDiagramHTML } from './safe-html';

type TypstInstance = InstanceType<typeof import('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs').TypstSnippet>;
let typstInitPromise: Promise<TypstInstance> | null = null;
let nativeQueue: Promise<unknown> = Promise.resolve();

async function getTypstInstance(): Promise<TypstInstance> {
    if (!typstInitPromise) {
        typstInitPromise = (async () => {
            const { TypstSnippet } = await import(
                '@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs'
            );
            const $typst = new TypstSnippet();
            $typst.use(TypstSnippet.disableDefaultFontAssets(), TypstSnippet.preloadFonts([mathFontUrl, textFontUrl]));
            $typst.setCompilerInitOptions({ getModule: () => compilerWasmUrl });
            $typst.setRendererInitOptions({ getModule: () => rendererWasmUrl });
            return $typst;
        })().catch(error => { typstInitPromise = null; throw error; });
    }
    return typstInitPromise;
}

/**
 * Render a Typst math block natively to sanitized SVG via WASM.
 * Used only in Host App context where full fidelity is desired.
 */
export async function renderTypstViaNative(
    typstCode: string
): Promise<string> {
    const operation = nativeQueue.then(async () => {
        try {
            const $typst = await getTypstInstance();
            const mainContent = `#set page(width: auto, height: auto, margin: 0pt)\n$ ${typstCode} $`;
            const svg = await $typst.svg({ mainContent });
            // Typst includes a global `svg { fill: none }` stylesheet and an
            // invisible HTML selection layer. Keep this static SVG independent
            // of other diagrams; scoped glyph rules live in typst.css.
            const template = document.createElement('template');
            template.innerHTML = svg;
            const graphicElement = template.content.querySelector('svg');
            if (!graphicElement) throw new Error('Typst returned no SVG');
            graphicElement.querySelectorAll('style, foreignObject').forEach(node => node.remove());
            // Typst's default text size is 11pt; match the surrounding document
            // font instead of treating its point dimensions as fixed CSS pixels.
            const width = Number(graphicElement.getAttribute('data-width') || graphicElement.getAttribute('width'));
            if (Number.isFinite(width) && width > 0) graphicElement.style.width = `${width / 11}em`;
            const graphic = sanitizeDiagramHTML(graphicElement.outerHTML);
            return `<div class="typst-math-block typst-native">${graphic}</div>`;
        } catch (error) {
            typstInitPromise = null;
            throw error;
        }
    });
    nativeQueue = operation.catch((): void => {});
    return operation;
}
