#!/usr/bin/env node
/**
 * Layer 1: JavaScript Rendering Layer Benchmark
 *
 * Measures rendering performance inside a real browser (Chromium via Playwright),
 * closely approximating WKWebView behavior.
 *
 * Metrics captured:
 *   - T3: md.render() — markdown-it parse + render time
 *   - T4: mermaid render time (when diagrams present)
 *   - T_js_total: total window.renderMarkdown() execution time
 *   - T_dom: DOM update time (innerHTML assignment)
 *   - heap_used_mb: JS heap after render
 *
 * Run modes:
 *   Cold: new browser page per iteration (simulates WKWebView cold start)
 *   Warm: same page, multiple renders (simulates switching files in QuickLook)
 */

import { createServer } from 'http';
import { createHash, randomBytes } from 'crypto';
import { readFileSync, readdirSync, realpathSync, statSync, lstatSync, writeFileSync, mkdirSync, existsSync, openSync, writeSync, fsyncSync, closeSync, renameSync, unlinkSync, linkSync } from 'fs';
import { tmpdir } from 'os';
import { performance } from 'perf_hooks';
import { resolve, dirname, extname, relative, isAbsolute, sep } from 'path';
import { fileURLToPath, pathToFileURL } from 'url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(__dirname, '../..');
const FIXTURES_DIR = resolve(__dirname, '../fixtures');
const RESULTS_DIR = resolve(__dirname, '../results');
const DIST_DIR = resolve(ROOT, 'web-renderer/dist');
const INDEX_HTML = resolve(DIST_DIR, 'index.html');

const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.woff2': 'font/woff2',
  '.otf': 'font/otf',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
};

function isContainedWithinRoot(realRoot, candidatePath) {
  const rel = relative(realRoot, candidatePath);
  return rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel);
}

export function startDistServer(rootDir) {
  const realRoot = realpathSync(rootDir);
  return new Promise((resolveServer, rejectServer) => {
    const server = createServer((req, res) => {
      const rawPath = (req.url || '/').split('?')[0];
      let urlPath;
      try {
        urlPath = decodeURIComponent(rawPath);
      } catch {
        res.writeHead(400);
        res.end('Bad Request');
        return;
      }
      if (urlPath.includes('\0')) {
        res.writeHead(400);
        res.end('Bad Request');
        return;
      }
      const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
      const candidatePath = resolve(realRoot, rel);
      if (!isContainedWithinRoot(realRoot, candidatePath)) {
        res.writeHead(404);
        res.end('Not Found');
        return;
      }
      let realCandidate;
      try {
        realCandidate = realpathSync(candidatePath);
        if (!isContainedWithinRoot(realRoot, realCandidate) || !statSync(realCandidate).isFile()) {
          res.writeHead(404);
          res.end('Not Found');
          return;
        }
      } catch {
        res.writeHead(404);
        res.end('Not Found');
        return;
      }
      try {
        const body = readFileSync(realCandidate);
        const mime = MIME_TYPES[extname(realCandidate).toLowerCase()] || 'application/octet-stream';
        res.writeHead(200, { 'Content-Type': mime });
        res.end(body);
      } catch {
        res.writeHead(404);
        res.end('Not Found');
      }
    });
    server.on('error', rejectServer);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolveServer({ server, url: `http://127.0.0.1:${addr.port}/index.html` });
    });
  });
}

// ─── CLI args ────────────────────────────────────────────────────────────────
// R44 F-23: Signed 32-bit timer ceiling for Node `setTimeout` (`2^31 - 1` ms). Values above this
// overflow Node timers to ~1ms, causing false immediate timeouts on slow fixtures.
export const MAX_TIMER_DELAY_MS = 2_147_483_647;

export function parseStrictIntArg(name, raw, minVal, maxVal = Number.MAX_SAFE_INTEGER) {
  const s = String(raw ?? '').trim();
  if (!/^\d+$/.test(s)) {
    throw new Error(`Invalid ${name}: expected integer >= ${minVal}, got ${JSON.stringify(raw)}`);
  }
  const n = Number.parseInt(s, 10);
  if (!Number.isSafeInteger(n) || n < minVal || n > maxVal) {
    const bound = maxVal < Number.MAX_SAFE_INTEGER ? `in [${minVal}, ${maxVal}]` : `>= ${minVal}`;
    throw new Error(`Invalid ${name}: expected integer ${bound}, got ${JSON.stringify(raw)}`);
  }
  return n;
}

export function validateTimerTimeoutMs(name, raw, fallback) {
  if (raw === undefined || raw === null) return fallback;
  if (typeof raw !== 'number' || !Number.isFinite(raw) || raw <= 0 || raw > MAX_TIMER_DELAY_MS) {
    throw new Error(
      `Invalid ${name}: expected finite number in (0, ${MAX_TIMER_DELAY_MS}], got ${JSON.stringify(raw)}`
    );
  }
  return raw;
}

const CLI_INT_MIN_BOUNDS = new Map([
  ['--warmup', 0],
  ['--iterations', 1],
  ['--cold-warmup', 0],
  ['--cold-iterations', 1],
]);

const ALLOWED_CLI_OPTIONS = new Set([
  ...CLI_INT_MIN_BOUNDS.keys(),
  '--fixture',
]);

export function parseCliArgs(argv) {
  const seen = new Map();
  for (let i = 0; i < argv.length; i++) {
    const tok = argv[i];
    let opt = null;
    let val = null;
    const eqIdx = tok.indexOf('=');
    if (eqIdx > 0 && tok.startsWith('--')) {
      opt = tok.slice(0, eqIdx);
      val = tok.slice(eqIdx + 1);
      if (!ALLOWED_CLI_OPTIONS.has(opt)) {
        throw new Error(`Unknown option: ${opt}`);
      }
      if (!val.trim() || val.trim().startsWith('-')) {
        throw new Error(`Invalid ${opt}: missing or flag-like value ${JSON.stringify(val)}`);
      }
    } else if (ALLOWED_CLI_OPTIONS.has(tok)) {
      opt = tok;
      if (i + 1 >= argv.length) {
        throw new Error(`Missing value for ${opt}`);
      }
      val = argv[i + 1];
      if (!String(val ?? '').trim() || String(val).trim().startsWith('-')) {
        throw new Error(`Invalid ${opt}: missing or flag-like value ${JSON.stringify(val)}`);
      }
      i += 1;
    } else {
      throw new Error(`Unknown argument: ${tok}`);
    }
    if (seen.has(opt)) {
      throw new Error(`Duplicate option: ${opt}`);
    }
    if (CLI_INT_MIN_BOUNDS.has(opt)) {
      parseStrictIntArg(opt, val, CLI_INT_MIN_BOUNDS.get(opt));
    }
    seen.set(opt, val);
  }
  return seen;
}

export function parseFixtureFilterArg(argv) {
  let found = false;
  let value = null;
  for (let i = 0; i < argv.length; i++) {
    const tok = argv[i];
    if (tok === '--fixture') {
      if (i + 1 >= argv.length) {
        throw new Error('Invalid --fixture: missing fixture filter value');
      }
      found = true;
      value = argv[i + 1];
      i += 1;
    } else if (tok.startsWith('--fixture=')) {
      found = true;
      value = tok.slice('--fixture='.length);
    }
  }
  if (!found) return null;
  const trimmed = String(value ?? '').trim();
  if (!trimmed || trimmed.startsWith('-')) {
    throw new Error(`Invalid --fixture: expected a non-empty fixture name or substring, got ${JSON.stringify(value)}`);
  }
  return trimmed;
}

const isDirectEntrypoint = (() => {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(resolve(process.argv[1]));
  } catch {
    return import.meta.url === pathToFileURL(resolve(process.argv[1])).href;
  }
})();
const args = isDirectEntrypoint ? process.argv.slice(2) : [];
const parseCliOrExit = (fn) => {
  try {
    return fn();
  } catch (err) {
    console.error(`ERROR: ${err instanceof Error ? err.message : String(err)}`);
    process.exit(2);
  }
};
const parsedCliArgs = parseCliOrExit(() => parseCliArgs(args));
const getArg = (name, defaultVal) => (parsedCliArgs.has(name) ? parsedCliArgs.get(name) : defaultVal);
const WARMUP_RUNS = parseStrictIntArg('--warmup', getArg('--warmup', '3'), 0);
const BENCH_RUNS = parseStrictIntArg('--iterations', getArg('--iterations', '10'), 1);
const COLD_WARMUP_RUNS = parseStrictIntArg('--cold-warmup', getArg('--cold-warmup', '3'), 0);
const COLD_BENCH_RUNS = parseStrictIntArg('--cold-iterations', getArg('--cold-iterations', String(BENCH_RUNS)), 1);
const FIXTURE_FILTER = parseFixtureFilterArg(args); // e.g. "03-medium-code"
export const DEFAULT_SAMPLE_TIMEOUT_MS = parseStrictIntArg(
  'BENCH_SAMPLE_TIMEOUT_MS',
  process.env.BENCH_SAMPLE_TIMEOUT_MS ?? '60000',
  1,
  MAX_TIMER_DELAY_MS
);

