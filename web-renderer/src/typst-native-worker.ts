import { TypstSnippet } from '@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs';

interface TypstNativeWorkerRequest {
    id: number;
    mainContent: string;
    mathFontUrl: string;
    textFontUrl: string;
    compilerWasmUrl: string;
    rendererWasmUrl: string;
}

interface TypstNativeWorkerResponse {
    id: number;
    ok: boolean;
    svg?: string;
    error?: string;
    errorKind?: 'compile' | 'runtime';
}

type TypstInstance = InstanceType<typeof TypstSnippet>;

let cachedInstance: TypstInstance | null = null;
let cachedConfigKey = '';
let runtimeReady = false;

function isWasmRuntimeLoadError(error: unknown): boolean {
    const msg = error instanceof Error ? error.message : String(error);
    if (/SourceDiagnostic/i.test(msg)) return false;
    if (error instanceof TypeError) return true;
    return /\b(?:wasm|webassembly|fetch|network|instantiate|compileStreaming|cannot find module|failed to load|enoent|404|unreachable|memory access out of bounds)\b/i.test(msg);
}

function getOrCreateTypstInstance(req: TypstNativeWorkerRequest): TypstInstance {
    const configKey = `${req.compilerWasmUrl}|${req.rendererWasmUrl}|${req.mathFontUrl}|${req.textFontUrl}`;
    if (!cachedInstance || cachedConfigKey !== configKey) {
        const $typst = new TypstSnippet();
        $typst.use(
            TypstSnippet.disableDefaultFontAssets(),
            TypstSnippet.preloadFonts([req.mathFontUrl, req.textFontUrl])
        );
        $typst.setCompilerInitOptions({ getModule: () => req.compilerWasmUrl });
        $typst.setRendererInitOptions({ getModule: () => req.rendererWasmUrl });
        cachedInstance = $typst;
        cachedConfigKey = configKey;
        runtimeReady = false;
    }
    return cachedInstance;
}

const workerScope = self as unknown as {
    onmessage: ((event: MessageEvent<TypstNativeWorkerRequest>) => void) | null;
    postMessage: (msg: TypstNativeWorkerResponse) => void;
};

async function handleRequest(req: TypstNativeWorkerRequest): Promise<void> {
    try {
        const $typst = getOrCreateTypstInstance(req);
        try {
            const svg = await $typst.svg({ mainContent: req.mainContent });
            runtimeReady = true;
            workerScope.postMessage({ id: req.id, ok: true, svg });
        } catch (error: unknown) {
            const msg = error instanceof Error ? error.message : String(error);
            if (/SourceDiagnostic/i.test(msg)) {
                runtimeReady = true;
                workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'compile' });
                return;
            }
            if (isWasmRuntimeLoadError(error)) {
                cachedInstance = null;
                runtimeReady = false;
                workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'runtime' });
                return;
            }
            if (runtimeReady) {
                workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'compile' });
                return;
            }
            // First compile failed with an unclassified error before WASM readiness was confirmed:
            // probe a trivial expression once inside this worker to distinguish syntax vs runtime failure.
            try {
                await $typst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\n$ 1 $' });
                runtimeReady = true;
                workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'compile' });
            } catch {
                cachedInstance = null;
                runtimeReady = false;
                workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'runtime' });
            }
        }
    } catch (error: unknown) {
        cachedInstance = null;
        runtimeReady = false;
        const msg = error instanceof Error ? error.message : String(error);
        workerScope.postMessage({ id: req.id, ok: false, error: msg, errorKind: 'runtime' });
    }
}

workerScope.onmessage = (event: MessageEvent<TypstNativeWorkerRequest>) => {
    const req = event.data;
    if (!req || typeof req.id !== 'number' || typeof req.mainContent !== 'string') return;
    void handleRequest(req);
};
