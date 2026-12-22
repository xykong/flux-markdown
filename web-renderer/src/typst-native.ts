import mathFontUrl from './assets/typst/NewCMMath-Regular.otf?url';
import textFontUrl from './assets/typst/NewCM10-Regular.otf?url';
import compilerWasmUrl from '@myriaddreamin/typst-ts-web-compiler/wasm?url';
import rendererWasmUrl from '@myriaddreamin/typst-ts-renderer/wasm?url';
import { sanitizeDiagramHTML } from './safe-html';

type TypstInstance = InstanceType<typeof import('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs').TypstSnippet>;
let typstInitPromise: Promise<TypstInstance> | null = null;
let nativeRuntimeReady = false;
let nativeQueue: Promise<unknown> = Promise.resolve();

/**
 * Distinct error for Typst compiler diagnostics so callers NEVER silently fall back to
 * lossy tex2typst transpilation when the Typst compiler explicitly rejected the source (W6-03).
 */
export class TypstCompileError extends Error {
    constructor(message: string) {
        super(message);
        this.name = 'TypstCompileError';
    }
}

function isWasmRuntimeLoadError(error: unknown): boolean {
    const msg = error instanceof Error ? error.message : String(error);
    if (/SourceDiagnostic/i.test(msg)) return false;
    if (error instanceof TypeError) return true;
    return /\b(?:wasm|webassembly|fetch|network|instantiate|compileStreaming|cannot find module|failed to load|enoent|404|unreachable|memory access out of bounds)\b/i.test(msg);
}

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
        })().catch(error => {
            typstInitPromise = null;
            nativeRuntimeReady = false;
            throw error;
        });
    }
    return typstInitPromise;
}

/**
 * Render a Typst math block natively to sanitized SVG via WASM.
 * Used only in Host App context where full fidelity is desired.
 */
export async function renderTypstViaNative(
    typstCode: string,
    isCurrent: () => boolean = () => true
): Promise<string> {
    if (!isCurrent()) return '';
    const operation = nativeQueue.then(async () => {
        if (!isCurrent()) return '';
        let $typst: TypstInstance;
        try {
            $typst = await getTypstInstance();
        } catch (error) {
            if (!isCurrent()) return '';
            typstInitPromise = null;
            nativeRuntimeReady = false;
            throw error;
        }
        if (!isCurrent()) return '';

        let svg: string;
        try {
            // Place the closing `$` on its own line so a trailing `// line comment` in the
            // Typst fence can never swallow the closing math delimiter (W7-09).
            const mainContent = `#set page(width: auto, height: auto, margin: 0pt)\n$ ${typstCode}\n$`;
            svg = await $typst.svg({ mainContent });
            nativeRuntimeReady = true;
            if (!isCurrent()) return '';
        } catch (error) {
            if (!isCurrent()) return '';
            const msg = error instanceof Error ? error.message : String(error);
            if (/SourceDiagnostic/i.test(msg)) {
                nativeRuntimeReady = true;
                throw new TypstCompileError(msg);
            }
            if (isWasmRuntimeLoadError(error)) {
                typstInitPromise = null;
                nativeRuntimeReady = false;
                throw error;
            }
            if (nativeRuntimeReady) {
                throw new TypstCompileError(msg);
            }
            // First compile failed with an unclassified error before WASM readiness was established:
            // probe a trivial expression once to distinguish runtime/load failure from a syntax error.
            if (!isCurrent()) return '';
            try {
                await $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\n$ 1 $' });
                nativeRuntimeReady = true;
                if (!isCurrent()) return '';
                throw new TypstCompileError(msg);
            } catch (probeError) {
                if (probeError instanceof TypstCompileError) throw probeError;
                if (!isCurrent()) return '';
                typstInitPromise = null;
                nativeRuntimeReady = false;
                throw error;
            }
        }

        // Typst includes a global `svg { fill: none }` stylesheet and an
        // invisible HTML selection layer. Keep this static SVG independent
        // of other diagrams; scoped glyph rules live in typst.css.
        const template = document.createElement('template');
        template.innerHTML = svg;
        const graphicElement = template.content.querySelector('svg');
        if (!graphicElement) throw new TypstCompileError('Typst returned no SVG');
        graphicElement.querySelectorAll('style, foreignObject').forEach(node => node.remove());
        // Typst's default text size is 11pt; match the surrounding document
        // font instead of treating its point dimensions as fixed CSS pixels.
        const width = Number(graphicElement.getAttribute('data-width') || graphicElement.getAttribute('width'));
        if (Number.isFinite(width) && width > 0) graphicElement.style.width = `${width / 11}em`;
        const graphic = sanitizeDiagramHTML(graphicElement.outerHTML);
        return `<div class="typst-math-block typst-native">${graphic}</div>`;
    });
    nativeQueue = operation.catch((): void => {});
    return operation;
}
