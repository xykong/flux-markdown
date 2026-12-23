const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

/**
 * B22-80: Parse the actual shipping HTML entry (`go/index.html`), validate active local
 * `<script src="...">` references (rejecting missing, renamed/absent, external, or duplicate
 * script tags and ignoring comments / `<template>` / `<noscript>`), and return resolved script paths.
 */
function extractActiveLocalScripts(htmlPath) {
  const dir = path.dirname(path.resolve(htmlPath));
  const rawHtml = fs.readFileSync(htmlPath, 'utf8');
  // Strip HTML comments and inert `<template>` / `<noscript>` blocks before parsing active script tags.
  const activeHtml = rawHtml
    .replace(/<!--[\s\S]*?-->/g, '')
    .replace(/<(template|noscript)\b[^>]*>[\s\S]*?<\/\1>/gi, '');

  const scriptTagRe = /<script\b([^>]*)>/gi;
  const resolvedPaths = [];
  const seenResolved = new Set();
  let match;
  while ((match = scriptTagRe.exec(activeHtml)) !== null) {
    const attrs = match[1];
    const srcMatch = attrs.match(/\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/i);
    if (!srcMatch) {
      throw new Error(`Inline or src-less <script> tag is not allowed in ${htmlPath}`);
    }
    const rawSrc = (srcMatch[1] ?? srcMatch[2] ?? srcMatch[3] ?? '').trim();
    if (!rawSrc) {
      throw new Error(`Empty script src in ${htmlPath}`);
    }
    if (/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(rawSrc)) {
      throw new Error(`External or scheme-qualified script src is not allowed in ${htmlPath}: ${rawSrc}`);
    }
    const cleanRel = rawSrc.split('#', 1)[0].split('?', 1)[0];
    const fullPath = path.resolve(dir, cleanRel);
    const relFromDir = path.relative(dir, fullPath);
    if (!relFromDir || relFromDir.startsWith('..') || path.isAbsolute(relFromDir)) {
      throw new Error(`Script src escapes redirect directory in ${htmlPath}: ${rawSrc}`);
    }
    if (!fs.existsSync(fullPath) || !fs.statSync(fullPath).isFile()) {
      throw new Error(`Referenced script file does not exist for ${htmlPath}: ${rawSrc} (${fullPath})`);
    }
    if (seenResolved.has(fullPath)) {
      throw new Error(`Duplicate <script> reference in ${htmlPath}: ${rawSrc}`);
    }
    seenResolved.add(fullPath);
    resolvedPaths.push(fullPath);
  }
  if (resolvedPaths.length === 0) {
    throw new Error(`No active local <script src="..."> tag found in ${htmlPath}`);
  }
  return resolvedPaths;
}

function runRedirectCodes(codes, search) {
  const calls = [];
  const sandbox = { URLSearchParams, location: { search, replace: v => calls.push(v) } };
  const ctx = vm.createContext(sandbox);
  for (const code of codes) {
    vm.runInContext(code, ctx);
  }
  return calls;
}

function runRedirect(code, search) {
  return runRedirectCodes([code], search);
}

function verifyRedirectPage(htmlPath) {
  const scriptPaths = extractActiveLocalScripts(htmlPath);
  const codes = scriptPaths.map(p => fs.readFileSync(p, 'utf8'));
  for (const [search, expected] of [
    ['?u=1001', ['https://t.xykong.cc/p/1001']],
    ['?u=9999', []],
    ['?u=1001&u=1001', []],
    ['?u=https://evil.test', []],
    ['?u=1001&next=https://evil.test', ['https://t.xykong.cc/p/1001']],
  ]) {
    assert.deepEqual(runRedirectCodes(codes, search), expected, `unexpected replace() calls for ${search}`);
  }
  return scriptPaths;
}

if (require.main === module) {
  verifyRedirectPage(path.join(__dirname, 'index.html'));
  // B20-27: Negative controls proving the harness distinguishes no call from a null call or duplicate call!
  assert.throws(
    () => assert.deepEqual(runRedirect('location.replace(null);', '?u=9999'), []),
    assert.AssertionError,
    'Harness must reject location.replace(null) on unrecognized identifier'
  );
  assert.throws(
    () => assert.deepEqual(runRedirect("location.replace('https://t.xykong.cc/p/1001');location.replace('https://t.xykong.cc/p/1001');", '?u=1001'), ['https://t.xykong.cc/p/1001']),
    assert.AssertionError,
    'Harness must reject duplicate location.replace calls'
  );
  console.log('PASS: shipping HTML script check, fixed numeric mapping, unknown/duplicate rejection, no open redirect, exact call-list verification');
}

module.exports = { extractActiveLocalScripts, runRedirectCodes, runRedirect, verifyRedirectPage };
