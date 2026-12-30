const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const EXECUTABLE_JS_SCRIPT_MIME_TYPES = new Set([
  'application/ecmascript',
  'application/javascript',
  'application/x-ecmascript',
  'application/x-javascript',
  'text/ecmascript',
  'text/javascript',
  'text/javascript1.0',
  'text/javascript1.1',
  'text/javascript1.2',
  'text/javascript1.3',
  'text/javascript1.4',
  'text/javascript1.5',
  'text/jscript',
  'text/livescript',
  'text/x-ecmascript',
  'text/x-javascript',
]);

function isAsciiSpace(ch) {
  return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === '\f';
}

const NAMED_HTML_ENTITIES = Object.freeze({
  amp: '&',
  lt: '<',
  gt: '>',
  quot: '"',
  apos: "'",
  num: '#',
  quest: '?',
  sol: '/',
  colon: ':',
  percnt: '%',
  period: '.',
  hyphen: '-',
  lowbar: '_',
  nbsp: '\u00a0',
});

// B29-16: Trim ONLY URL-standard ASCII C0 controls + space (0x00..0x20) for URL attributes and
// HTML ASCII whitespace (\t\n\f\r ) for type/language keywords — NEVER strip significant characters
// like U+00A0 (`&nbsp;`) which `new URL(...)` percent-encodes into `%C2%A0`!
function trimUrlAscii(value) {
  return String(value || '').replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '');
}

function trimHtmlAscii(value) {
  return String(value || '').replace(/^[\t\n\f\r ]+|[\t\n\f\r ]+$/g, '');
}

/**
 * B27-52: Decode HTML character references ONCE in attribute value context BEFORE interpreting
 * URL schemes, splitting `?`/`#`, or resolving local script paths.
 */
