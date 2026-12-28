module.exports = {
    __esModule: true,
    default: function MockGraphvizWorker() {
        if (typeof globalThis.Worker === 'function') {
            return new globalThis.Worker('graphviz-worker.js');
        }
        throw new Error('Worker unavailable in jsdom');
    },
};
