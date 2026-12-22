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

import html
import os
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path


def extract_prose_blocks(lines: list[str]) -> list[str]:
    """Parse CommonMark block structure recursively into independent prose blocks (headings and
    paragraphs), excluding fenced code blocks and 4-space/tab indented code blocks both at top
    level and inside blockquotes, while preserving blockquote reference definitions and preventing
    unmatched backticks in a paragraph from crossing into an immediately following ATX heading (B5-25)."""
    blocks: list[str] = []
    para: list[str] = []

    def flush_para() -> None:
        if para:
            blocks.append('\n'.join(para))
            para.clear()

    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        # Blank line terminates paragraph
        if not line.strip():
            flush_para()
            i += 1
            continue

        # Blockquote container: strip one leading `^[ ]{0,3}> ?` per consecutive line and recurse
        if re.match(r'^[ ]{0,3}>', line):
            flush_para()
            bq_lines: list[str] = []
            while i < n and re.match(r'^[ ]{0,3}>', lines[i]):
                bq_lines.append(re.sub(r'^[ ]{0,3}>[ ]?', '', lines[i], count=1))
                i += 1
            blocks.extend(extract_prose_blocks(bq_lines))
            continue

        # Indented code block (only outside an active paragraph, per CommonMark)
        if not para and re.match(r'^(?: {4}|\t)', line):
            i += 1
            while i < n and (not lines[i].strip() or re.match(r'^(?: {4}|\t)', lines[i])):
                i += 1
            continue

        stripped = line.lstrip(' ')
        leading_spaces = len(line) - len(stripped)

        # Fenced code block (``` or ~~~)
        if leading_spaces <= 3:
            m_fence = re.match(r'^(`{3,}|~{3,})', stripped)
            if m_fence:
                fc = m_fence.group(1)[0]
                fl = len(m_fence.group(1))
                rest = stripped[fl:]
                if fc == '~' or '`' not in rest:
                    flush_para()
                    i += 1
                    close_re = re.compile(rf'^[ ]{{0,3}}{re.escape(fc)}{{{fl},}}[ \t]*$')
                    while i < n:
                        if close_re.match(lines[i]):
                            i += 1
                            break
                        i += 1
                    continue

        # ATX heading interrupts a paragraph and forms its own isolated prose block
        if leading_spaces <= 3 and re.match(r'^#{1,6}(?:[ \t]|$)', stripped):
            flush_para()
            blocks.append(line)
            i += 1
            continue

        para.append(line)
        i += 1

    flush_para()
    return blocks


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
            if ch == '\\' and i + 1 < n and text[i + 1] in '!"#$%&\'()*+,-./:;<=>?@[\\]^_`{|}~':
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


def mask_inline_code_spans_in_paragraph(paragraph: str) -> str:
    """Mask CommonMark inline code spans within a single paragraph (never crossing blank lines),
    preserving newline positions so line-start reference definitions inside code spans are suppressed
    while unmatched orphan backticks in other paragraphs cannot swallow links (P3-18)."""
    out = list(paragraph)
    n = len(paragraph)
    i = 0
    while i < n:
        ch = paragraph[i]
        if ch == '\\' and i + 1 < n:
            i += 2
            continue
        if ch == '`':
            tick_end = i
            while tick_end < n and paragraph[tick_end] == '`':
                tick_end += 1
            tick_len = tick_end - i
            j = tick_end
            matched = -1
            while j < n:
                if paragraph[j] == '`':
                    k = j
                    while k < n and paragraph[k] == '`':
                        k += 1
                    if k - j == tick_len:
                        matched = k
                        break
                    j = k
                else:
                    j += 1
            if matched != -1:
                for idx in range(i, matched):
                    if out[idx] not in '\r\n':
                        out[idx] = ' '
                i = matched
            else:
                i = tick_end
            continue
        i += 1
    return ''.join(out)


def extract_markdown_links(text: str) -> list[str]:
    """Extract inline link destinations and reference link definitions outside code blocks/spans."""
    normalized = text.replace('\r\n', '\n').replace('\r', '\n')
    blocks = extract_prose_blocks(normalized.split('\n'))
    destinations: list[str] = []
    ref_def_re = re.compile(r'^[ ]{0,3}\[(?!\^)([^\]\n]+)\]:[ \t]*(?:\n[ \t]*)?', re.MULTILINE)

    for raw_para in blocks:
        if not raw_para.strip():
            continue
        para = mask_inline_code_spans_in_paragraph(raw_para)

        # 1. Extract reference definitions at line start from code-masked paragraph:
        #    [label]: destination "optional title"
        for m in ref_def_re.finditer(para):
            dest, _ = parse_destination(para, m.end(), stop_at_rparen=False)
            if dest:
                destinations.append(dest)

        # 2. Scan inline links in the code-masked paragraph (skipping images ![...](...))
        n = len(para)
        i = 0
        while i < n:
            ch = para[i]
            if ch == '\\' and i + 1 < n:
                i += 2
                continue
            if ch == '[':
                is_image = i > 0 and para[i - 1] == '!' and (i < 2 or para[i - 2] != '\\')
                j = i + 1
                bracket_depth = 1
                while j < n and bracket_depth > 0:
                    cj = para[j]
                    if cj == '\\' and j + 1 < n:
                        j += 2
                        continue
                    if cj == '[':
                        bracket_depth += 1
                    elif cj == ']':
                        bracket_depth -= 1
                    j += 1
                if bracket_depth == 0 and j < n and para[j] == '(' and not is_image:
                    dest, after = parse_destination(para, j + 1, stop_at_rparen=True)
                    k, ws_ok = skip_single_line_whitespace(para, after)
                    if dest is not None and ws_ok:
                        title_ok = True
                        if k < n and para[k] in ('"', "'", '('):
                            quote = ')' if para[k] == '(' else para[k]
                            k += 1
                            closed_title = False
                            while k < n:
                                if para[k] == '\\' and k + 1 < n:
                                    k += 2
                                    continue
                                if para[k] == quote:
                                    k += 1
                                    closed_title = True
                                    break
                                k += 1
                            if not closed_title:
                                title_ok = False
                            else:
                                k, title_ok = skip_single_line_whitespace(para, k)
                        if title_ok and k < n and para[k] == ')':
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
        # Decode HTML character references per CommonMark BEFORE splitting #/? so
        # entities such as &amp; and &#38; resolve before fragment/query parsing,
        # while keeping percent-decoding AFTER splitting #/? (B5-26).
        raw_target = html.unescape(raw_target.strip())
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