// ─── Statistics helpers ──────────────────────────────────────────────────────
function stats(samples) {
  // B32-27: Never report unmeasured empty sample sets as 0 ms, and compute exact singleton
  // variance (`stddev=0, cv=0`) when n === 1 instead of dividing by (n - 1) -> NaN/null!
  if (!Array.isArray(samples) || samples.length === 0) {
    throw new Error('Cannot compute benchmark statistics from an empty sample set');
  }
  const sorted = [...samples].sort((a, b) => a - b);
  const n = sorted.length;
  const mean = sorted.reduce((a, b) => a + b, 0) / n;
  const variance = n > 1 ? sorted.reduce((s, x) => s + (x - mean) ** 2, 0) / (n - 1) : 0;
  const stddev = Math.sqrt(variance);
  const pct = (p) => sorted[Math.min(Math.ceil((p / 100) * n) - 1, n - 1)];
  return {
    n,
    mean: +mean.toFixed(3),
    median: +pct(50).toFixed(3),
    p95: +pct(95).toFixed(3),
    p99: +pct(99).toFixed(3),
    min: +sorted[0].toFixed(3),
    max: +sorted[n - 1].toFixed(3),
    stddev: +stddev.toFixed(3),
    cv: mean > 0 ? +(stddev / mean).toFixed(4) : 0,
  };
}

// ─── Instrumented renderMarkdown ─────────────────────────────────────────────
// B33-29: Instrument actual Markdown parse+render (`t_md_render_ms`), DOM commit (`t_dom_ms`),
// and Mermaid rendering (`t_mermaid_ms`) phases via the renderer's own lifecycle logger bridge
// timestamps (plus DOM mutation fallback for TSV) and verify finite timings before reporting!
export const INSTRUMENT_SCRIPT = `
(function() {
  if (window.__benchmarkInstrumented) return;
  window.__benchmarkInstrumented = true;

  const _originalRender = window.renderMarkdown.bind(window);
  let _activeBench = null;

  const _prevHandler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.logger
    ? window.webkit.messageHandlers.logger
    : null;
  if (!window.webkit) window.webkit = {};
  if (!window.webkit.messageHandlers) window.webkit.messageHandlers = {};
  window.webkit.messageHandlers.logger = {
    postMessage(msg) {
      const now = performance.now();
      if (_activeBench && typeof msg === 'string') {
        const m = msg.match(/^\\[renderMarkdown:(\\d+)\\]\\s+(.+)$/);
        if (m) {
          const id = m[1];
          const phase = m[2];
          if (_activeBench.callId === null && phase.startsWith('START')) {
            _activeBench.callId = id;
            _activeBench.startAt = now;
          } else if (_activeBench.callId === id) {
            if (phase === 'UPDATING DOM innerHTML') {
              _activeBench.updatingDomAt = now;
            } else if (phase === 'DOM UPDATED successfully') {
              _activeBench.domUpdatedAt = now;
            } else if (phase.startsWith('MERMAID START')) {
              _activeBench.mermaidStartAt = now;
              _activeBench.mermaidStarted = true;
            } else if (phase === 'MERMAID COMPLETE') {
              _activeBench.mermaidEndAt = now;
            } else if (phase.startsWith('TSV rendered')) {
              _activeBench.tsvRenderedAt = now;
            } else if (phase === 'COMPLETE') {
              _activeBench.completeAt = now;
            } else if (phase === 'ERROR' || phase.startsWith('ERROR')) {
              _activeBench.hadError = true;
              _activeBench.errorPhase = phase;
            }
          }
        } else if (/\\b(?:Mermaid|Vega|Graphviz|Math|Typst)\\s+render\\s+error\\b/i.test(msg)) {
          _activeBench.hadError = true;
          _activeBench.errorPhase = msg;
        }
      }
      if (_prevHandler && typeof _prevHandler.postMessage === 'function') {
        try { _prevHandler.postMessage(msg); } catch {}
      }
    }
  };

  window.renderMarkdownBench = async function(text, options) {
    const outputDiv = document.getElementById('markdown-preview');
    const isTsv = Boolean(options && options.format === 'tsv');
    const result = {
      t_js_total_start: performance.now(),
      t_md_render_ms: null,
      t_mermaid_ms: null,
      t_dom_ms: null,
      t_js_total_ms: null,
      html_length: 0,
      mermaid_count: 0,
      heap_used_mb: null,
      render_status: null,
      render_generation: null,
      prev_generation: null,
      generation_advanced: false,
      had_error_log: false,
      error_ui_visible: false,
      completed_signal: false,
      has_expected_content: false,
      tsv_row_count: null,
      tsv_min_col_count: null,
      tsv_max_col_count: null,
      tsv_first_header_cell: null,
      tsv_last_row_cells: null,
    };

    const tracker = {
      callId: null,
      startAt: null,
      updatingDomAt: null,
      domUpdatedAt: null,
      mermaidStartAt: null,
      mermaidEndAt: null,
      mermaidStarted: false,
      tsvRenderedAt: null,
      completeAt: null,
      hadError: false,
      errorPhase: null,
    };

    const prevStatus = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
    const prevGen = prevStatus && typeof prevStatus.generation === 'number' ? prevStatus.generation : 0;
    result.prev_generation = prevGen;

    let tsvDomStart = null;
    let tsvDomEnd = null;
    const origAppendChild = outputDiv ? outputDiv.appendChild : null;
    if (isTsv && outputDiv && typeof origAppendChild === 'function') {
      outputDiv.appendChild = function(node) {
        const s = performance.now();
        const ret = origAppendChild.call(this, node);
        const e = performance.now();
        if (tsvDomStart === null) {
          tsvDomStart = s;
          tsvDomEnd = e;
        }
        return ret;
      };
    }

    _activeBench = tracker;
    const callStart = performance.now();
    try {
      await _originalRender(text, options);
    } finally {
      _activeBench = null;
      if (isTsv && outputDiv && typeof origAppendChild === 'function') {
        delete outputDiv.appendChild;
      }
    }
    const callEnd = performance.now();

    result.t_js_total_ms = +(callEnd - callStart).toFixed(3);

    // B15: Inspect render status, error UI, and expected fixture DOM OUTSIDE the timed region!
    const afterStatus = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
    result.render_status = afterStatus && typeof afterStatus.status === 'string' ? afterStatus.status : null;
    result.render_generation = afterStatus && typeof afterStatus.generation === 'number' ? afterStatus.generation : null;
    result.generation_advanced = typeof result.render_generation === 'number' && result.render_generation > prevGen;
    result.had_error_log = tracker.hadError === true;
    const hasQuerySelector = Boolean(outputDiv && typeof outputDiv.querySelector === 'function');
    result.error_ui_visible = Boolean(
      hasQuerySelector &&
      outputDiv.querySelector('.render-error, .error-message, .mermaid-error, .vega-error, .graphviz-error, .katex-error, .math-error, .typst-error, [data-render-error="true"]')
    );
    result.completed_signal = isTsv ? (tracker.tsvRenderedAt !== null) : (tracker.completeAt !== null);
    if (outputDiv && !result.error_ui_visible) {
      if (isTsv) {
        const table = hasQuerySelector ? outputDiv.querySelector('table') : null;
        const tbody = table && typeof table.querySelector === 'function' ? table.querySelector('tbody') : null;
        const rows = tbody && typeof tbody.querySelectorAll === 'function'
          ? Array.from(tbody.querySelectorAll('tr'))
          : (table && typeof table.querySelectorAll === 'function'
            ? Array.from(table.querySelectorAll('tr'))
            : []);
        const rowCellCounts = rows.map(r =>
          typeof r.querySelectorAll === 'function' ? r.querySelectorAll('th, td').length : 0
        );
        result.tsv_row_count = rows.length;
        result.tsv_min_col_count = rowCellCounts.length > 0 ? Math.min(...rowCellCounts) : 0;
        result.tsv_max_col_count = rowCellCounts.length > 0 ? Math.max(...rowCellCounts) : 0;
        if (rows.length > 0 && typeof rows[0].querySelectorAll === 'function') {
          const firstCells = Array.from(rows[0].querySelectorAll('th, td')).map(c => (c.textContent || '').trim());
          result.tsv_first_header_cell = firstCells.length > 0 ? firstCells[0] : null;
          const lastCells = Array.from(rows[rows.length - 1].querySelectorAll('th, td')).map(c => (c.textContent || '').trim());
          result.tsv_last_row_cells = lastCells;
        }
        result.has_expected_content = Boolean(table && rows.length > 0 && result.tsv_min_col_count > 0);
      } else {
        const hasText = (outputDiv.textContent || '').trim().length > 0;
        const hasVisual = Boolean(hasQuerySelector && outputDiv.querySelector('svg, img, math, table, pre, code'));
        result.has_expected_content = outputDiv.innerHTML.trim().length > 0 && (hasText || hasVisual);
      }
    }

    if (tracker.startAt !== null && tracker.updatingDomAt !== null) {
      result.t_md_render_ms = +Math.max(0, tracker.updatingDomAt - tracker.startAt).toFixed(3);
    } else if (isTsv && tracker.startAt !== null && tracker.tsvRenderedAt !== null) {
      const domSpent = (tsvDomStart !== null && tsvDomEnd !== null) ? Math.max(0, tsvDomEnd - tsvDomStart) : 0;
      result.t_md_render_ms = +Math.max(0, (tracker.tsvRenderedAt - tracker.startAt) - domSpent).toFixed(3);
    }

    if (tracker.updatingDomAt !== null && tracker.domUpdatedAt !== null) {
      result.t_dom_ms = +Math.max(0, tracker.domUpdatedAt - tracker.updatingDomAt).toFixed(3);
    } else if (tsvDomStart !== null && tsvDomEnd !== null) {
      result.t_dom_ms = +Math.max(0, tsvDomEnd - tsvDomStart).toFixed(3);
    }

    result.mermaid_count = outputDiv ? outputDiv.querySelectorAll('.mermaid svg').length : 0;
    result.mermaid_phase_observed = (tracker.mermaidStartAt !== null && tracker.mermaidEndAt !== null);
    if (tracker.mermaidStartAt !== null && tracker.mermaidEndAt !== null) {
      result.t_mermaid_ms = +Math.max(0, tracker.mermaidEndAt - tracker.mermaidStartAt).toFixed(3);
    } else if (!tracker.mermaidStarted && result.mermaid_count === 0) {
      result.t_mermaid_ms = 0;
    }

    result.html_length = outputDiv ? outputDiv.innerHTML.length : 0;

    // Heap (Chrome only)
    if (performance.memory) {
      result.heap_used_mb = +(performance.memory.usedJSHeapSize / 1024 / 1024).toFixed(2);
    }

    return result;
  };
})();
`;