function decodeHtmlAttributeEntities(raw) {
  return String(raw).replace(/&(?:#([0-9]+)|#[xX]([0-9a-fA-F]+)|([A-Za-z][A-Za-z0-9]+));/g, (full, dec, hex, named) => {
    if (dec !== undefined) {
      const cp = Number.parseInt(dec, 10);
      if (!Number.isFinite(cp) || cp <= 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return '\ufffd';
      return String.fromCodePoint(cp);
    }
    if (hex !== undefined) {
      const cp = Number.parseInt(hex, 16);
      if (!Number.isFinite(cp) || cp <= 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return '\ufffd';
      return String.fromCodePoint(cp);
    }
    // B28-28: HTML named character references are strictly case-sensitive (`&period;` != `&PERIOD;`).
    const mapped = Object.prototype.hasOwnProperty.call(NAMED_HTML_ENTITIES, named)
      ? NAMED_HTML_ENTITIES[named]
      : undefined;
    return mapped !== undefined ? mapped : full;
  });
}

/**
 * Minimal zero-dependency HTML5 start-tag/attribute parser tailored for active `<script>`
 * extraction: properly skips comments, DOCTYPE, and nested inert `<template>`/`<noscript>`
 * containers, parses exact attribute names (never matching `data-src` for `src`), consumes
 * `<script>` rawtext bodies up to `</script>`, and enforces classic executable script types.
 */
function parseActiveScriptTags(html, htmlPath) {
  const scripts = [];
  const n = html.length;
  let i = 0;
  let templateDepth = 0;
  let noscriptDepth = 0;

  while (i < n) {
    const lt = html.indexOf('<', i);
    if (lt < 0) break;
    i = lt;

    // HTML5 comment: <!-- ... --> / <!-- ... --!> plus abrupt-closing forms <!--> and <!---> (B33-38, B34-38).
    if (html.startsWith('<!--', i)) {
      if (html.startsWith('<!-->', i)) {
        i += 5;
        continue;
      }
      if (html.startsWith('<!--->', i)) {
        i += 6;
        continue;
      }
      const endStd = html.indexOf('-->', i + 4);
      const endBang = html.indexOf('--!>', i + 4);
      if (endStd < 0 && endBang < 0) break;
      if (endBang >= 0 && (endStd < 0 || endBang < endStd)) {
        i = endBang + 4;
      } else {
        i = endStd + 3;
      }
      continue;
    }

    // Declaration / DOCTYPE / bogus comment: <! ... >
    if (html.startsWith('<!', i) || html.startsWith('<?', i)) {
      const gt = html.indexOf('>', i + 2);
      if (gt < 0) break;
      i = gt + 1;
      continue;
    }

    // HTML5 closing tag: `</` MUST be immediately followed by an ASCII letter `[A-Za-z]`;
    // malformed tokens such as `</ template>` enter bogus-comment state and do NOT close `<template>` (B33-25)!
    if (html.startsWith('</', i)) {
      const j = i + 2;
      const gt = html.indexOf('>', j);
      if (gt < 0) break;
      if (j < n && /[A-Za-z]/.test(html[j])) {
        let nameEnd = j;
        // B31-24: Consume complete HTML5 tag name up to ASCII whitespace, '/', or '>'!
        while (nameEnd < n && !isAsciiSpace(html[nameEnd]) && html[nameEnd] !== '/' && html[nameEnd] !== '>') nameEnd++;
        const closeName = html.slice(j, nameEnd).toLowerCase();
        if (closeName === 'template' && templateDepth > 0) templateDepth--;
      }
      i = gt + 1;
      continue;
    }

    // Start tag: <name ...>
    let j = i + 1;
    if (j >= n || !/[A-Za-z]/.test(html[j])) {
      i = j;
      continue;
    }
    const nameStart = j;
    // B31-24: Consume complete HTML5 tag name up to ASCII whitespace, '/', or '>' so lookalike
    // tags like `<script.disabled defer ...>` are never misread as `<script>`!
    while (j < n && !isAsciiSpace(html[j]) && html[j] !== '/' && html[j] !== '>') j++;
    const tagName = html.slice(nameStart, j).toLowerCase();

    const attrs = new Map();
    let selfClosing = false;
    while (j < n) {
      while (j < n && isAsciiSpace(html[j])) j++;
      if (j >= n) break;
      if (html[j] === '>') {
        j++;
        break;
      }
      if (html[j] === '/' && html[j + 1] === '>') {
        selfClosing = true;
        j += 2;
        break;
      }
      // Read exact attribute name up to whitespace, '=', '>', or '/'.
      const attrStart = j;
      while (j < n && !isAsciiSpace(html[j]) && html[j] !== '=' && html[j] !== '>' && html[j] !== '/') {
        j++;
      }
      const attrName = html.slice(attrStart, j).toLowerCase();
      if (!attrName) {
        j++;
        continue;
      }
      while (j < n && isAsciiSpace(html[j])) j++;
      let attrValue = '';
      if (j < n && html[j] === '=') {
        j++;
        while (j < n && isAsciiSpace(html[j])) j++;
        if (j < n && (html[j] === '"' || html[j] === "'")) {
          const quote = html[j++];
          const valStart = j;
          while (j < n && html[j] !== quote) j++;
          attrValue = html.slice(valStart, j);
          if (j < n && html[j] === quote) j++;
        } else {
          const valStart = j;
          while (j < n && !isAsciiSpace(html[j]) && html[j] !== '>') j++;
          attrValue = html.slice(valStart, j);
        }
      }
      // HTML5 spec: first occurrence of an attribute wins; decode character references ONCE in attribute context!
      if (!attrs.has(attrName)) {
        attrs.set(attrName, decodeHtmlAttributeEntities(attrValue));
      }
    }

    // B25-28: In HTML5 (outside foreign SVG/MathML content), a trailing `/` on non-void HTML
    // elements (`template`, `noscript`, `textarea`, `title`, `style`, `xmp`, `iframe`, `noembed`,
    // `noframes`, `script`) does NOT self-close the element; ignore `selfClosing` for all of them!
    if (tagName === 'template') {
      templateDepth++;
      i = j;
      continue;
    }
    // B32-10: In scripting-enabled HTML5 parsing, `<noscript>` is a RAWTEXT element whose body
    // is consumed verbatim until `</noscript>` (ignoring any `</template>` text inside it!).
    if (tagName === 'noscript') {
      const rest = html.slice(j);
      const closeMatch = rest.match(/<\/noscript(?:[\t\n\f\r /][^>]*)?>/i);
      if (closeMatch) {
        i = j + closeMatch.index + closeMatch[0].length;
      } else {
        i = html.length;
      }
      continue;
    }

    if (tagName === 'script') {
      // B27-53: Consume rawtext body up to HTML5 script end tag (`</script>`, `</script >`,
      // `</script/>`, etc. — HTML5 script-data end-tag state recognizes whitespace, `/`, and `>`).
      const rest = html.slice(j);
      const closeMatch = rest.match(/<\/script(?:[\t\n\f\r /][^>]*)?>/i);
      if (!closeMatch) {
        throw new Error(`Unclosed <script> tag in ${htmlPath}`);
      }
      const body = rest.slice(0, closeMatch.index);
      i = j + closeMatch.index + closeMatch[0].length;
      if (templateDepth === 0 && noscriptDepth === 0) {
        scripts.push({ attrs, body });
      }
      continue;
    }

    // B26-34: Handle HTML5 `<plaintext>` tokenizer state — all subsequent characters until EOF
    // are inert raw text, so any later `<script>` tag is never parsed or executed by browsers.
    if (tagName === 'plaintext') {
      i = html.length;
      break;
    }

    // B24-25, B25-28 & B27-53: Skip HTML5 raw-text and escapable raw-text element bodies
    // regardless of trailing `/` parse errors on start or end tags!
    if (tagName === 'textarea' || tagName === 'title' || tagName === 'style' || tagName === 'xmp' || tagName === 'iframe' || tagName === 'noembed' || tagName === 'noframes') {
      const rest = html.slice(j);
      const closeRe = new RegExp(`</${tagName}(?:[\\t\\n\\f\\r /][^>]*)?>`, 'i');
      const closeMatch = rest.match(closeRe);
      if (closeMatch) {
        i = j + closeMatch.index + closeMatch[0].length;
      } else {
        i = html.length;
      }
      continue;
    }

    i = j;
  }

  return scripts;
}

/**
 * B22-80 & B23-52: Parse the actual shipping HTML entry (`go/index.html`) with a strict HTML
 * tokenizer, select ONLY real executable `<script>` elements with exact `src` attributes (rejecting
 * `data-src`-only tags, inert/unsupported `type` attributes such as `application/json` or
 * `text/plain`, `nomodule`, inline/src-less scripts, missing/external/duplicate files), and return
 * the resolved local script paths.
 */
function extractActiveLocalScriptEntries(htmlPath) {
  const dir = path.dirname(path.resolve(htmlPath));
  const rawHtml = fs.readFileSync(htmlPath, 'utf8');
  const scriptTags = parseActiveScriptTags(rawHtml, htmlPath);
  const blockingPaths = [];
  const deferredPaths = [];
  const seenResolved = new Set();

  for (const tag of scriptTags) {
    if (tag.attrs.has('nomodule')) {
      throw new Error(`Inert nomodule <script> tag is not allowed in ${htmlPath}`);
    }
    if (tag.attrs.has('async')) {
      throw new Error(`Ambiguous async <script> loading order is not allowed in ${htmlPath}`);
    }
    let isModule = false;
    if (tag.attrs.has('type')) {
      // B27-51: HTML classic-script MIME check matches the ENTIRE ASCII-trimmed type string
      // without parameters (e.g. `text/javascript; charset=utf-8` is left inert by browsers!).
      const rawType = String(tag.attrs.get('type') || '').replace(/^[\t\n\f\r ]+|[\t\n\f\r ]+$/g, '');
      if (rawType !== '') {
        if (rawType.toLowerCase() === 'module') {
          isModule = true;
        } else if (!EXECUTABLE_JS_SCRIPT_MIME_TYPES.has(rawType.toLowerCase())) {
          throw new Error(`Unsupported or inert <script type="${rawType}"> is not allowed in ${htmlPath}`);
        }
      }
    } else if (tag.attrs.has('language')) {
      // B26-34: HTML5 `language` attribute fallback when `type` is absent (e.g. `language="vbscript"`
      // is non-JS and left inert by browsers, whereas `language="javascript"` maps to `text/javascript`).
      const rawLang = trimHtmlAscii(tag.attrs.get('language') || '');
      if (rawLang !== '' && !EXECUTABLE_JS_SCRIPT_MIME_TYPES.has('text/' + rawLang.toLowerCase())) {
        throw new Error(`Unsupported or inert <script language="${rawLang}"> is not allowed in ${htmlPath}`);
      }
    }
    if (!tag.attrs.has('src')) {
      throw new Error(`Inline or src-less <script> tag is not allowed in ${htmlPath}`);
    }
    const rawSrc = trimUrlAscii(tag.attrs.get('src') || '');
    if (!rawSrc) {
      throw new Error(`Empty script src in ${htmlPath}`);
    }
    if (/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(rawSrc) || rawSrc.includes('\\')) {
      throw new Error(`External or scheme-qualified script src is not allowed in ${htmlPath}: ${rawSrc}`);
    }
    // B28-27 & B30-25: Resolve against the deployed `/go/` base URL, verify the resolved pathname
    // stays under `/go/`, and strip `/go/` exactly once before mapping to the local `go/` directory
    // so `../redirect.js` and `/redirect.js` are rejected while `redirect.js` and `/go/redirect.js` pass!
    const rawPathOnly = rawSrc.split('#', 1)[0].split('?', 1)[0];
    if (!rawPathOnly || rawPathOnly.endsWith('/') || /(?:^|\/)\.\.?$/.test(rawPathOnly)) {
      throw new Error(`Directory or non-file script src is not allowed in ${htmlPath}: ${rawSrc}`);
    }
    const deployPrefix = '/go/';
    const baseUrl = new URL(`https://redirect.local${deployPrefix}`);
    let resolvedUrl;
    try {
      resolvedUrl = new URL(rawSrc, baseUrl);
    } catch {
      throw new Error(`Malformed script src URL in ${htmlPath}: ${rawSrc}`);
    }
    if (resolvedUrl.origin !== baseUrl.origin) {
      throw new Error(`External or origin-changing script src is not allowed in ${htmlPath}: ${rawSrc}`);
    }
    if (!resolvedUrl.pathname || resolvedUrl.pathname.endsWith('/')) {
      throw new Error(`Directory script src URL is not allowed in ${htmlPath}: ${rawSrc}`);
    }
    if (!resolvedUrl.pathname.startsWith(deployPrefix)) {
      throw new Error(`Script src escapes deployed ${deployPrefix} prefix in ${htmlPath}: ${rawSrc} (resolved: ${resolvedUrl.pathname})`);
    }
    const relAfterPrefix = resolvedUrl.pathname.slice(deployPrefix.length);
    if (!relAfterPrefix || relAfterPrefix.endsWith('/')) {
      throw new Error(`Empty or directory script src under ${deployPrefix} in ${htmlPath}: ${rawSrc}`);
    }
    const relSegments = relAfterPrefix.split('/');
    const decodedSegments = [];
    for (const seg of relSegments) {
      let dec;
      try {
        dec = decodeURIComponent(seg);
      } catch {
        throw new Error(`Malformed percent-encoding in script src in ${htmlPath}: ${rawSrc}`);
      }
      if (!dec || dec === '.' || dec === '..' || dec.includes('/') || dec.includes('\\') || dec.includes('\0')) {
        throw new Error(`Invalid path segment in script src in ${htmlPath}: ${rawSrc}`);
      }
      decodedSegments.push(dec);
    }
    const fullPath = path.resolve(dir, ...decodedSegments);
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
    // R44 F-18 & R45 F-13: Model real HTML5 execution order (blocking classic scripts before
    // deferred/module scripts) AND preserve `isModule` so separate ES modules never share top-level
    // lexical or `var` bindings in the checker VM!
    if (tag.attrs.has('defer') || isModule) {
      deferredPaths.push({ path: fullPath, isModule });
    } else {
      blockingPaths.push({ path: fullPath, isModule: false });
    }
  }

  const resolvedEntries = [...blockingPaths, ...deferredPaths];
  if (resolvedEntries.length === 0) {
    throw new Error(`No active executable local <script src="..."> tag found in ${htmlPath}`);
  }
  return resolvedEntries;
}

function extractActiveLocalScripts(htmlPath) {
  return extractActiveLocalScriptEntries(htmlPath).map(entry => entry.path);
}

function runRedirectCodes(codes, search) {
  const calls = [];
  // R62 B-F18: Trap ALL navigation paths (location.replace, location.assign, location.reload,
  // setters on location.href/pathname/hash/search/etc., AND global location / window.location
  // assignment) so fallback regressions navigating via setters or assign() can never evade CI!
  const locationObj = {
    replace: v => calls.push(v),
    assign: v => calls.push({ navigation: 'assign', value: v }),
    reload: () => calls.push({ navigation: 'reload' }),
  };
  let curSearch = search;
  Object.defineProperty(locationObj, 'search', {
    enumerable: true,
    configurable: false,
    get() { return curSearch; },
    set(v) { calls.push({ navigation: 'location.search=', value: v }); },
  });
  for (const prop of ['href', 'pathname', 'hash', 'protocol', 'host', 'hostname', 'port', 'origin']) {
    Object.defineProperty(locationObj, prop, {
      enumerable: true,
      configurable: false,
      get() { return prop === 'href' ? `https://t.xykong.cc/go/${curSearch}` : ''; },
      set(v) { calls.push({ navigation: `location.${prop}=`, value: v }); },
    });
  }
  const sandbox = { URLSearchParams };
  Object.defineProperty(sandbox, 'location', {
    enumerable: true,
    configurable: false,
    get() { return locationObj; },
    set(v) { calls.push({ navigation: 'location=', value: v }); },
  });
  // R46 F-28: Isolate and synchronously drain VM microtasks after every script evaluation under a
  // bounded timeout so queued async redirects (`Promise.resolve().then(...)`, `queueMicrotask(...)`)
  // are captured BEFORE comparing the recorded call sequence!
  const ctx = vm.createContext(sandbox, { microtaskMode: 'afterEvaluate' });
  const evalOpts = { timeout: 1000 };
  vm.runInContext('globalThis.window = globalThis; globalThis.self = globalThis; globalThis.queueMicrotask = fn => Promise.resolve().then(fn);', ctx, evalOpts);
  for (const entry of codes) {
    const isObj = entry !== null && typeof entry === 'object';
    const code = isObj ? entry.code : entry;
    const isModule = isObj ? Boolean(entry.isModule) : false;
    if (isModule) {
      // R45 F-13: Validate strict top-level syntax (rejecting top-level `return` or unsupported
      // static `import`/`export` syntax cleanly) and evaluate each ES module in its own isolated
      // strict lexical scope with `this === undefined` so separate modules never share top-level
      // `const`/`let`/`var`/`function` bindings while still sharing the `globalThis` realm.
      new vm.Script(`'use strict';\n${code}\n`);
      vm.runInContext(`(function () {\n'use strict';\n${code}\n}).call(undefined);`, ctx, evalOpts);
    } else {
      vm.runInContext(code, ctx, evalOpts);
    }
  }
  return calls;
}

function runRedirect(code, search) {
  return runRedirectCodes([code], search);
}

function verifyRedirectPage(htmlPath) {
  const scriptEntries = extractActiveLocalScriptEntries(htmlPath);
  const codes = scriptEntries.map(entry => ({
    code: fs.readFileSync(entry.path, 'utf8'),
    isModule: entry.isModule,
  }));
  for (const [search, expected] of [
    ['?u=1001', ['https://t.xykong.cc/p/1001']],
    ['?u=9999', []],
    ['?u=1001&u=1001', []],
    ['?u=https://evil.test', []],
    ['?u=1001&next=https://evil.test', ['https://t.xykong.cc/p/1001']],
  ]) {
    assert.deepEqual(runRedirectCodes(codes, search), expected, `unexpected replace() calls for ${search}`);
  }
  return scriptEntries.map(entry => entry.path);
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
  // R62 B-F18: Negative controls proving setter and assign() navigations are recorded and rejected!
  assert.throws(
    () => assert.deepEqual(runRedirect("location.href = '/go/';", '?u=9999'), []),
    assert.AssertionError,
    'Harness must reject location.href assignment on unrecognized identifier'
  );
  assert.throws(
    () => assert.deepEqual(runRedirect("location = '/go/';", '?u=9999'), []),
    assert.AssertionError,
    'Harness must reject global location assignment on unrecognized identifier'
  );
  assert.throws(
    () => assert.deepEqual(runRedirect("window.location.assign('https://t.xykong.cc/p/1001');", '?u=1001'), ['https://t.xykong.cc/p/1001']),
    assert.AssertionError,
    'Harness must reject location.assign instead of location.replace'
  );
  assert.throws(
    () => assert.deepEqual(runRedirect("location.replace('https://t.xykong.cc/p/1001'); location.href = '/extra';", '?u=1001'), ['https://t.xykong.cc/p/1001']),
    assert.AssertionError,
    'Harness must reject a second navigation after a valid location.replace'
  );
  console.log('PASS: shipping HTML script check, fixed numeric mapping, unknown/duplicate rejection, no open redirect, exact call-list verification');
}

module.exports = { parseActiveScriptTags, extractActiveLocalScriptEntries, extractActiveLocalScripts, runRedirectCodes, runRedirect, verifyRedirectPage };
