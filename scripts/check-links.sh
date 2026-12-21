#!/bin/bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'EOF'
Usage: scripts/check-links.sh

Validates internal Markdown links in tracked *.md files (excluding sample fixtures).

- Checks local file paths like (docs/foo.md), (<docs/my file.md>), and (../bar.md#section)
- Ignores external links (http/https/mailto) and anchors-only links (#section)
EOF
  exit 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

python3 - "$ROOT_DIR" <<'PY'
import os
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path

root = Path(sys.argv[1]).resolve()
proc = subprocess.run(['git', 'ls-files', '-z', '*.md'], cwd=root, capture_output=True)
if proc.returncode != 0:
    sys.stderr.write(f'[link-check] ERROR: git ls-files failed: {proc.stderr.decode("utf-8", "replace")}\n')
    sys.exit(2)

raw_entries = [item for item in proc.stdout.split(b'\0') if item]
files = []
for raw in raw_entries:
    rel = os.fsdecode(raw)
    # Exclude test fixtures and synthetic benchmark fixtures; include all real docs & root Markdown files.
    if rel.startswith('Tests/') or rel.startswith('benchmark/') or rel.startswith('web-renderer/test/'):
        continue
    files.append(rel)

fenced_re = re.compile(r'(^|\n)(```|~~~)[^\n]*\n.*?\n\2[ \t]*(?=\n|$)', re.DOTALL)
inline_code_re = re.compile(r'`[^`\n]*`')
# Supports both angle-bracketed destinations <path with spaces.md> and standard (path "title") forms.
link_re = re.compile(r'(?<!\!)\[[^\]]*\]\(\s*(?:<([^>\n]+)>|([^)\s]+))(?:\s+[^)\n]*)?\s*\)')

failures = 0
checked_files = 0
for rel in sorted(files):
    path = root / rel
    try:
        text = path.read_text(encoding='utf-8')
    except OSError as exc:
        sys.stderr.write(f'[link-check] ERROR: could not read {rel}: {exc}\n')
        failures += 1
        continue
    checked_files += 1
    cleaned = fenced_re.sub('\n', text)
    cleaned = inline_code_re.sub('', cleaned)
    base_dir = path.parent
    for match in link_re.finditer(cleaned):
        raw_target = (match.group(1) if match.group(1) is not None else match.group(2)).strip()
        if not raw_target:
            continue
        if raw_target.startswith('#') or re.match(r'^[a-zA-Z][a-zA-Z0-9+.-]*:', raw_target):
            continue
        target_path = raw_target.split('#', 1)[0].split('?', 1)[0]
        if not target_path:
            continue
        decoded = urllib.parse.unquote(target_path)
        candidate = (base_dir / decoded)
        if not candidate.exists():
            sys.stderr.write(f'[link-check] MISSING: {rel} -> {raw_target}\n')
            failures += 1

if checked_files == 0:
    sys.stderr.write('[link-check] ERROR: no Markdown files enumerated\n')
    sys.exit(2)

if failures > 0:
    sys.stderr.write(f'[link-check] FAILED: {failures} broken or unreadable link(s) across {checked_files} file(s)\n')
    sys.exit(1)

print(f'[link-check] OK ({checked_files} files checked)')
PY