const FIXTURE_EXPECTATIONS_PATH = resolve(__dirname, '../fixture-expectations.json');
function loadExpectedMermaidCounts() {
  try {
    const parsed = JSON.parse(readFileSync(FIXTURE_EXPECTATIONS_PATH, 'utf8'));
    if (parsed && typeof parsed.mermaidCounts === 'object' && parsed.mermaidCounts !== null) {
      return Object.freeze({ ...parsed.mermaidCounts });
    }
  } catch {}
  return Object.freeze({
    '05-mermaid.md': 8,
    '07-mixed.md': 2,
  });
}

export const EXPECTED_MERMAID_COUNTS = loadExpectedMermaidCounts();

function loadExpectedTsvFixtures() {
  try {
    const parsed = JSON.parse(readFileSync(FIXTURE_EXPECTATIONS_PATH, 'utf8'));
    if (parsed && typeof parsed.tsvFixtures === 'object' && parsed.tsvFixtures !== null) {
      return Object.freeze({ ...parsed.tsvFixtures });
    }
  } catch {}
  return Object.freeze({
    '09-table.tsv': Object.freeze({
      rowCount: 11,
      columnCount: 7,
      firstHeaderCell: 'id',
      lastRowContains: ['10', 'search-index', 'ap-south', 'ok'],
    }),
  });
}

export const EXPECTED_TSV_FIXTURES = loadExpectedTsvFixtures();

