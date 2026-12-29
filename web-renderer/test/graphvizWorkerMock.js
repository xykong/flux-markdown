class InProcessMockGraphvizWorker {
    constructor() {
        this._terminated = false;
        this._listeners = { message: new Set(), error: new Set() };
        this._graphvizPromise = null;
    }

    addEventListener(type, listener) {
        if (this._listeners[type]) this._listeners[type].add(listener);
    }

    removeEventListener(type, listener) {
        if (this._listeners[type]) this._listeners[type].delete(listener);
    }

    terminate() {
        this._terminated = true;
        this._graphvizPromise = null;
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
        if (this._terminated || !req || typeof req.id !== 'number' || typeof req.src !== 'string') return;
        void this._handle(req);
    }

    async _handle(req) {
        let graphviz;
        try {
            if (!this._graphvizPromise) {
                this._graphvizPromise = (async () => {
                    const { Graphviz } = require('@hpcc-js/wasm-graphviz');
                    return await Graphviz.load();
                })();
                this._graphvizPromise.catch(() => {
                    this._graphvizPromise = null;
                });
            }
            graphviz = await this._graphvizPromise;
        } catch (err) {
            if (this._terminated) return;
            const message = err instanceof Error ? err.message : String(err);
            this._emit('message', { id: req.id, ok: false, error: message, errorKind: 'load' });
            return;
        }
        if (this._terminated) return;
        try {
            const svg = req.dotOptions
                ? graphviz.dot(req.src, req.format || 'svg', req.dotOptions)
                : graphviz.dot(req.src);
            if (this._terminated) return;
            this._emit('message', { id: req.id, ok: true, svg });
        } catch (err) {
            if (this._terminated) return;
            const message = err instanceof Error ? err.message : String(err);
            this._emit('message', { id: req.id, ok: false, error: message, errorKind: 'render' });
        }
    }
}

module.exports = {
    __esModule: true,
    default: function MockGraphvizWorker() {
        if (typeof globalThis.Worker === 'function') {
            return new globalThis.Worker('graphviz-worker.js');
        }
        return new InProcessMockGraphvizWorker();
    },
};
