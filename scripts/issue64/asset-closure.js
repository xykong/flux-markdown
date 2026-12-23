// Import every emitted SVG glyph module through the real bundle scheme handler.
// This checks executable resource closure, not visual correctness of every glyph.
const input = JSON.parse(source);
if (!input.modules.length) throw new Error('No dynamic mathematical modules enumerated');
const loadedModuleFiles = [];
for (const file of input.modules) {
    try {
        await import(new URL(file, document.baseURI).href);
        loadedModuleFiles.push(file);
    } catch (err) {
        const payload = JSON.stringify({
            stage: 'module-import',
            module: file,
            message: String((err && err.message) || err || ''),
        });
        console.error('ISSUE64_IMPORT_FAILURE ' + payload);
        throw new Error('ISSUE64_IMPORT_FAILURE ' + payload);
    }
}
await window.renderMarkdown('$\\mathbb{abcdefghijklmnopqrstuvwxyz}$', {context:'app'});
await window.waitForExportReady();
const root = document.getElementById('markdown-preview');
if (root.querySelector('.math-error') || !root.querySelector('mjx-container svg path')) {
    throw new Error('Mathematical rendering failed after complete glyph module import');
}
return {loadedModules:loadedModuleFiles.length, loadedModuleFiles, renderedAfterImports:true};