export function validatePhaseTimings(result, fixtureName) {
  // B15, B-15 & R62 B-F19: Reject any render that logged ERROR, displayed error UI, failed to reach
  // completed status on a newly observed generation, omitted expected fixture content (including
  // complete TSV table rows/columns/cells), or rendered fewer/more Mermaid diagrams than declared!
  if (result?.had_error_log === true) {
    throw new Error(`Render logged ERROR for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (result?.error_ui_visible === true) {
    throw new Error(`Render displayed error UI for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (result?.render_status !== 'completed' || result?.generation_advanced !== true) {
    throw new Error(
      `Render did not complete a new generation for ${fixtureName} ` +
      `(status=${JSON.stringify(result?.render_status)}, gen=${JSON.stringify(result?.render_generation)}, prev=${JSON.stringify(result?.prev_generation)})`
    );
  }
  if (result?.completed_signal !== true) {
    throw new Error(`Render did not emit completion event for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (result?.has_expected_content !== true) {
    throw new Error(`Rendered DOM did not contain expected fixture content for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  const expectedTsv = EXPECTED_TSV_FIXTURES[fixtureName];
  if (expectedTsv) {
    if (result?.tsv_row_count !== expectedTsv.rowCount) {
      throw new Error(
        `TSV row count mismatch for ${fixtureName}: expected ${expectedTsv.rowCount}, got ${JSON.stringify(result?.tsv_row_count)}`
      );
    }
    if (
      result?.tsv_min_col_count !== expectedTsv.columnCount
      || result?.tsv_max_col_count !== expectedTsv.columnCount
    ) {
      throw new Error(
        `TSV column count mismatch for ${fixtureName}: expected uniform ${expectedTsv.columnCount} cells/row, got min=${JSON.stringify(result?.tsv_min_col_count)} max=${JSON.stringify(result?.tsv_max_col_count)}`
      );
    }
    if (result?.tsv_first_header_cell !== expectedTsv.firstHeaderCell) {
      throw new Error(
        `TSV first header cell mismatch for ${fixtureName}: expected ${JSON.stringify(expectedTsv.firstHeaderCell)}, got ${JSON.stringify(result?.tsv_first_header_cell)}`
      );
    }
    const lastRow = Array.isArray(result?.tsv_last_row_cells) ? result.tsv_last_row_cells : [];
    for (const token of expectedTsv.lastRowContains || []) {
      if (!lastRow.includes(token)) {
        throw new Error(
          `TSV final row missing expected cell ${JSON.stringify(token)} for ${fixtureName}: got ${JSON.stringify(lastRow)}`
        );
      }
    }
  } else if (fixtureName.endsWith('.tsv')) {
    if (!Number.isInteger(result?.tsv_row_count) || result.tsv_row_count <= 0 || !Number.isInteger(result?.tsv_min_col_count) || result.tsv_min_col_count <= 0) {
      throw new Error(`TSV fixture ${fixtureName} rendered an empty table: ${JSON.stringify(result)}`);
    }
  }
  const expectedMermaid = EXPECTED_MERMAID_COUNTS[fixtureName] ?? 0;
  if (expectedMermaid > 0) {
    if (result?.mermaid_count !== expectedMermaid) {
      throw new Error(
        `Mermaid diagram count mismatch for ${fixtureName}: expected ${expectedMermaid}, got ${JSON.stringify(result?.mermaid_count)}`
      );
    }
    if (result?.mermaid_phase_observed !== true) {
      throw new Error(
        `Missing Mermaid phase timing evidence for ${fixtureName} (expected ${expectedMermaid} diagrams): ${JSON.stringify(result)}`
      );
    }
  }
  const isFiniteNonNeg = (v) => typeof v === 'number' && Number.isFinite(v) && v >= 0;
  if (!isFiniteNonNeg(result?.t_js_total_ms)) {
    throw new Error(`Missing finite t_js_total_ms for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (!isFiniteNonNeg(result?.t_md_render_ms)) {
    throw new Error(`Missing finite t_md_render_ms for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (!isFiniteNonNeg(result?.t_dom_ms)) {
    throw new Error(`Missing finite t_dom_ms for ${fixtureName}: ${JSON.stringify(result)}`);
  }
  if (result.mermaid_count > 0 && !isFiniteNonNeg(result?.t_mermaid_ms)) {
    throw new Error(`Missing finite t_mermaid_ms for Mermaid fixture ${fixtureName} (diagrams=${result.mermaid_count}): ${JSON.stringify(result)}`);
  }
  if (!isFiniteNonNeg(result?.t_mermaid_ms)) {
    throw new Error(`Missing finite t_mermaid_ms for ${fixtureName}: ${JSON.stringify(result)}`);
  }
}

// B20, B17 & B22: Encode once to a UTF-8 Buffer, loop writeSync over the entire unwritten suffix
// rejecting zero-byte stalls, scope fd lifetime strictly to write+fsync (never double-closing on
// rename failure!), publish exclusive archives from completed temp files so a failed write never
// leaves a truncated archive behind, and atomically replace `*-latest.json`.
export function writeAllAndFsyncSync(fd, buf, io = {}) {
  const doWrite = io.writeSync || writeSync;
  const doFsync = io.fsyncSync || fsyncSync;
  let offset = 0;
  while (offset < buf.length) {
    const written = doWrite(fd, buf, offset, buf.length - offset);
    if (!Number.isInteger(written) || written <= 0) {
      throw new Error(`Short/zero-progress writeSync while persisting benchmark report (written=${written}, offset=${offset}/${buf.length})`);
    }
    offset += written;
  }
  doFsync(fd);
}

export function fsyncDirectorySync(dirPath) {
  const dfd = openSync(dirPath, 'r');
  try {
    fsyncSync(dfd);
  } finally {
    closeSync(dfd);
  }
}

export function saveBenchmarkReportAtomic(resultsDir, prefix, report, ioHooks = {}) {
  mkdirSync(resultsDir, { recursive: true });
  const payload = JSON.stringify(report, null, 2);
  const payloadBuf = Buffer.from(payload, 'utf8');
  const timestamp = (report?.meta?.timestamp || new Date().toISOString())
    .slice(0, 19).replace('T', '_').replace(/:/g, '-');
  const doOpen = ioHooks.openSync || openSync;
  const doClose = ioHooks.closeSync || closeSync;
  const doRename = ioHooks.renameSync || renameSync;
  const doUnlink = ioHooks.unlinkSync || unlinkSync;
  const doLink = ioHooks.linkSync || linkSync;
  const doLstat = ioHooks.lstatSync || lstatSync;
  const doReadFile = ioHooks.readFileSync || readFileSync;
  const doFsyncDir = ioHooks.fsyncDirSync || fsyncDirectorySync;

  const writeCompleteTempFile = (tmpPath, bytesBuf = payloadBuf) => {
    const fd = doOpen(tmpPath, 'wx', 0o644);
    try {
      writeAllAndFsyncSync(fd, bytesBuf, ioHooks);
    } catch (err) {
      try { doClose(fd); } catch {}
      try { doUnlink(tmpPath); } catch {}
      throw err;
    }
    // Single close owner: close BEFORE any rename/link so a rename/link failure NEVER double-closes fd (B22)!
    try {
      doClose(fd);
    } catch (err) {
      try { doUnlink(tmpPath); } catch {}
      throw err;
    }
  };

  const writeTempAndRename = ioHooks.writeTempAndRename || ((tmpPath, dstPath) => {
    writeCompleteTempFile(tmpPath);
    try {
      doRename(tmpPath, dstPath);
    } catch (err) {
      try { doUnlink(tmpPath); } catch {}
      throw err;
    }
  });

  // F-12 & R54 B-05: Write, sync, and close a hidden sibling temp file first, then publish it under the
  // final visible archive path with a no-clobber hard-link (`linkSync`) and checked parent-directory
  // `fsync` so readers NEVER observe a partial archive and crash durability is preserved!
  let outPath = null;
  if (ioHooks.writeExclusive) {
    for (let attempt = 0; attempt < 8; attempt++) {
      const suffix = `${process.pid}-${randomBytes(4).toString('hex')}`;
      const candidate = resolve(resultsDir, `${prefix}-${timestamp}-${suffix}.json`);
      try {
        ioHooks.writeExclusive(candidate, payload);
        outPath = candidate;
        break;
      } catch (err) {
        if (err && err.code === 'EEXIST') continue;
        throw err;
      }
    }
  } else {
    const tmpArchive = resolve(resultsDir, `.${prefix}-${timestamp}-${process.pid}-${randomBytes(4).toString('hex')}.tmp`);
    writeCompleteTempFile(tmpArchive);
    try {
      for (let attempt = 0; attempt < 8; attempt++) {
        const suffix = `${process.pid}-${randomBytes(4).toString('hex')}`;
        const candidate = resolve(resultsDir, `${prefix}-${timestamp}-${suffix}.json`);
        try {
          doLink(tmpArchive, candidate);
          outPath = candidate;
          break;
        } catch (err) {
          if (err && err.code === 'EEXIST') continue;
          throw err;
        }
      }
    } finally {
      try { doUnlink(tmpArchive); } catch {}
    }
  }
  if (!outPath) {
    throw new Error(`Failed to allocate unique archive file in ${resultsDir}`);
  }
  // R54 B-05: Sync resultsDir after archive hard-link BEFORE mutating *-latest.json!
  doFsyncDir(resultsDir);

  // R59 B-F21 & R60 B-F08/B-F09: Serialize latest-report snapshot, replace, sync, and compensating
  // rollback under a canonical lock directory INDEPENDENT of per-job TMPDIR (under canonical /tmp
  // scoped by UID so tracked benchmark/results/ stays clean while processes with different TMPDIRs
  // share the exact same lock!). Stage the complete PID file first (handling short writes) and
  // acquire atomically via `linkSync` so a crash before/during write NEVER leaves a 0-byte lock,
  // clean up ONLY the owned inode, and enforce a monotonic deadline on EVERY retry iteration!
  let canonicalResultsDir = resolve(resultsDir);
  try { canonicalResultsDir = realpathSync(resultsDir); } catch {}
  const lockHash = createHash('sha256').update(canonicalResultsDir).update('\0').update(prefix).digest('hex').slice(0, 16);
  const currentUid = typeof process.getuid === 'function' ? process.getuid() : null;
  let commonLockDir = ioHooks.lockDir;
  if (!commonLockDir) {
    let baseTmp = '/tmp';
    try { baseTmp = realpathSync('/tmp'); } catch { baseTmp = tmpdir(); }
    const uidSuffix = currentUid !== null ? `-${currentUid}` : '';
    commonLockDir = resolve(baseTmp, `flux-markdown-bench-locks${uidSuffix}`);
    mkdirSync(commonLockDir, { recursive: true, mode: 0o700 });
    const dirSt = lstatSync(commonLockDir);
    if (dirSt.isSymbolicLink() || !dirSt.isDirectory() || (currentUid !== null && dirSt.uid !== currentUid)) {
      throw new Error(`Unsafe benchmark lock directory at ${commonLockDir}`);
    }
  } else {
    mkdirSync(commonLockDir, { recursive: true, mode: 0o700 });
  }
  const latestLockPath = resolve(commonLockDir, `flux-bench-lock-${prefix}-${lockHash}.lock`);
  const reclaimGuardPath = resolve(commonLockDir, `.flux-bench-reclaim-${prefix}-${lockHash}.guard`);
  const doLockOpen = ioHooks.lockOpenSync || openSync;
  const doLockWrite = ioHooks.lockWriteSync || writeSync;
  const doLockFsync = ioHooks.lockFsyncSync || fsyncSync;
  const doLockClose = ioHooks.lockCloseSync || closeSync;
  const doLockLink = ioHooks.lockLinkSync || linkSync;
  const doLockLstat = ioHooks.lockLstatSync || lstatSync;
  const doLockReadFile = ioHooks.lockReadFileSync || readFileSync;
  const doLockUnlink = ioHooks.lockUnlinkSync || unlinkSync;
  const doKill = ioHooks.killProcess || ((pid, sig) => process.kill(pid, sig));
  const monoNow = ioHooks.monotonicNow || (() => performance.now());
  const wallNow = ioHooks.wallClockNow || (() => Date.now());
  const lockTimeoutMs = Number.isFinite(ioHooks.lockTimeoutMs) && ioHooks.lockTimeoutMs >= 0 ? ioHooks.lockTimeoutMs : 10_000;
  const emptyLockGraceMs = Number.isFinite(ioHooks.emptyLockGraceMs) && ioHooks.emptyLockGraceMs >= 0 ? ioHooks.emptyLockGraceMs : 250;
  const sleepArr = new Int32Array(new SharedArrayBuffer(4));
  const doLockSleep = ioHooks.sleepMs || ((ms) => {
    if (ms > 0) Atomics.wait(sleepArr, 0, 0, Math.ceil(ms));
  });

  const tmpLockPath = resolve(commonLockDir, `.flux-bench-lock-${prefix}-${lockHash}.${process.pid}.${randomBytes(4).toString('hex')}.tmp`);
  let lockOwnedStat = null;
  const latestPath = resolve(resultsDir, `${prefix}-latest.json`);
  try {
    // Stage complete PID payload into private temp file before atomic `linkSync` acquisition!
    const pidBuf = Buffer.from(`${process.pid}\n`, 'utf8');
    let lfd = doLockOpen(tmpLockPath, 'wx', 0o600);
    try {
      let writtenTotal = 0;
      while (writtenTotal < pidBuf.length) {
        const n = doLockWrite(lfd, pidBuf, writtenTotal, pidBuf.length - writtenTotal);
        if (!Number.isInteger(n) || n <= 0) {
          throw new Error(`Short/zero-progress writeSync while staging benchmark lock ${tmpLockPath}`);
        }
        writtenTotal += n;
      }
      doLockFsync(lfd);
    } catch (stageErr) {
      try { doLockClose(lfd); } catch {}
      lfd = null;
      throw stageErr;
    }
    const closeLfd = lfd;
    lfd = null;
    doLockClose(closeLfd);
    const stagedLockStat = doLockLstat(tmpLockPath);

    const isStaleLockFile = (lockFilePath) => {
      const stBefore = doLockLstat(lockFilePath);
      const rawOwner = String(doLockReadFile(lockFilePath, 'utf8')).trim();
      const parsedPid = /^\d+$/.test(rawOwner) ? Number.parseInt(rawOwner, 10) : Number.NaN;
      let canReclaim = false;
      if (Number.isInteger(parsedPid) && parsedPid > 1) {
        try {
          doKill(parsedPid, 0);
        } catch (killErr) {
          if (killErr && killErr.code === 'ESRCH') {
            canReclaim = true;
          }
        }
      } else {
        const ageMs = wallNow() - (stBefore.mtimeMs ?? 0);
        if (ageMs >= emptyLockGraceMs) {
          canReclaim = true;
        }
      }
      return { stBefore, canReclaim };
    };

    const lockDeadline = monoNow() + lockTimeoutMs;
    while (true) {
      try {
        doLockLink(tmpLockPath, latestLockPath);
        lockOwnedStat = { dev: stagedLockStat.dev, ino: stagedLockStat.ino };
        break;
      } catch (lockErr) {
        if (!lockErr || lockErr.code !== 'EEXIST') {
          throw lockErr;
        }
        // R61 B-F15: Serialize stale-lock inspection, unlink, and replacement under an atomic
        // O_CREAT|O_EXCL reclaim guard so two concurrent processes inspecting the same dead lock
        // can NEVER both reclaim and unlink the other's live lock!
        let unlinkedStale = false;
        let acquiredViaGuard = false;
        let guardHeld = false;
        let guardOwnedStat = null;
        try {
          let gfd = null;
          try {
            gfd = doLockOpen(reclaimGuardPath, 'wx', 0o600);
            try {
              doLockWrite(gfd, pidBuf, 0, pidBuf.length);
            } finally {
              doLockClose(gfd);
              gfd = null;
            }
            guardOwnedStat = doLockLstat(reclaimGuardPath);
            guardHeld = true;
          } catch (gErr) {
            if (gfd !== null) {
              try { doLockClose(gfd); } catch {}
              gfd = null;
            }
            if (gErr && gErr.code === 'EEXIST') {
              // Reclaim an abandoned guard only if its owner is dead/empty AND past grace!
              try {
                const { stBefore: gst, canReclaim: guardStale } = isStaleLockFile(reclaimGuardPath);
                const guardAgeMs = wallNow() - (gst.mtimeMs ?? 0);
                if (guardStale && guardAgeMs >= Math.max(emptyLockGraceMs, 1000)) {
                  const gstCheck = doLockLstat(reclaimGuardPath);
                  if (gstCheck.dev === gst.dev && gstCheck.ino === gst.ino) {
                    try { doLockUnlink(reclaimGuardPath); } catch {}
                  }
                }
              } catch {}
            }
          }
          if (guardHeld) {
            try {
              const { stBefore, canReclaim } = isStaleLockFile(latestLockPath);
              if (canReclaim) {
                const stCheck = doLockLstat(latestLockPath);
                if (stCheck.dev === stBefore.dev && stCheck.ino === stBefore.ino) {
                  try {
                    doLockUnlink(latestLockPath);
                    unlinkedStale = true;
                  } catch {
                    unlinkedStale = false;
                  }
                }
              }
              if (unlinkedStale) {
                try {
                  doLockLink(tmpLockPath, latestLockPath);
                  lockOwnedStat = { dev: stagedLockStat.dev, ino: stagedLockStat.ino };
                  acquiredViaGuard = true;
                } catch (reLinkErr) {
                  if (!reLinkErr || reLinkErr.code !== 'EEXIST') {
                    throw reLinkErr;
                  }
                }
              }
            } catch (inspectErr) {
              if (inspectErr && inspectErr.code === 'ENOENT') {
                // Lock disappeared just before inspection; retry link immediately.
                unlinkedStale = true;
              }
            }
          }
        } finally {
          if (guardHeld) {
            try {
              const curGuardSt = doLockLstat(reclaimGuardPath);
              if (!guardOwnedStat || (curGuardSt.dev === guardOwnedStat.dev && curGuardSt.ino === guardOwnedStat.ino)) {
                doLockUnlink(reclaimGuardPath);
              }
            } catch {}
          }
        }
        if (acquiredViaGuard) {
          break;
        }
        const remainingMs = lockDeadline - monoNow();
        if (remainingMs <= 0) {
          throw new Error(`Timed out waiting for latest benchmark report lock ${latestLockPath}`);
        }
        if (!unlinkedStale) {
          doLockSleep(Math.min(10, remainingMs));
          if (monoNow() >= lockDeadline) {
            throw new Error(`Timed out waiting for latest benchmark report lock ${latestLockPath}`);
          }
        }
      }
    }

    // R59 B-F20: Treat ONLY confirmed ENOENT as absent; abort BEFORE replacing latestPath if the
    // incumbent cannot be inspected, is not a regular file, or cannot be fully read!
    let hadPriorLatest = false;
    let priorLatestBuf = null;
    try {
      const st = doLstat(latestPath);
      if (st.isSymbolicLink() || !st.isFile()) {
        throw new Error(`Existing latest benchmark report at ${latestPath} is not a regular file; refusing replacement`);
      }
      hadPriorLatest = true;
      priorLatestBuf = doReadFile(latestPath);
    } catch (snapErr) {
      if (!snapErr || snapErr.code !== 'ENOENT') {
        throw snapErr;
      }
    }

    const tmpLatest = resolve(resultsDir, `.${prefix}-latest.${process.pid}.${randomBytes(4).toString('hex')}.tmp`);
    let placedIdentity = null;
    if (ioHooks.writeTempAndRename) {
      writeTempAndRename(tmpLatest, latestPath, payload);
      try {
        const pst = doLstat(latestPath);
        placedIdentity = { dev: pst.dev, ino: pst.ino };
      } catch {}
    } else {
      writeCompleteTempFile(tmpLatest);
      try {
        const tst = doLstat(tmpLatest);
        placedIdentity = { dev: tst.dev, ino: tst.ino };
      } catch (statErr) {
        try { doUnlink(tmpLatest); } catch {}
        throw statErr;
      }
      try {
        doRename(tmpLatest, latestPath);
      } catch (err) {
        try { doUnlink(tmpLatest); } catch {}
        throw err;
      }
    }

    try {
      doFsyncDir(resultsDir);
    } catch (err) {
      // R56 F-02, R59 B-F21/B-F22 & R60 B-F08: Require a verified placement identity AND confirm
      // live `latestPath` STILL matches our inode before compensation (failing CLOSED on ANY
      // unreadable live stat error!), then quarantine + verify displaced inode before replacing
      // exclusively with `linkSync` so a racing writer B is NEVER overwritten or unlinked!
      let interveningWriterPreserved = false;
      let liveIdentityUnreadable = false;
      let liveStatErr = null;
      if (!placedIdentity) {
        interveningWriterPreserved = true;
        liveIdentityUnreadable = true;
      } else {
        try {
          const liveSt = doLstat(latestPath);
          if (liveSt.dev !== placedIdentity.dev || liveSt.ino !== placedIdentity.ino) {
            interveningWriterPreserved = true;
          }
        } catch (liveErr) {
          interveningWriterPreserved = true;
          if (!liveErr || liveErr.code !== 'ENOENT') {
            liveIdentityUnreadable = true;
            liveStatErr = liveErr;
          }
        }
      }
      if (interveningWriterPreserved) {
        const detail = liveIdentityUnreadable
          ? `live report identity at ${latestPath} could not be verified (${liveStatErr?.message || 'missing placed identity'}) so rollback was skipped to avoid clobbering a newer publication`
          : `intervening writer replaced ${latestPath} so rollback was skipped to preserve newer publication`;
        const preservedErr = new Error(
          `Latest report directory sync failed (${err?.message || String(err)}); ${detail}`
        );
        preservedErr.code = err?.code || 'EIO';
        preservedErr.interveningWriterPreserved = true;
        if (liveIdentityUnreadable) preservedErr.liveIdentityUnreadable = true;
        preservedErr.cause = err;
        throw preservedErr;
      }

      if (typeof ioHooks.afterRollbackOwnershipCheck === 'function') {
        ioHooks.afterRollbackOwnershipCheck(latestPath);
      }

      let rollbackErr = null;
      let racePreservedCompeting = false;
      let preservedCompetingPath = null;
      let preservedPriorBackupPath = null;
      let preservedPriorBackupIdentity = null;
      try {
        let rbTmp = null;
        let rbIdentity = null;
        if (hadPriorLatest && priorLatestBuf !== null) {
          rbTmp = resolve(resultsDir, `.${prefix}-latest-rb.${process.pid}.${randomBytes(4).toString('hex')}.tmp`);
          const rbFd = doOpen(rbTmp, 'wx', 0o644);
          try {
            writeAllAndFsyncSync(rbFd, priorLatestBuf, ioHooks);
          } catch (rbWriteErr) {
            try { doClose(rbFd); } catch {}
            try { doUnlink(rbTmp); } catch {}
            throw rbWriteErr;
          }
          try {
            doClose(rbFd);
          } catch (rbCloseErr) {
            try { doUnlink(rbTmp); } catch {}
            throw rbCloseErr;
          }
          try {
            const rbSt = doLstat(rbTmp);
            rbIdentity = { dev: rbSt.dev, ino: rbSt.ino, size: rbSt.size ?? priorLatestBuf.length };
          } catch {
            rbIdentity = { size: priorLatestBuf.length };
          }
        }

        // Quarantine whatever currently occupies `latestPath` and verify its inode BEFORE restoring
        // `rbTmp` exclusively or unlinking our displaced file!
        const qPath = resolve(resultsDir, `.${prefix}-latest-q.${process.pid}.${randomBytes(4).toString('hex')}.tmp`);
        try {
          doRename(latestPath, qPath);
        } catch (qRenameErr) {
          if (qRenameErr && qRenameErr.code === 'ENOENT') {
            if (rbTmp) { try { doUnlink(rbTmp); } catch {} }
            racePreservedCompeting = true;
          } else {
            // R61 B-F16: Preserve synced `rbTmp` on non-ENOENT quarantine rename failure!
            if (rbTmp) {
              preservedPriorBackupPath = rbTmp;
              preservedPriorBackupIdentity = rbIdentity;
            }
            throw qRenameErr;
          }
        }

        if (!racePreservedCompeting) {
          let qMatchesOurs = false;
          try {
            const qSt = doLstat(qPath);
            qMatchesOurs = (qSt.dev === placedIdentity.dev && qSt.ino === placedIdentity.ino);
          } catch {
            qMatchesOurs = false;
          }
          if (!qMatchesOurs) {
            // Racing writer B replaced `latestPath` AFTER our pre-check! Restore B exclusively!
            if (rbTmp) { try { doUnlink(rbTmp); } catch {} }
            try {
              doLink(qPath, latestPath);
              try { doUnlink(qPath); } catch {}
              try { doFsyncDir(resultsDir); } catch {}
            } catch {
              preservedCompetingPath = qPath;
            }
            racePreservedCompeting = true;
          } else if (hadPriorLatest && rbTmp) {
            // R61 B-F16: Preserve synced `rbTmp` on ANY non-EEXIST restoration failure or
            // post-restore directory sync failure; unlink `rbTmp` ONLY after BOTH `doLink`
            // AND `doFsyncDir(resultsDir)` succeed!
            try {
              doLink(rbTmp, latestPath);
            } catch (rbLinkErr) {
              try { doUnlink(qPath); } catch {}
              if (rbLinkErr && rbLinkErr.code === 'EEXIST') {
                try { doUnlink(rbTmp); } catch {}
                racePreservedCompeting = true;
              } else {
                preservedPriorBackupPath = rbTmp;
                preservedPriorBackupIdentity = rbIdentity;
                throw rbLinkErr;
              }
            }
            if (!racePreservedCompeting) {
              try { doUnlink(qPath); } catch {}
              try {
                doFsyncDir(resultsDir);
              } catch (rbSyncErr) {
                preservedPriorBackupPath = rbTmp;
                preservedPriorBackupIdentity = rbIdentity;
                throw rbSyncErr;
              }
              try { doUnlink(rbTmp); } catch {}
            }
          } else {
            try { doUnlink(qPath); } catch {}
            doFsyncDir(resultsDir);
          }
        }
      } catch (rbErr) {
        rollbackErr = rbErr;
      }
      if (racePreservedCompeting) {
        const preservedErr = new Error(
          `Latest report directory sync failed (${err?.message || String(err)}); competing writer raced before rollback ` +
          (preservedCompetingPath ? `and was preserved at ${preservedCompetingPath}` : `and was preserved untouched at ${latestPath}`)
        );
        preservedErr.code = err?.code || 'EIO';
        preservedErr.interveningWriterPreserved = true;
        if (preservedCompetingPath) preservedErr.preservedCompetingPath = preservedCompetingPath;
        preservedErr.cause = err;
        throw preservedErr;
      }
      if (rollbackErr) {
        const unresolvedPath = resolve(
          resultsDir,
          `.${prefix}-latest-rollback-unresolved.${process.pid}.${randomBytes(4).toString('hex')}.json`
        );
        const unresolvedPayload = {
          status: 'rollback-durability-unresolved',
          latestPath,
          hadPriorLatest,
          primaryError: err?.message || String(err),
          rollbackError: rollbackErr?.message || String(rollbackErr),
        };
        if (preservedPriorBackupPath) {
          unresolvedPayload.preservedPriorBackupPath = preservedPriorBackupPath;
          if (preservedPriorBackupIdentity) {
            unresolvedPayload.preservedPriorBackupIdentity = preservedPriorBackupIdentity;
          }
        }
        const artifactBuf = Buffer.from(
          JSON.stringify(unresolvedPayload, null, 2) + '\n',
          'utf8'
        );
        // R59 B-F22: Report artifact as retained ONLY after checked write, fsync, close, AND
        // parent-directory sync; otherwise surface the creation/sync error explicitly!
        let artifactWriteErr = null;
        let artifactDirSyncErr = null;
        let artifactFileWritten = false;
        let afd = null;
        try {
          afd = doOpen(unresolvedPath, 'wx', 0o644);
          try {
            writeAllAndFsyncSync(afd, artifactBuf, ioHooks);
          } catch (wErr) {
            try { doClose(afd); } catch {}
            afd = null;
            try { doUnlink(unresolvedPath); } catch {}
            throw wErr;
          }
          const closeFd = afd;
          afd = null;
          try {
            doClose(closeFd);
          } catch (cErr) {
            try { doUnlink(unresolvedPath); } catch {}
            throw cErr;
          }
          artifactFileWritten = true;
          try {
            doFsyncDir(resultsDir);
          } catch (dsErr) {
            artifactDirSyncErr = dsErr;
          }
        } catch (createErr) {
          if (afd !== null) {
            try { doClose(afd); } catch {}
            try { doUnlink(unresolvedPath); } catch {}
          }
          artifactWriteErr = createErr;
        }
        const rbMsg = rollbackErr?.message || String(rollbackErr);
        let detail;
        let reportedArtifactPath = null;
        let durabilityConfirmed = false;
        if (artifactFileWritten && !artifactDirSyncErr) {
          reportedArtifactPath = unresolvedPath;
          durabilityConfirmed = true;
          detail = `retained unresolved rollback artifact ${unresolvedPath}`;
        } else if (artifactFileWritten && artifactDirSyncErr) {
          reportedArtifactPath = unresolvedPath;
          durabilityConfirmed = false;
          detail = `wrote unresolved rollback artifact at ${unresolvedPath} (directory sync unconfirmed: ${artifactDirSyncErr?.message || String(artifactDirSyncErr)})`;
        } else {
          reportedArtifactPath = null;
          durabilityConfirmed = false;
          detail = `unresolved rollback artifact unavailable (${artifactWriteErr?.message || String(artifactWriteErr)})`;
        }
        const unresolved = new Error(
          `Latest report directory sync failed and rollback durability sync failed (${rbMsg}); ${detail}` +
          (preservedPriorBackupPath ? `; preserved prior report copy at ${preservedPriorBackupPath}` : '')
        );
        unresolved.code = err?.code || rollbackErr?.code || 'EIO';
        unresolved.unresolvedRollbackArtifact = reportedArtifactPath;
        unresolved.unresolvedRollbackArtifactDurabilityConfirmed = durabilityConfirmed;
        if (preservedPriorBackupPath) {
          unresolved.preservedPriorBackupPath = preservedPriorBackupPath;
          if (preservedPriorBackupIdentity) {
            unresolved.preservedPriorBackupIdentity = preservedPriorBackupIdentity;
          }
        }
        if (artifactWriteErr) unresolved.unresolvedRollbackArtifactError = artifactWriteErr;
        else if (artifactDirSyncErr) unresolved.unresolvedRollbackArtifactError = artifactDirSyncErr;
        unresolved.cause = err;
        throw unresolved;
      }
      throw err;
    }
  } finally {
    try { doLockUnlink(tmpLockPath); } catch {}
    if (lockOwnedStat) {
      try {
        const curLockSt = doLockLstat(latestLockPath);
        if (curLockSt.dev === lockOwnedStat.dev && curLockSt.ino === lockOwnedStat.ino) {
          doLockUnlink(latestLockPath);
        }
      } catch {}
    }
  }
  return { outPath, latestPath };
}

// R41 F-20, R43 F-19 & R45 F-22: Bounded single page-close helper enforcing Node's 32-bit timer
// ceiling via validateTimerTimeoutMs, preventing double close() calls AND propagating a distinct
// cleanup error on rejection or timeout so leaked pages never silently overwrite benchmark results!
export async function closePageBounded(page, closeTimeoutMs = 2000) {
  const effectiveTimeout = validateTimerTimeoutMs('closeTimeoutMs', closeTimeoutMs, 2000);
  if (!page || typeof page.close !== 'function') return;
  if (page.__fluxClosePromise) {
    return await page.__fluxClosePromise;
  }
  page.__fluxCloseAttempted = true;
  const runClose = (async () => {
    let timer = null;
    const rawClose = Promise.resolve().then(() => page.close());
    // Prevent an unhandled rejection if timeout settles before a late close() rejection.
    rawClose.catch(() => {});
    try {
      await Promise.race([
        rawClose.catch((err) => {
          const wrapped = new Error(`Benchmark page cleanup failed: ${err?.message || String(err)}`);
          wrapped.code = 'BENCH_PAGE_CLEANUP_FAILED';
          wrapped.cause = err;
          throw wrapped;
        }),
        new Promise((_, rejectClose) => {
          timer = setTimeout(() => {
            const timeoutErr = new Error(`Benchmark page cleanup timed out after ${effectiveTimeout}ms`);
            timeoutErr.code = 'BENCH_PAGE_CLEANUP_TIMEOUT';
            rejectClose(timeoutErr);
          }, effectiveTimeout);
        }),
      ]);
    } finally {
      if (timer !== null) clearTimeout(timer);
    }
  })();
  // Attach no-op handler so caching a rejected promise across calls never emits unhandledRejection.
  runClose.catch(() => {});
  page.__fluxClosePromise = runClose;
  return await runClose;
}

// R43 F-19 & R45 F-22: Bounded browser shutdown enforcing Node's 32-bit timer ceiling via
// validateTimerTimeoutMs and propagating rejection or timeout as a distinct cleanup error so
// benchmark publication is withheld whenever browser teardown fails.
export async function closeBrowserBounded(browser, closeTimeoutMs = 5000) {
  const effectiveTimeout = validateTimerTimeoutMs('closeTimeoutMs', closeTimeoutMs, 5000);
  if (!browser || typeof browser.close !== 'function') return;
  let timer = null;
  const rawClose = Promise.resolve().then(() => browser.close());
  rawClose.catch(() => {});
  try {
    await Promise.race([
      rawClose.catch((err) => {
        const wrapped = new Error(`Benchmark browser cleanup failed: ${err?.message || String(err)}`);
        wrapped.code = 'BENCH_BROWSER_CLEANUP_FAILED';
        wrapped.cause = err;
        throw wrapped;
      }),
      new Promise((_, rejectClose) => {
        timer = setTimeout(() => {
          const timeoutErr = new Error(`Benchmark browser cleanup timed out after ${effectiveTimeout}ms`);
          timeoutErr.code = 'BENCH_BROWSER_CLEANUP_TIMEOUT';
          rejectClose(timeoutErr);
        }, effectiveTimeout);
      }),
    ]);
  } finally {
    if (timer !== null) clearTimeout(timer);
  }
}

// ─── Run one fixture on an existing page ─────────────────────────────────────
// R40 F-09 & R41 F-20: Bound instrumentation AND render under one Node-side deadline, performing
// at most ONE bounded close on timeout so stalled evaluate() or close() can never hang the runner!
export async function measureOnPage(page, fixtureContent, fixtureName, measureOptions = {}) {
  const iterationLabel = String(measureOptions?.iterationLabel || 'sample');
  const timeoutMs = validateTimerTimeoutMs('timeoutMs', measureOptions?.timeoutMs, DEFAULT_SAMPLE_TIMEOUT_MS);
  const closeTimeoutMs = validateTimerTimeoutMs('closeTimeoutMs', measureOptions?.closeTimeoutMs, 2000);

  const sampleWork = (async () => {
    // Inject instrumentation under the sample deadline if not done
    const instrumented = await page.evaluate(() => window.__benchmarkInstrumented === true);
    if (!instrumented) {
      await page.evaluate(INSTRUMENT_SCRIPT);
    }

    const options = fixtureName.endsWith('.tsv')
      ? { theme: 'light', context: 'quicklook', format: 'tsv' }
      : { theme: 'light', context: 'quicklook' };

    return await page.evaluate(
      async ({ text, opts }) => {
        return await window.renderMarkdownBench(text, opts);
      },
      { text: fixtureContent, opts: options }
    );
  })();

  let timer = null;
  let timedOut = false;
  const timeoutPromise = new Promise((_, reject) => {
    timer = setTimeout(() => {
      timedOut = true;
      reject(
        new Error(
          `Benchmark render sample timed out after ${timeoutMs}ms for ${fixtureName} [${iterationLabel}]`
        )
      );
    }, timeoutMs);
  });

  let result;
  try {
    result = await Promise.race([sampleWork, timeoutPromise]);
  } catch (err) {
    if (timedOut) {
      // Prevent an unhandled rejection if closing the page rejects the pending evaluate() call.
      sampleWork.catch(() => {});
      await closePageBounded(page, closeTimeoutMs).catch(() => {});
    }
    throw err;
  } finally {
    if (timer !== null) {
      clearTimeout(timer);
    }
  }

  validatePhaseTimings(result, fixtureName);
  return result;
}

// ─── Wait for renderer to be ready (R42 F-21: 3rd-arg options + Node-side deadline) ──
async function waitForRenderer(page, timeoutMs = 15000) {
  const effectiveTimeout = Number.isFinite(timeoutMs) && timeoutMs > 0 ? timeoutMs : 15000;
  const deadline = Date.now() + effectiveTimeout;
  let timer = null;
  const waitWork = (async () => {
    await page.waitForFunction(
      () => typeof window.renderMarkdown === 'function',
      undefined,
      { timeout: effectiveTimeout }
    );
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      throw new Error(`Renderer readiness timed out after ${effectiveTimeout}ms`);
    }
    if (typeof page.waitForTimeout === 'function') {
      await page.waitForTimeout(Math.min(100, remaining));
    }
  })();
  const timeoutPromise = new Promise((_, reject) => {
    timer = setTimeout(() => {
      reject(new Error(`Renderer readiness timed out after ${effectiveTimeout}ms`));
    }, effectiveTimeout);
  });
  try {
    await Promise.race([waitWork, timeoutPromise]);
  } catch (err) {
    waitWork.catch(() => {});
    throw err;
  } finally {
    if (timer !== null) clearTimeout(timer);
  }
}

async function createAndPreparePageBounded(browser, baseUrl, fixtureName, label, timeoutMs, closeTimeoutMs) {
  const effectiveTimeout = validateTimerTimeoutMs('timeoutMs', timeoutMs, DEFAULT_SAMPLE_TIMEOUT_MS);
  const effectiveCloseTimeout = validateTimerTimeoutMs('closeTimeoutMs', closeTimeoutMs, 2000);
  const deadline = Date.now() + effectiveTimeout;
  let page = null;
  let timedOut = false;

  const newPagePromise = Promise.resolve().then(() => browser.newPage());
  let newPageTimer = null;
  try {
    page = await Promise.race([
      newPagePromise,
      new Promise((_, reject) => {
        newPageTimer = setTimeout(() => {
          timedOut = true;
          reject(new Error(`Page creation timed out after ${effectiveTimeout}ms for ${fixtureName} [${label}]`));
        }, effectiveTimeout);
      }),
    ]);
  } catch (err) {
    if (timedOut) {
      newPagePromise
        .then((latePage) => {
          if (latePage) return closePageBounded(latePage, effectiveCloseTimeout);
        })
        .catch(() => {});
    }
    throw err;
  } finally {
    if (newPageTimer !== null) clearTimeout(newPageTimer);
  }

  try {
    const gotoRemaining = deadline - Date.now();
    if (gotoRemaining <= 0) {
      throw new Error(`Page setup timed out before navigation for ${fixtureName} [${label}]`);
    }
    let gotoTimer = null;
    const gotoWork = Promise.resolve().then(() => page.goto(baseUrl, { timeout: gotoRemaining }));
    try {
      await Promise.race([
        gotoWork,
        new Promise((_, reject) => {
          gotoTimer = setTimeout(() => {
            reject(new Error(`Page navigation timed out after ${gotoRemaining}ms for ${fixtureName} [${label}]`));
          }, gotoRemaining);
        }),
      ]);
    } catch (err) {
      gotoWork.catch(() => {});
      throw err;
    } finally {
      if (gotoTimer !== null) clearTimeout(gotoTimer);
    }

    const readyRemaining = deadline - Date.now();
    if (readyRemaining <= 0) {
      throw new Error(`Renderer readiness timed out before check for ${fixtureName} [${label}]`);
    }
    await waitForRenderer(page, readyRemaining);
    return page;
  } catch (err) {
    await closePageBounded(page, effectiveCloseTimeout).catch(() => {});
    throw err;
  }
}

// ─── Benchmark a single fixture ──────────────────────────────────────────────
export async function benchmarkFixture(browser, baseUrl, fixturePath, fixtureName, runtimeOptions = {}) {
  const content = readFileSync(fixturePath, 'utf8');
  const contentLengthKB = (Buffer.byteLength(content, 'utf8') / 1024).toFixed(1);
  const sampleTimeoutMs = validateTimerTimeoutMs('timeoutMs', runtimeOptions?.timeoutMs, DEFAULT_SAMPLE_TIMEOUT_MS);
  const closeTimeoutMs = validateTimerTimeoutMs('closeTimeoutMs', runtimeOptions?.closeTimeoutMs, 2000);
  const coldWarmupRuns = runtimeOptions?.coldWarmupRuns ?? COLD_WARMUP_RUNS;
  const coldBenchRuns = runtimeOptions?.coldBenchRuns ?? COLD_BENCH_RUNS;
  const warmupRuns = runtimeOptions?.warmupRuns ?? WARMUP_RUNS;
  const benchRuns = runtimeOptions?.benchRuns ?? BENCH_RUNS;

  console.log(`\n  📄 ${fixtureName} (${contentLengthKB} KB)`);

  const coldSamples = [];
  const warmSamples = [];
  const allRuns = [];

  // ── COLD runs (new page per iteration; B32-27: decouple cold sample count from warmup!) ──
  console.log(`     Cold runs (${coldWarmupRuns} browser warmup + ${coldBenchRuns} measured)...`);
  const coldTotal = COLD_WARMUP_RUNS + COLD_BENCH_RUNS;
  const effectiveColdTotal = (runtimeOptions?.coldWarmupRuns !== undefined || runtimeOptions?.coldBenchRuns !== undefined)
    ? (coldWarmupRuns + coldBenchRuns)
    : coldTotal;
  for (let i = 0; i < effectiveColdTotal; i++) {
    const tag = i < coldWarmupRuns ? `cold-warmup-${i}` : `cold-${i - coldWarmupRuns}`;
    const page = await createAndPreparePageBounded(browser, baseUrl, fixtureName, tag, sampleTimeoutMs, closeTimeoutMs);
    let result;
    let sampleErr = null;
    try {
      result = await measureOnPage(page, content, fixtureName, {
        iterationLabel: tag,
        timeoutMs: sampleTimeoutMs,
        closeTimeoutMs,
      });
    } catch (err) {
      sampleErr = err;
    }
    try {
      await closePageBounded(page, closeTimeoutMs);
    } catch (cleanupErr) {
      if (!sampleErr) throw cleanupErr;
    }
    if (sampleErr) throw sampleErr;

    if (i >= coldWarmupRuns) {
      coldSamples.push(result.t_js_total_ms);
      allRuns.push({ run_type: 'cold', iteration: i - coldWarmupRuns, ...result });
    }

    process.stdout.write(`     [${tag}] ${result.t_js_total_ms.toFixed(1)}ms\n`);
  }

  // ── WARM runs (same page, multiple renders) ──────────────────────────────
  console.log(`     Warm runs (${warmupRuns} warmup + ${benchRuns} measured)...`);
  const warmPage = await createAndPreparePageBounded(browser, baseUrl, fixtureName, 'warm-setup', sampleTimeoutMs, closeTimeoutMs);
  let warmErr = null;
  try {
    // Warmup on the warm page
    for (let i = 0; i < warmupRuns; i++) {
      const result = await measureOnPage(warmPage, content, fixtureName, {
        iterationLabel: `warmup-${i}`,
        timeoutMs: sampleTimeoutMs,
        closeTimeoutMs,
      });
      process.stdout.write(`     [warmup-${i}] ${result.t_js_total_ms.toFixed(1)}ms\n`);
    }

    // Measured warm runs
    for (let i = 0; i < benchRuns; i++) {
      const result = await measureOnPage(warmPage, content, fixtureName, {
        iterationLabel: `warm-${i}`,
        timeoutMs: sampleTimeoutMs,
        closeTimeoutMs,
      });
      warmSamples.push(result.t_js_total_ms);
      allRuns.push({ run_type: 'warm', iteration: i, ...result });
      process.stdout.write(`     [warm-${i}] ${result.t_js_total_ms.toFixed(1)}ms\n`);
    }
  } catch (err) {
    warmErr = err;
  }
  try {
    await closePageBounded(warmPage, closeTimeoutMs);
  } catch (cleanupErr) {
    if (!warmErr) throw cleanupErr;
  }
  if (warmErr) throw warmErr;

  const mermaidCount = allRuns.find(r => r.run_type === 'warm')?.mermaid_count ?? 0;
  const htmlLengthKB = ((allRuns.find(r => r.run_type === 'warm')?.html_length ?? 0) / 1024).toFixed(1);
  const coldRunsData = allRuns.filter(r => r.run_type === 'cold');
  const warmRunsData = allRuns.filter(r => r.run_type === 'warm');

  return {
    fixture: fixtureName,
    content_length_kb: parseFloat(contentLengthKB),
    html_length_kb: parseFloat(htmlLengthKB),
    mermaid_diagrams: mermaidCount,
    cold: stats(coldSamples),
    warm: stats(warmSamples),
    cold_phases: {
      md_render_ms: stats(coldRunsData.map(r => r.t_md_render_ms)),
      dom_ms: stats(coldRunsData.map(r => r.t_dom_ms)),
      mermaid_ms: stats(coldRunsData.map(r => r.t_mermaid_ms)),
    },
    warm_phases: {
      md_render_ms: stats(warmRunsData.map(r => r.t_md_render_ms)),
      dom_ms: stats(warmRunsData.map(r => r.t_dom_ms)),
      mermaid_ms: stats(warmRunsData.map(r => r.t_mermaid_ms)),
    },
    raw_runs: allRuns,
  };
}

// R62 B-F23: Bounded HTTP server shutdown awaiting completion callback (or returned Promise)
// under a finite timer deadline and propagating synchronous or asynchronous close errors BEFORE
// publishing results.
export async function closeServerBounded(server, closeTimeoutMs = 5000) {
  const effectiveTimeout = validateTimerTimeoutMs('serverCloseTimeoutMs', closeTimeoutMs, 5000);
  if (!server || typeof server.close !== 'function') return;
  let timer = null;
  const rawClose = new Promise((resolveClose, rejectClose) => {
    let settled = false;
    const finishOk = () => {
      if (!settled) { settled = true; resolveClose(); }
    };
    const finishErr = (err) => {
      if (!settled) { settled = true; rejectClose(err); }
    };
    try {
      const expectsCallback = typeof server.listening === 'boolean' || server.close.length >= 1;
      if (expectsCallback) {
        const ret = server.close((err) => {
          if (err) finishErr(err);
          else finishOk();
        });
        if (ret && typeof ret.then === 'function') {
          ret.then(finishOk, finishErr);
        }
      } else {
        const ret = server.close();
        if (ret && typeof ret.then === 'function') {
          ret.then(finishOk, finishErr);
        } else {
          finishOk();
        }
      }
    } catch (syncErr) {
      finishErr(syncErr);
    }
  });
  rawClose.catch(() => {});
  try {
    await Promise.race([
      rawClose.catch((err) => {
        const wrapped = new Error(`Benchmark HTTP server cleanup failed: ${err?.message || String(err)}`);
        wrapped.code = 'BENCH_SERVER_CLEANUP_FAILED';
        wrapped.cause = err;
        throw wrapped;
      }),
      new Promise((_, rejectTimeout) => {
        timer = setTimeout(() => {
          const timeoutErr = new Error(`Benchmark HTTP server cleanup timed out after ${effectiveTimeout}ms`);
          timeoutErr.code = 'BENCH_SERVER_CLEANUP_TIMEOUT';
          rejectTimeout(timeoutErr);
        }, effectiveTimeout);
      }),
    ]);
  } finally {
    if (timer !== null) clearTimeout(timer);
  }
}

// R43 F-19, R45 F-22 & R62 B-F23: Exported suite runner owning BOTH browser and HTTP server
// cleanup in one scope (even when timer options are invalid!), awaiting bounded HTTP server
// shutdown and propagating cleanup failures BEFORE any report is published!
export async function runFixturesWithBrowserCleanup(
  browser,
  server,
  baseUrl,
  fixtures,
  runtimeOptions = {}
) {
  let browserCloseTimeoutMs = 5000;
  let serverCloseTimeoutMs = 5000;
  const results = [];
  let runErr = null;
  let cleanupErr = null;
  try {
    browserCloseTimeoutMs = validateTimerTimeoutMs(
      'browserCloseTimeoutMs',
      runtimeOptions?.browserCloseTimeoutMs,
      5000
    );
    if (runtimeOptions?.serverCloseTimeoutMs !== undefined && runtimeOptions?.serverCloseTimeoutMs !== null) {
      serverCloseTimeoutMs = validateTimerTimeoutMs(
        'serverCloseTimeoutMs',
        runtimeOptions.serverCloseTimeoutMs,
        5000
      );
    }
    if (runtimeOptions?.closeTimeoutMs !== undefined && runtimeOptions?.closeTimeoutMs !== null) {
      validateTimerTimeoutMs('closeTimeoutMs', runtimeOptions.closeTimeoutMs, 2000);
    }
    if (runtimeOptions?.timeoutMs !== undefined && runtimeOptions?.timeoutMs !== null) {
      validateTimerTimeoutMs('timeoutMs', runtimeOptions.timeoutMs, DEFAULT_SAMPLE_TIMEOUT_MS);
    }
    for (const fixture of fixtures) {
      const result = await benchmarkFixture(browser, baseUrl, fixture.path, fixture.name, runtimeOptions);
      results.push(result);
    }
  } catch (err) {
    runErr = err;
  } finally {
    try {
      await closeBrowserBounded(browser, browserCloseTimeoutMs);
    } catch (err) {
      cleanupErr = err;
    } finally {
      try {
        await closeServerBounded(server, serverCloseTimeoutMs);
      } catch (serverErr) {
        if (!cleanupErr) cleanupErr = serverErr;
      }
    }
  }
  if (runErr) throw runErr;
  if (cleanupErr) throw cleanupErr;
  return results;
}

// ─── Main ─────────────────────────────────────────────────────────────────────
async function main() {
  console.log('═══════════════════════════════════════════════════════════');
  console.log('  FluxMarkdown JS Rendering Benchmark (Layer 1)');
  console.log('═══════════════════════════════════════════════════════════');
  console.log(`  Renderer:   ${INDEX_HTML}`);
  console.log(`  Fixtures:   ${FIXTURES_DIR}`);
  console.log(`  Warmup:     ${WARMUP_RUNS} runs`);
  console.log(`  Bench runs: ${BENCH_RUNS} runs`);
  console.log('');

  // Verify dist exists
  try {
    readFileSync(INDEX_HTML);
  } catch {
    console.error(`ERROR: dist/index.html not found at ${INDEX_HTML}`);
    console.error('Run "cd web-renderer && npm run build" first.');
    process.exit(1);
  }

  // Collect fixtures
  let fixtures = readdirSync(FIXTURES_DIR)
    .filter(f => f.endsWith('.md') || f.endsWith('.tsv'))
    .sort()
    .map(f => ({ name: f, path: resolve(FIXTURES_DIR, f) }));

  if (FIXTURE_FILTER) {
    fixtures = fixtures.filter(f => f.name.includes(FIXTURE_FILTER));
    if (fixtures.length === 0) {
      console.error(`No fixtures match filter: ${FIXTURE_FILTER}`);
      process.exit(1);
    }
  }
  // B35-18: Fail BEFORE launching Chromium or overwriting js-bench-latest.json when no fixtures exist!
  if (fixtures.length === 0) {
    console.error(`No benchmark fixtures (.md or .tsv) found in ${FIXTURES_DIR}`);
    process.exit(1);
  }

  console.log(`  Fixtures to run: ${fixtures.map(f => f.name).join(', ')}`);

  const { chromium } = await import('playwright');
  const { server, url: baseUrl } = await startDistServer(DIST_DIR);
  let browser = null;
  try {
    browser = await chromium.launch({ headless: true });
  } catch (launchErr) {
    await closeServerBounded(server, 5000).catch(() => {});
    throw launchErr;
  }
  const results = await runFixturesWithBrowserCleanup(browser, server, baseUrl, fixtures);

  // ── Summary table ──────────────────────────────────────────────────────
  console.log('\n\n═══════════════════════════════════════════════════════════');
  console.log('  Results Summary (T_js_total / md_render / mermaid ms)');
  console.log('═══════════════════════════════════════════════════════════');
  console.log(
    `  ${'Fixture'.padEnd(22)} ${'Size'.padStart(7)} ${'Cold p50'.padStart(9)} ${'Warm p50'.padStart(9)} ${'Md p50'.padStart(9)} ${'Mmd p50'.padStart(9)} ${'Mermaid'.padStart(8)}`
  );
  console.log('  ' + '─'.repeat(80));

  for (const r of results) {
    console.log(
      `  ${r.fixture.padEnd(22)} ${(r.content_length_kb + 'KB').padStart(7)} ` +
      `${(r.cold.median + 'ms').padStart(9)} ${(r.warm.median + 'ms').padStart(9)} ` +
      `${(r.warm_phases.md_render_ms.median + 'ms').padStart(9)} ${(r.warm_phases.mermaid_ms.median + 'ms').padStart(9)} ` +
      `${String(r.mermaid_diagrams).padStart(8)}`
    );
  }

  const report = {
    meta: {
      layer: 'js',
      timestamp: new Date().toISOString(),
      warmup_runs: WARMUP_RUNS,
      bench_runs: BENCH_RUNS,
      cold_warmup_runs: COLD_WARMUP_RUNS,
      cold_bench_runs: COLD_BENCH_RUNS,
      renderer_path: INDEX_HTML,
      node_version: process.version,
      platform: process.platform,
      arch: process.arch,
    },
    results,
  };

  const { outPath, latestPath } = saveBenchmarkReportAtomic(RESULTS_DIR, 'js-bench', report);

  console.log(`\n  ✅ Results saved to:`);
  console.log(`     ${outPath}`);
  console.log(`     ${latestPath} (latest)`);
}

if (isDirectEntrypoint) {
  main().catch(err => {
    console.error('Benchmark failed:', err);
    process.exit(1);
  });
}
