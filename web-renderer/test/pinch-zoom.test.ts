import fs from 'fs';
import os from 'os';
import path from 'path';
import ts from 'typescript';

/**
 * WR-13: Derive the checked renderer source set strictly from the production entry
 * (`index.html` `<script type="module" src="...">`) and its reachable local static +
 * dynamic imports (including nested subdirectories), ignoring unrelated local/scratch files.
 */
function resolveLocalModuleFile(fromFile: string, specifier: string): string | null {
  if (!specifier.startsWith('.')) return null;
  const base = path.resolve(path.dirname(fromFile), specifier);
  const candidates = [
    base,
    `${base}.ts`,
    `${base}.tsx`,
    `${base}.mts`,
    `${base}.js`,
    path.join(base, 'index.ts'),
    path.join(base, 'index.tsx'),
  ];
  for (const cand of candidates) {
    if (fs.existsSync(cand) && fs.statSync(cand).isFile() && /\.(?:ts|tsx|mts|js)$/.test(cand)) {
      return cand;
    }
  }
  return null;
}

function collectLocalImportSpecifiers(filePath: string, text: string): string[] {
  const sf = ts.createSourceFile(filePath, text, ts.ScriptTarget.Latest, true);
  const specifiers: string[] = [];
  const visit = (node: ts.Node): void => {
    if ((ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) && node.moduleSpecifier && ts.isStringLiteral(node.moduleSpecifier)) {
      specifiers.push(node.moduleSpecifier.text);
    } else if (ts.isCallExpression(node) && node.expression.kind === ts.SyntaxKind.ImportKeyword && node.arguments.length >= 1) {
      const arg = node.arguments[0];
      if (ts.isStringLiteral(arg) || ts.isNoSubstitutionTemplateLiteral(arg)) {
        specifiers.push(arg.text);
      }
    }
    ts.forEachChild(node, visit);
  };
  visit(sf);
  return specifiers;
}

function collectReachableRendererSources(rendererRoot: string): Array<{ name: string; text: string }> {
  const indexHtmlPath = path.join(rendererRoot, 'index.html');
  const html = fs.readFileSync(indexHtmlPath, 'utf8');
  const scriptMatches = Array.from(html.matchAll(/<script\b[^>]*\btype=["']module["'][^>]*\bsrc=["']([^"']+)["']/gi));
  const entryFiles: string[] = [];
  for (const m of scriptMatches) {
    const resolved = resolveLocalModuleFile(indexHtmlPath, m[1].startsWith('/') ? `.${m[1]}` : m[1]);
    if (resolved) entryFiles.push(resolved);
  }
  if (entryFiles.length === 0) {
    throw new Error(`No module script entry found in ${indexHtmlPath}`);
  }
  const srcDir = path.join(rendererRoot, 'src');
  const visited = new Set<string>();
  const queue = [...entryFiles];
  const results: Array<{ name: string; text: string }> = [];
  while (queue.length > 0) {
    const cur = queue.shift()!;
    const real = fs.realpathSync(cur);
    if (visited.has(real)) continue;
    visited.add(real);
    const text = fs.readFileSync(cur, 'utf8');
    const rel = path.relative(srcDir, cur).split(path.sep).join('/');
    results.push({ name: rel, text });
    for (const spec of collectLocalImportSpecifiers(cur, text)) {
      const next = resolveLocalModuleFile(cur, spec);
      if (next) queue.push(next);
    }
  }
  results.sort((a, b) => a.name.localeCompare(b.name));
  return results;
}

describe('pinch-to-zoom ownership', () => {
  const rendererRoot = path.resolve(__dirname, '..');
  const allSources = collectReachableRendererSources(rendererRoot);

  test('no renderer source registers a non-passive wheel listener', () => {
    expect(allSources.some(s => s.name === 'index.ts')).toBe(true);
    for (const { name, text } of allSources) {
      expect(text).not.toMatch(/addEventListener\(\s*['"]wheel['"][\s\S]{0,200}?passive\s*:\s*false/);
      void name;
    }
  });

  test('renderer does not forward wheel or gesture events to Swift zoom bridges', () => {
    for (const { text } of allSources) {
      expect(text).not.toContain('messageHandlers?.pinchZoom');
      expect(text).not.toContain('messageHandlers?.gestureZoom');
    }
  });

  test('only follow-file and reading-state register passive global wheel listeners (W14-20, R46 F-08)', () => {
    const wheelFiles = allSources
      .filter(({ text }) => /addEventListener\(\s*['"]wheel['"]/.test(text))
      .map(({ name }) => name);
    expect(wheelFiles).toEqual(['follow-file.ts', 'reading-state.ts']);
    for (const fileName of wheelFiles) {
      const source = allSources.find(({ name }) => name === fileName)!.text;
      expect(source).toMatch(/addEventListener\(\s*['"]wheel['"][\s\S]{0,120}?passive\s*:\s*true/);
    }
  });

  test('WR-13: import graph ignores unrelated top-level files while checking reachable nested modules', () => {
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-wr13-'));
    try {
      fs.mkdirSync(path.join(tmp, 'src/nested'), { recursive: true });
      fs.writeFileSync(path.join(tmp, 'index.html'), '<script type="module" src="./src/index.ts"></script>\n');
      fs.writeFileSync(path.join(tmp, 'src/index.ts'), 'export async function boot(){ return import("./nested/helper"); }\n');
      fs.writeFileSync(path.join(tmp, 'src/nested/helper.ts'), 'window.addEventListener("wheel", () => {}, { passive: true });\n');
      fs.writeFileSync(path.join(tmp, 'src/scratch-demo.ts'), 'window.addEventListener("wheel", () => {}, { passive: false });\n');

      const reachable = collectReachableRendererSources(tmp);
      expect(reachable.map(s => s.name)).toEqual(['index.ts', 'nested/helper.ts']);
      expect(reachable.some(s => s.name === 'scratch-demo.ts')).toBe(false);
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  });
});
