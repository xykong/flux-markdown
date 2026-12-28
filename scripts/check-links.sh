#!/bin/bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'EOF'
Usage: scripts/check-links.sh [FILE ...]

Validates internal Markdown links in tracked *.md files (excluding sample fixtures),
or in explicitly provided Markdown file paths.

- Uses pinned CommonMark parser (`web-renderer/node_modules/markdown-it`) so list containers,
  nested fences, HTML comments, inline code spans, and reference definitions match CommonMark
- Ignores external links (http/https/mailto) and anchor-only links (#section)
EOF
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# R42 F-12: Strip Git-local override env vars in child process so caller hooks/wrappers cannot
# redirect tracked-file discovery to another checkout or alternate index.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX GIT_SUPER_PREFIX
cd "$ROOT_DIR"

NODE_BIN="$(command -v node 2>/dev/null || true)"
if [ -z "$NODE_BIN" ]; then
  for cand in /opt/homebrew/bin/node /usr/local/bin/node; do
    if [ -x "$cand" ]; then
      NODE_BIN="$cand"
      break
    fi
  done
fi
if [ -z "$NODE_BIN" ]; then
  echo "[link-check] ERROR: node is required to parse Markdown links with markdown-it." >&2
  exit 2
fi

if [ ! -d "$ROOT_DIR/web-renderer/node_modules/markdown-it" ]; then
  echo "[link-check] ERROR: web-renderer/node_modules/markdown-it not installed. Run 'cd web-renderer && npm ci' first." >&2
  exit 2
fi

"$NODE_BIN" - "$ROOT_DIR" "$@" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { createRequire } = require('node:module');

const root = path.resolve(process.argv[2]);
const explicitFiles = process.argv.slice(3);

const req = createRequire(path.join(root, 'web-renderer', 'package.json'));
const MarkdownIt = req('markdown-it');
const md = new MarkdownIt('commonmark', { html: true, linkify: false });

// B31-46 & B34-37: Record exact source string + offset on every inline token at tokenize time,
// installing the `state.push` wrapper AT MOST ONCE per state and restoring it in `finally` so
// thousands of sibling links in one flat paragraph never build recursive wrapper stacks!
const origInlineTokenize = md.inline.tokenize.bind(md.inline);
md.inline.tokenize = function tokenizeWithSourceOffsets(state) {
  if (state.push && state.push._fluxSourceOffsetWrapped) {
    return origInlineTokenize(state);
  }
  const origPush = state.push;
  const wrappedPush = function pushWithSourceOffset(type, tag, nesting) {
    const tok = origPush.call(this, type, tag, nesting);
    tok.meta = Object.assign({}, tok.meta, { src: state.src, srcPos: state.pos });
    return tok;
  };
  wrappedPush._fluxSourceOffsetWrapped = true;
  state.push = wrappedPush;
  try {
    return origInlineTokenize(state);
  } finally {
    state.push = origPush;
  }
};

function countNewlinesBefore(str, pos) {
  if (typeof str !== 'string' || typeof pos !== 'number' || pos <= 0) return 0;
  let count = 0;
  const limit = Math.min(pos, str.length);
  for (let i = 0; i < limit; i++) {
    if (str.charCodeAt(i) === 10) count++;
  }
  return count;
}

function collectTargets(text) {
  const env = {};
  const tokens = md.parse(text, env);
  const targets = [];
  const resolvedHrefs = new Set();

  function walkInlineChildren(children, baseLine, outerSrc) {
    for (const child of children || []) {
      let curLine = baseLine;
      if (baseLine !== null && child.meta && typeof child.meta.srcPos === 'number' && typeof child.meta.src === 'string') {
        if (child.meta.src === outerSrc) {
          curLine = baseLine + countNewlinesBefore(outerSrc, child.meta.srcPos);
        } else {
          curLine = baseLine + countNewlinesBefore(child.meta.src, child.meta.srcPos);
        }
      }
      if (child.type === 'link_open') {
        const href = child.attrGet('href');
        if (typeof href === 'string' && href.trim()) {
          const trimmed = href.trim();
          targets.push({ href: trimmed, line: curLine, isImage: false });
          resolvedHrefs.add(trimmed);
        }
      } else if (child.type === 'image') {
        const src = child.attrGet('src');
        if (typeof src === 'string' && src.trim()) {
          const trimmed = src.trim();
          targets.push({ href: trimmed, line: curLine, isImage: true });
          resolvedHrefs.add(trimmed);
        }
        // B32-29: Markdown renders image children only as plain `alt="..."` text, never as live
        // HTML anchors; stop descending into alt text while preserving line offsets for siblings!
        continue;
      }
      if (child.children && child.children.length > 0) {
        walkInlineChildren(child.children, baseLine, outerSrc);
      }
    }
  }

  function walk(list, inheritedLine = null) {
    for (const tok of list || []) {
      const tokLine = tok.map ? tok.map[0] + 1 : inheritedLine;
      if (tok.type === 'inline' && tok.children && tok.children.length > 0) {
        walkInlineChildren(tok.children, tokLine, typeof tok.content === 'string' ? tok.content : '');
        continue;
      }
      if (tok.type === 'link_open') {
        const href = tok.attrGet('href');
        if (typeof href === 'string' && href.trim()) {
          const trimmed = href.trim();
          targets.push({ href: trimmed, line: tokLine, isImage: false });
          resolvedHrefs.add(trimmed);
        }
      } else if (tok.type === 'image') {
        const src = tok.attrGet('src');
        if (typeof src === 'string' && src.trim()) {
          const trimmed = src.trim();
          targets.push({ href: trimmed, line: tokLine, isImage: true });
          resolvedHrefs.add(trimmed);
        }
        continue;
      }
      if (tok.children && tok.children.length > 0) {
        walk(tok.children, tokLine);
      }
    }
  }
  walk(tokens);

  if (env.references && typeof env.references === 'object') {
    for (const ref of Object.values(env.references)) {
      if (ref && typeof ref.href === 'string' && ref.href.trim()) {
        const refHref = ref.href.trim();
        // B33-39: Only emit fallback locationless definition entry when no resolved use already
        // validated that target at its use-site line (still validates unused definitions!).
        if (!resolvedHrefs.has(refHref)) {
          targets.push({ href: refHref, line: null, isImage: false });
        }
      }
    }
  }
  return targets;
}

let files = [];
const trackedMode = explicitFiles.length === 0;
const trackedFiles = new Set();
const trackedDirs = new Set(['']);
if (!trackedMode) {
  for (const item of explicitFiles) {
    files.push(path.isAbsolute(item) ? item : path.join(root, item));
  }
} else {
  let rawAll;
  try {
    const topLevel = execFileSync('git', ['rev-parse', '--show-toplevel'], { cwd: root }).toString('utf8').trim();
    if (fs.realpathSync(topLevel) !== fs.realpathSync(root)) {
      process.stderr.write(`[link-check] ERROR: git top-level (${topLevel}) does not match runner checkout root (${root})\n`);
      process.exit(2);
    }
    rawAll = execFileSync('git', ['ls-files', '-z'], { cwd: root });
  } catch (err) {
    process.stderr.write(`[link-check] ERROR: git ls-files failed: ${err.message}\n`);
    process.exit(2);
  }
  const allEntries = rawAll.toString('utf8').split('\0').filter(Boolean);
  for (const rel of allEntries) {
    const normRel = rel.split(path.sep).join('/');
    trackedFiles.add(normRel);
    let dir = path.posix.dirname(normRel);
    while (dir && dir !== '.' && !trackedDirs.has(dir)) {
      trackedDirs.add(dir);
      dir = path.posix.dirname(dir);
    }
    if (normRel.endsWith('.md')) {
      if (normRel.startsWith('Tests/') || normRel.startsWith('benchmark/') || normRel.startsWith('web-renderer/test/')) {
        continue;
      }
      files.push(path.join(root, normRel));
    }
  }
}

files.sort();
let failures = 0;
let checkedFiles = 0;

for (const filePath of files) {
  const relDisplay = filePath.startsWith(root + path.sep) ? path.relative(root, filePath) : filePath;
  let text;
  try {
    text = fs.readFileSync(filePath, 'utf8');
  } catch (err) {
    process.stderr.write(`[link-check] ERROR: could not read ${relDisplay}: ${err.message}\n`);
    failures++;
    continue;
  }
  checkedFiles++;
  const baseDir = path.dirname(filePath);
  const seen = new Set();

  for (const { href, line, isImage } of collectTargets(text)) {
    // R46 F-37: Preserve image vs link kind through deduplication so an image targeting a directory
    // on the same line as a valid link to that directory is still rejected as IMAGE NOT A FILE!
    const dedupKey = `${line ?? ''}:${isImage ? 'img' : 'link'}:${href}`;
    if (seen.has(dedupKey)) continue;
    seen.add(dedupKey);

    if (href.startsWith('#') || href.startsWith('//') || /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(href)) {
      continue;
    }
    const targetPath = href.split('#', 1)[0].split('?', 1)[0];
    if (!targetPath) continue;

    let decoded;
    try {
      decoded = decodeURIComponent(targetPath);
    } catch {
      decoded = targetPath;
    }
    // Resolve single-leading-slash repository-root Markdown links (e.g. `/Makefile`) under the
    // checkout root instead of the OS filesystem root; protocol-relative `//...` is excluded above (B8-23).
    // Preserve trailing-slash AND dot-segment (`/.`, `/..`, `%2e`) directory intent so `/Makefile/`
    // and `/Makefile/.` fail when targeting a regular file (B9-59, B29-15).
    const requiresDir = decoded.endsWith('/') || /(?:^|\/)\.\.?$/.test(decoded);
    const candidate = decoded.startsWith('/')
      ? path.resolve(root, decoded.slice(1))
      : path.resolve(baseDir, decoded);
    if (trackedMode) {
      // B12-40: Default tracked-document mode requires normalized relative targets to remain inside
      // the repository AND exist in the tracked file/directory inventory (never accepting sibling
      // checkouts or ignored generated build artifacts).
      const relTarget = path.relative(root, candidate).split(path.sep).join('/');
      const escapesRepo = relTarget === '..' || relTarget.startsWith('../') || path.isAbsolute(relTarget);
      const normTarget = relTarget === '.' ? '' : relTarget;
      const loc = line ? `${relDisplay}:${line}` : relDisplay;
      if (escapesRepo) {
        process.stderr.write(`[link-check] OUTSIDE REPO: ${loc} -> ${href}\n`);
        failures++;
      } else if (isImage) {
        if (requiresDir || !trackedFiles.has(normTarget)) {
          const kind = (requiresDir || trackedDirs.has(normTarget)) ? 'IMAGE NOT A FILE' : 'MISSING (UNTRACKED)';
          process.stderr.write(`[link-check] ${kind}: ${loc} -> ${href}\n`);
          failures++;
        } else if (!fs.existsSync(candidate) || !fs.statSync(candidate).isFile()) {
          const kind = fs.existsSync(candidate) ? 'IMAGE NOT A FILE' : 'MISSING IN WORKING TREE';
          process.stderr.write(`[link-check] ${kind}: ${loc} -> ${href}\n`);
          failures++;
        }
      } else if (requiresDir) {
        if (!trackedDirs.has(normTarget)) {
          const kind = trackedFiles.has(normTarget) ? 'NOT A DIRECTORY' : 'MISSING (UNTRACKED)';
          process.stderr.write(`[link-check] ${kind}: ${loc} -> ${href}\n`);
          failures++;
        } else if (!fs.existsSync(candidate) || !fs.statSync(candidate).isDirectory()) {
          // B35-30: Verify directory target ALSO exists in the current working tree!
          process.stderr.write(`[link-check] MISSING IN WORKING TREE: ${loc} -> ${href}\n`);
          failures++;
        }
      } else if (!trackedFiles.has(normTarget) && !trackedDirs.has(normTarget)) {
        process.stderr.write(`[link-check] MISSING (UNTRACKED): ${loc} -> ${href}\n`);
        failures++;
      } else if (!fs.existsSync(candidate)) {
        // B35-30: Catch unstaged local deletions of tracked non-Markdown targets (scripts, images, etc.)!
        process.stderr.write(`[link-check] MISSING IN WORKING TREE: ${loc} -> ${href}\n`);
        failures++;
      }
    } else {
      if (!fs.existsSync(candidate)) {
        const loc = line ? `${relDisplay}:${line}` : relDisplay;
        process.stderr.write(`[link-check] MISSING: ${loc} -> ${href}\n`);
        failures++;
      } else if (isImage) {
        if (requiresDir || !fs.statSync(candidate).isFile()) {
          const loc = line ? `${relDisplay}:${line}` : relDisplay;
          process.stderr.write(`[link-check] IMAGE NOT A FILE: ${loc} -> ${href}\n`);
          failures++;
        }
      } else if (requiresDir && !fs.statSync(candidate).isDirectory()) {
        const loc = line ? `${relDisplay}:${line}` : relDisplay;
        process.stderr.write(`[link-check] NOT A DIRECTORY: ${loc} -> ${href}\n`);
        failures++;
      }
    }
  }
}

if (checkedFiles === 0) {
  process.stderr.write('[link-check] ERROR: no Markdown files enumerated\n');
  process.exit(2);
}

if (failures > 0) {
  process.stderr.write(`[link-check] FAILED: ${failures} broken or unreadable link(s) across ${checkedFiles} file(s)\n`);
  process.exit(1);
}

console.log(`[link-check] OK (${checkedFiles} files checked)`);
JS
