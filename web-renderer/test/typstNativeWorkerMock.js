function isWasmRuntimeLoadError(error) {
    const msg = error instanceof Error ? error.message : String(error);
    if (/SourceDiagnostic/i.test(msg)) return false;
    if (error instanceof TypeError) return true;
    return /\b(?:wasm|webassembly|fetch|network|instantiate|compileStreaming|cannot find module|failed to load|enoent|404|unreachable|memory access out of bounds)\b/i.test(msg);
}

class InProcessMockTypstNativeWorker {
    constructor() {
        this._terminated = false;
        this._listeners = { message: new Set(), error: new Set() };
        this._instance = null;
        this._configKey = '';
        this._runtimeReady = false;
    }

    addEventListener(type, listener) {
        if (this._listeners[type]) this._listeners[type].add(listener);
    }

    removeEventListener(type, listener) {
        if (this._listeners[type]) this._listeners[type].delete(listener);
    }

    terminate() {
        this._terminated = true;
        this._instance = null;
        this._runtimeReady = false;
    }

    _emit(type, payload) {
        if (this._terminated) return;
        const listeners = this._listeners[type];
        if (!listeners) return;
        const event = type === 'message' ? { data: payload } : payload;
        for (const fn of Array.from(listeners)) {
            fn(event);
        }
    }

    postMessage(req) {
        if (this._terminated || !req || typeof req.id !== 'number') return;
        void this._handle(req);
    }

    async _handle(req) {
        try {
            const { TypstSnippet } = require('@myriaddreamin/typst.ts/dist/esm/contrib/snippet.mjs');
            if (this._terminated) return;
            const configKey = `${req.compilerWasmUrl}|${req.rendererWasmUrl}|${req.mathFontUrl}|${req.textFontUrl}`;
            if (!this._instance || this._configKey !== configKey) {
                const inst = new TypstSnippet();
                inst.use(
                    TypstSnippet.disableDefaultFontAssets(),
                    TypstSnippet.preloadFonts([req.mathFontUrl, req.textFontUrl])
                );
                inst.setCompilerInitOptions({ getModule: () => req.compilerWasmUrl });
                inst.setRendererInitOptions({ getModule: () => req.rendererWasmUrl });
                this._instance = inst;
                this._configKey = configKey;
                this._runtimeReady = false;
            }
            const inst = this._instance;
            try {
                const svg = await inst.svg({ mainContent: req.mainContent });
                if (this._terminated) return;
                this._runtimeReady = true;
                this._emit('message', { id: req.id, ok: true, svg });
            } catch (error) {
                if (this._terminated) return;
                const msg = error instanceof Error ? error.message : String(error);
                if (/SourceDiagnostic/i.test(msg)) {
                    this._runtimeReady = true;
                    this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'compile' });
                    return;
                }
                if (isWasmRuntimeLoadError(error)) {
                    this._instance = null;
                    this._runtimeReady = false;
                    this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'runtime' });
                    return;
                }
                if (this._runtimeReady) {
                    this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'compile' });
                    return;
                }
                try {
                    await inst.svg({ mainContent: '#set page(width: auto, height: auto, margin: 0pt)\n$ 1 $' });
                    if (this._terminated) return;
                    this._runtimeReady = true;
                    this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'compile' });
                } catch {
                    if (this._terminated) return;
                    this._instance = null;
                    this._runtimeReady = false;
                    this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'runtime' });
                }
            }
        } catch (error) {
            if (this._terminated) return;
            this._instance = null;
            this._runtimeReady = false;
            const msg = error instanceof Error ? error.message : String(error);
            this._emit('message', { id: req.id, ok: false, error: msg, errorKind: 'runtime' });
        }
    }
}

module.exports = {
    __esModule: true,
    default: function MockTypstNativeWorker() {
        if (typeof globalThis.Worker === 'function') {
            return new globalThis.Worker('typst-native-worker.js');
        }
        return new InProcessMockTypstNativeWorker();
    },
};
