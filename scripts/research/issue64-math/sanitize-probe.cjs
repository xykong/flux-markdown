const fs = require('node:fs');
const Module = require('node:module');
const path = require('node:path');

const project = process.argv[2];
const htmlInputPath = process.argv[3];
if (!project || !htmlInputPath) {
  console.error('Usage: node sanitize-probe.cjs <project-root> <html-file>');
  process.exit(2);
}

const req = Module.createRequire(path.join(project, 'web-renderer/package.json'));
const { JSDOM } = req('jsdom');
const ts = req('typescript');

const dom = new JSDOM('');
global.window = dom.window;
global.document = dom.window.document;
global.Element = dom.window.Element;
global.HTMLElement = dom.window.HTMLElement;
global.SVGElement = dom.window.SVGElement;
global.Node = dom.window.Node;
global.DOMParser = dom.window.DOMParser;

// Register a TypeScript loader so sibling .ts imports (e.g., ./image-source) resolve cleanly.
const rendererSrcRoot = path.resolve(project, 'web-renderer/src');
Module._extensions['.ts'] = function compileTs(module, filename) {
  const source = fs.readFileSync(filename, 'utf8');
  const compiled = ts.transpileModule(source, {
    fileName: filename,
    compilerOptions: {
      module: ts.ModuleKind.CommonJS,
      target: ts.ScriptTarget.ES2020,
      esModuleInterop: true,
    },
  }).outputText;
  module._compile(compiled, filename);
};

// Ensure require() from our TS modules resolves web-renderer/node_modules (e.g., dompurify).
const originalNodeModulePaths = Module._nodeModulePaths;
Module._nodeModulePaths = function patchedNodeModulePaths(from) {
  const paths = originalNodeModulePaths.call(this, from);
  const rendererNodeModules = path.join(project, 'web-renderer/node_modules');
  if (!paths.includes(rendererNodeModules)) {
    paths.push(rendererNodeModules);
  }
  return paths;
};

const safeHtml = require(path.join(rendererSrcRoot, 'safe-html.ts'));
const html = fs.readFileSync(htmlInputPath, 'utf8');
const summarize = (markup) => {
  const root = document.createElement('div');
  root.innerHTML = markup;
  return {
    containers: root.querySelectorAll('mjx-container').length,
    svgs: root.querySelectorAll('svg').length,
    uses: root.querySelectorAll('use').length,
    paths: root.querySelectorAll('path').length,
    refs: root.querySelectorAll('a[href]').length,
    styles: root.querySelectorAll('style').length,
    removedImages: root.querySelectorAll('img, image, mglyph').length,
  };
};

const result = {
  source: summarize(html),
  document: summarize(safeHtml.sanitizeDocumentHTML(html)),
  diagram: summarize(safeHtml.sanitizeDiagramHTML(html)),
  math: summarize(safeHtml.sanitizeMathHTML(html)),
};
console.log(JSON.stringify(result, null, 2));
