// Import every emitted SVG glyph module through the real bundle scheme handler.
// B22-50: Enforce distinct module paths across all logical glyph modules and verify non-empty
// distinct module namespace objects so aliased or empty chunks cannot satisfy closure!
const input = JSON.parse(source);
const entries = input.glyphModuleMap
    ? Object.entries(input.glyphModuleMap)
    : (input.modules || []).map((file, idx) => ['module-' + idx, file]);
if (entries.length < 40) throw new Error('Incomplete dynamic mathematical modules inventory: ' + entries.length);
const seenFiles = new Set();
const seenNamespaces = new Set();
const loadedModuleFiles = [];
const loadedGlyphNames = [];
for (const [logicalName, file] of entries) {
    if (seenFiles.has(file)) {
        throw new Error('Aliased glyph module file for ' + logicalName + ': ' + file);
    }
    seenFiles.add(file);
    try {
        const mod = await import(new URL(file, document.baseURI).href);
        if (!mod || typeof mod !== 'object' || Object.keys(mod).length === 0) {
            throw new Error('Empty exports in glyph module ' + logicalName + ' (' + file + ')');
        }
        if (seenNamespaces.has(mod)) {
            throw new Error('Duplicate module namespace for ' + logicalName + ' (' + file + ')');
        }
        seenNamespaces.add(mod);
        loadedModuleFiles.push(file);
        loadedGlyphNames.push(logicalName);
    } catch (err) {
        const payload = JSON.stringify({
            stage: 'module-import',
            logicalName,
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
return {loadedModules:loadedModuleFiles.length, loadedModuleFiles, loadedGlyphNames, renderedAfterImports:true};
