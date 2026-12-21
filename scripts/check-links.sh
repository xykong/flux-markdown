#!/bin/bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'EOF'
Usage: scripts/check-links.sh [FILE ...]

Validates internal Markdown links in tracked *.md files (excluding sample fixtures),
or in explicitly provided Markdown file paths.

- Checks inline links with balanced parentheses, escaped delimiters, and <angle brackets>
- Checks Markdown reference-style link definitions ([id]: destination)
- Excludes fenced code blocks and inline code spans
- Ignores external links (http/https/mailto) and anchor-only links (#section)
EOF
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

python3 - "$ROOT_DIR" "$@" <<'PY'
from __future__ import annotations

import os
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path


def strip_fenced_code_blocks(text: str) -> str:
    """Replace fenced code blocks (``` or ~~~ with matching fence length >= 3) with empty lines."""
    lines = text.splitlines(keepends=True)
    out = []
    in_fence = False
    fence_char = ''
    fence_len = 0
    for line in lines:
        stripped = line.lstrip(' ')
        leading_spaces = len(line) - len(stripped)
        if not in_fence:
            if leading_spaces <= 3:
                m = re.match(r'^(`{3,}|~{3,})', stripped)
                if m:
                    fc = m.group(1)[0]
                    fl = len(m.group(1))
                    rest = stripped[fl:]
                    # Backtick info strings cannot contain backticks per CommonMark.
                    if fc == '~' or '`' not in rest:
                        in_fence = True
                        fence_char = fc
                        fence_len = fl
                        out.append('\n')
                        continue
            out.append(line)
        else:
            if leading_spaces <= 3 and re.match(rf'^{re.escape(fence_char)}{{{fence_len},}}[ \t]*\r?\n?$', stripped):
                in_fence = False
                fence_char = ''
                fence_len = 0
            out.append('\n')
    return ''.join(out)


def skip_single_line_whitespace(text: str, pos: int) -> tuple[int, bool]:
    """Skip spaces/tabs and at most one line break (rejecting blank-line paragraph breaks)."""
    n = len(text)
    i = pos
    while i < n and text[i] in ' \t':
        i += 1
    if i < n and text[i] in '\r\n':
        if text[i] == '\r' and i + 1 < n and text[i + 1] == '\n':
            i += 2
        else:
            i += 1
        while i < n and text[i] in ' \t':
            i += 1
        if i < n and text[i] in '\r\n':
            return i, False
    return i, True


def parse_destination(text: str, start: int, stop_at_rparen: bool) -> tuple[str | None, int]:
    """Parse a CommonMark link destination supporting <...>, balanced (), line break + indent, and escapes."""
    n = len(text)
    i = start
    if stop_at_rparen:
        i, ok = skip_single_line_whitespace(text, i)
        if not ok:
            return None, i
    else:
        while i < n and text[i] in ' \t':
            i += 1
    if i >= n:
        return None, i

    # Angle-bracketed destination: <...>
    if text[i] == '<':
        i += 1
        chars = []
        while i < n:
            ch = text[i]
            if ch == '\\' and i + 1 < n and text[i + 1] in r'<>\\()[]':
                chars.append(text[i + 1])
                i += 2
                continue
            if ch == '>':
                return ''.join(chars), i + 1
            if ch in '\r\n<':
                return None, i
            chars.append(ch)
            i += 1
        return None, i

    # Standard destination with balanced parentheses and backslash escapes
    chars = []
    depth = 0
    while i < n:
        ch = text[i]
        if ch == '\\' and i + 1 < n and text[i + 1] in '!"#$%&\'()*+,-./:;<=>?@[\\]^_`{|}~':
            chars.append(text[i + 1])
            i += 2
            continue
        if ch in ' \t\r\n':
            break
        if ch == '(':
            depth += 1
            chars.append(ch)
            i += 1
            continue
        if ch == ')':
            if depth == 0:
                if stop_at_rparen:
                    break
                chars.append(ch)
                i += 1
                continue
            depth -= 1
            chars.append(ch)
            i += 1
            continue
        chars.append(ch)
        i += 1
    if depth != 0 or not chars:
        return None, i
    return ''.join(chars), i


def extract_markdown_links(text: str) -> list[str]:
    """Extract inline link destinations and reference link definitions outside code blocks/spans."""
    cleaned = strip_fenced_code_blocks(text)
    destinations: list[str] = []

    # 1. Extract reference definitions at line start: [label]: destination "optional title"
    ref_def_re = re.compile(r'^[ ]{0,3}\[(?!\^)([^\]\n]+)\]:[ \t]*(?:\r?\n[ \t]*)?', re.MULTILINE)
    for m in ref_def_re.finditer(cleaned):
        dest, _ = parse_destination(cleaned, m.end(), stop_at_rparen=False)
        if dest:
            destinations.append(dest)

    # 2. Scan inline links while skipping multi-backtick inline code spans and images (![...](...))
    n = len(cleaned)
    i = 0
    while i < n:
        ch = cleaned[i]
        if ch == '\\' and i + 1 < n:
            i += 2
            continue
        # Skip inline code span with matching backtick count
        if ch == '`':
            tick_end = i
            while tick_end < n and cleaned[tick_end] == '`':
                tick_end += 1
            tick_len = tick_end - i
            j = tick_end
            matched = -1
            while j < n:
                if cleaned[j] == '`':
                    k = j
                    while k < n and cleaned[k] == '`':
                        k += 1
                    if k - j == tick_len:
                        matched = k
                        break
                    j = k
                else:
                    j += 1
            i = matched if matched != -1 else tick_end
            continue

        if ch == '[':
            is_image = i > 0 and cleaned[i - 1] == '!' and (i < 2 or cleaned[i - 2] != '\\')
            # Find matching ']' allowing nested brackets and inline code inside link text
            j = i + 1
            bracket_depth = 1
            while j < n and bracket_depth > 0:
                cj = cleaned[j]
                if cj == '\\' and j + 1 < n:
                    j += 2
                    continue
                if cj == '`':
                    t_end = j
                    while t_end < n and cleaned[t_end] == '`':
                        t_end += 1
                    t_len = t_end - j
                    s = t_end
                    closed = False
                    while s < n:
                        if cleaned[s] == '`':
                            e = s
                            while e < n and cleaned[e] == '`':
                                e += 1
                            if e - s == t_len:
                                j = e
                                closed = True
                                break
                            s = e
                        else:
                            s += 1
                    if not closed:
                        j = t_end
                    continue
                if cj == '[':
                    bracket_depth += 1
                elif cj == ']':
                    bracket_depth -= 1
                j += 1
            if bracket_depth == 0 and j < n and cleaned[j] == '(' and not is_image:
                dest, after = parse_destination(cleaned, j + 1, stop_at_rparen=True)
                # Confirm a closing ')' exists on the inline link (possibly after optional title), without crossing a blank line.
                k, ws_ok = skip_single_line_whitespace(cleaned, after)
                if dest is not None and ws_ok:
                    # Skip optional title if quoted (CommonMark forbids blank lines inside link titles)
                    title_ok = True
                    if k < n and cleaned[k] in ('"', "'", '('):
                        quote = ')' if cleaned[k] == '(' else cleaned[k]
                        k += 1
                        closed_title = False
                        while k < n:
                            if cleaned[k] == '\\' and k + 1 < n:
                                k += 2
                                continue
                            if cleaned[k] in '\r\n':
                                next_k = k + 2 if (cleaned[k] == '\r' and k + 1 < n and cleaned[k + 1] == '\n') else k + 1
                                probe = next_k
                                while probe < n and cleaned[probe] in ' \t':
                                    probe += 1
                                if probe < n and cleaned[probe] in '\r\n':
                                    title_ok = False
                                    break
                                k = next_k
                                continue
                            if cleaned[k] == quote:
                                k += 1
                                closed_title = True
                                break
                            k += 1
                        if not closed_title:
                            title_ok = False
                        else:
                            k, title_ok = skip_single_line_whitespace(cleaned, k)
                    if title_ok and k < n and cleaned[k] == ')':
                        destinations.append(dest)
                        i = k + 1
                        continue
            i += 1
            continue
        i += 1

    return destinations


root = Path(sys.argv[1]).resolve()
explicit_files = sys.argv[2:]
files = []
if explicit_files:
    for item in explicit_files:
        p = Path(item)
        files.append(p if p.is_absolute() else (root / p))
else:
    proc = subprocess.run(['git', 'ls-files', '-z', '*.md'], cwd=root, capture_output=True)
    if proc.returncode != 0:
        sys.stderr.write(f'[link-check] ERROR: git ls-files failed: {proc.stderr.decode("utf-8", "replace")}\n')
        sys.exit(2)
    raw_entries = [item for item in proc.stdout.split(b'\0') if item]
    for raw in raw_entries:
        rel = os.fsdecode(raw)
        if rel.startswith('Tests/') or rel.startswith('benchmark/') or rel.startswith('web-renderer/test/'):
            continue
        files.append(root / rel)

failures = 0
checked_files = 0
for path in sorted(files):
    rel_display = str(path.relative_to(root)) if path.is_relative_to(root) else str(path)
    try:
        text = path.read_text(encoding='utf-8')
    except OSError as exc:
        sys.stderr.write(f'[link-check] ERROR: could not read {rel_display}: {exc}\n')
        failures += 1
        continue
    checked_files += 1
    base_dir = path.parent
    for raw_target in extract_markdown_links(text):
        raw_target = raw_target.strip()
        if not raw_target:
            continue
        if raw_target.startswith('#') or re.match(r'^[a-zA-Z][a-zA-Z0-9+.-]*:', raw_target):
            continue
        target_path = raw_target.split('#', 1)[0].split('?', 1)[0]
        if not target_path:
            continue
        decoded = urllib.parse.unquote(target_path)
        candidate = base_dir / decoded
        if not candidate.exists():
            sys.stderr.write(f'[link-check] MISSING: {rel_display} -> {raw_target}\n')
            failures += 1

if checked_files == 0:
    sys.stderr.write('[link-check] ERROR: no Markdown files enumerated\n')
    sys.exit(2)

if failures > 0:
    sys.stderr.write(f'[link-check] FAILED: {failures} broken or unreadable link(s) across {checked_files} file(s)\n')
    sys.exit(1)

print(f'[link-check] OK ({checked_files} files checked)')
PY
