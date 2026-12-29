import { Graphviz } from '@hpcc-js/wasm-graphviz';

interface GraphvizWorkerDotOptions {
    images?: Array<{ path: string; width: string; height: string }>;
}

interface GraphvizWorkerRequest {
    id: number;
    src: string;
    format?: string;
    dotOptions?: GraphvizWorkerDotOptions;
}

interface GraphvizWorkerResponse {
    id: number;
    ok: boolean;
    svg?: string;
    error?: string;
    errorKind?: 'load' | 'render';
}

type LoadedGraphviz = {
    dot: (src: string, format?: string, options?: GraphvizWorkerDotOptions) => string;
};

let cachedGraphvizPromise: Promise<LoadedGraphviz> | null = null;

function getGraphviz(): Promise<LoadedGraphviz> {
    if (!cachedGraphvizPromise) {
        cachedGraphvizPromise = Graphviz.load().then(
            inst => inst as unknown as LoadedGraphviz,
            err => {
                cachedGraphvizPromise = null;
                throw err;
            }
        );
    }
    return cachedGraphvizPromise;
}

const workerScope = self as unknown as {
    onmessage: ((event: MessageEvent<GraphvizWorkerRequest>) => void) | null;
    postMessage: (msg: GraphvizWorkerResponse) => void;
};

workerScope.onmessage = (event: MessageEvent<GraphvizWorkerRequest>) => {
    const req = event.data;
    if (!req || typeof req.id !== 'number' || typeof req.src !== 'string') return;
    getGraphviz().then(
        graphviz => {
            try {
                const svg = req.dotOptions
                    ? graphviz.dot(req.src, req.format || 'svg', req.dotOptions)
                    : graphviz.dot(req.src);
                workerScope.postMessage({ id: req.id, ok: true, svg });
            } catch (err: unknown) {
                const message = err instanceof Error ? err.message : String(err);
                workerScope.postMessage({ id: req.id, ok: false, error: message, errorKind: 'render' });
            }
        },
        (err: unknown) => {
            const message = err instanceof Error ? err.message : String(err);
            workerScope.postMessage({ id: req.id, ok: false, error: message, errorKind: 'load' });
        }
    );
};
