#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [[ $# -ne 2 ]]; then
    printf 'Usage: %s /path/to/FluxMarkdown.app NEW_EVIDENCE_DIRECTORY\n' "$0" >&2
    exit 2
fi
ISSUE64_APP="$1"
ISSUE64_EXPORT="$2"
mkdir "$ISSUE64_EXPORT"
ISSUE64_EXPORT=$(cd "$ISSUE64_EXPORT" && pwd)
SNAPSHOT_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-issue64-candidate.XXXXXX")
FROZEN_APP="$SNAPSHOT_DIR/FluxMarkdown.app"
cleanup() {
    rm -rf "$SNAPSHOT_DIR"
}
trap cleanup EXIT
trap 'printf "Product export validation failed; inspect %s\n" "$ISSUE64_EXPORT" >&2' ERR
cd "$PROJECT_ROOT"

# Freeze a private per-run copy of BOTH the candidate bundle AND the Markdown fixture/resources
# BEFORE signature checks and all three PDF export runs so a concurrent working-tree edit can
# never cause valid.pdf, recovery.pdf, and fixtureSha256 to describe different Markdown bytes (B9-31, B13-35).
/usr/bin/ditto "$ISSUE64_APP" "$FROZEN_APP"
if [ -f "${ISSUE64_APP}.provenance.json" ]; then
    cp "${ISSUE64_APP}.provenance.json" "${FROZEN_APP}.provenance.json"
fi
FROZEN_FIXTURE_DIR="$SNAPSHOT_DIR/fixture"
/usr/bin/ditto "$PROJECT_ROOT/docs/research/issue64" "$FROZEN_FIXTURE_DIR"
FROZEN_FIXTURE="$FROZEN_FIXTURE_DIR/valid-original-syntax.md"
[ -f "$FROZEN_FIXTURE" ] || { printf 'Missing frozen Issue 64 fixture: %s\n' "$FROZEN_FIXTURE" >&2; exit 1; }
INITIAL_EXE_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_APP/Contents/MacOS/FluxMarkdown" | /usr/bin/awk '{print $1}')
INITIAL_INDEX_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_APP/Contents/Resources/dist/index.html" | /usr/bin/awk '{print $1}')
INITIAL_FIXTURE_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_FIXTURE" | /usr/bin/awk '{print $1}')

codesign --verify --deep --strict "$FROZEN_APP" > "$ISSUE64_EXPORT/signature.log" 2>&1
cmp web-renderer/dist/index.html "$FROZEN_APP/Contents/Resources/dist/index.html"
python3 scripts/issue64/asset-closure.py "$FROZEN_APP/Contents/Resources/dist" > "$ISSUE64_EXPORT/asset-closure.json"
python3 - "$FROZEN_APP" <<'PY'
from pathlib import Path
import json,sys
current=Path('web-renderer/dist');packaged=Path(sys.argv[1])/'Contents/Resources/dist'
manifest=json.loads((current/'.vite/manifest.json').read_text())
files={'index.html','.vite/manifest.json'}
for entry in manifest.values():
    files.add(entry['file']);files.update(entry.get('css',[]));files.update(entry.get('assets',[]))
for name in files:
    if (current/name).read_bytes() != (packaged/name).read_bytes():
        raise SystemExit('Packaged renderer differs from current build: '+name)
PY

# 1. Valid PDF export (using frozen private fixture snapshot, B13-35)
"$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/valid.pdf" > "$ISSUE64_EXPORT/valid.log" 2>&1
swift scripts/issue64/inspect-product-pdf.swift "$ISSUE64_EXPORT/valid.pdf" > "$ISSUE64_EXPORT/structure.json"

# 2. Invalid mathematics export must fail cleanly (exit 1, NOT crash/signal >=128) at export preparation stage
printf '%s\n' '$\unknownMarkdownPreviewCommand{x}$' > "$ISSUE64_EXPORT/invalid.md"
ISSUE64_INVALID_EXIT=0
if "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$ISSUE64_EXPORT/invalid.md" "$ISSUE64_EXPORT/invalid.pdf" > "$ISSUE64_EXPORT/invalid.log" 2>&1; then
    printf 'Invalid formula incorrectly allowed product PDF export\n' >&2
    exit 1
else
    ISSUE64_INVALID_EXIT=$?
fi
if [ "$ISSUE64_INVALID_EXIT" -ne 1 ]; then
    printf 'Invalid formula export exited with unexpected code %s (expected 1; crashes/signals are rejected)\n' "$ISSUE64_INVALID_EXIT" >&2
    exit 1
fi
test ! -e "$ISSUE64_EXPORT/invalid.pdf"

ISSUE64_INVALID_REASON=$(python3 - "$ISSUE64_EXPORT/invalid.log" <<'PY'
from pathlib import Path
import sys
log = Path(sys.argv[1]).read_text(encoding='utf-8', errors='replace')
if 'export blocked by mathematics rendering error' not in log.lower():
    sys.exit('Invalid PDF export did not report a mathematics rendering blocker:\n' + log)
stage_lines = [line.strip().lower() for line in log.splitlines() if line.strip().lower().startswith('stage:')]
if not stage_lines or set(stage_lines) != {'stage: prepare-export'}:
    sys.exit(f'Invalid PDF export must report exact "Stage: prepare-export" (found {stage_lines!r}):\n' + log)
print('mathematics-blocker-prepare-export')
PY
)

# 3. Verify clean recovery with a subsequent valid PDF export using the SAME frozen fixture snapshot (B13-35)
"$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/recovery.pdf" > "$ISSUE64_EXPORT/recovery.log" 2>&1
swift scripts/issue64/inspect-product-pdf.swift "$ISSUE64_EXPORT/recovery.pdf" > "$ISSUE64_EXPORT/recovery-structure.json"

python3 - "$ISSUE64_EXPORT" "$FROZEN_APP" "$ISSUE64_INVALID_EXIT" "$ISSUE64_INVALID_REASON" "$INITIAL_EXE_SHA" "$INITIAL_INDEX_SHA" "$FROZEN_FIXTURE" "$INITIAL_FIXTURE_SHA" <<'PY'
from pathlib import Path
import hashlib, json, os, re, subprocess, sys

out = Path(sys.argv[1])
app = Path(sys.argv[2])
initial_exe_sha = sys.argv[5].strip().lower()
initial_index_sha = sys.argv[6].strip().lower()
frozen_fixture = Path(sys.argv[7])
initial_fixture_sha = sys.argv[8].strip().lower()
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
executable_sha = digest(app / 'Contents/MacOS/FluxMarkdown')
index_sha = digest(app / 'Contents/Resources/dist/index.html')
fixture_sha = digest(frozen_fixture)
if executable_sha != initial_exe_sha:
    raise SystemExit(
        f'Frozen candidate executable changed during export validation ({initial_exe_sha} -> {executable_sha})'
    )
if index_sha != initial_index_sha:
    raise SystemExit(
        f'Frozen candidate renderer index changed during export validation ({initial_index_sha} -> {index_sha})'
    )
if fixture_sha != initial_fixture_sha:
    raise SystemExit(
        f'Frozen fixture changed during export validation ({initial_fixture_sha} -> {fixture_sha})'
    )
runner_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
runner_dirty = bool(subprocess.check_output(['git', 'status', '--porcelain'], text=True).strip())

# Separate checkout runnerCommit from candidate binary provenance (B8-17): only record a
# candidateCommit when an explicit build provenance record binds that commit to the exact
# candidate executableSha256; otherwise mark candidate provenance unknown instead of stamping
# the checkout's current HEAD onto an older or rebuilt host binary.
candidate_commit = None
candidate_provenance = 'unknown'
provenance_candidates = []
env_prov = os.environ.get('FLUX_CANDIDATE_PROVENANCE_JSON', '').strip()
if env_prov:
    provenance_candidates.append(Path(env_prov))
provenance_candidates.append(Path(str(app) + '.provenance.json'))
for prov_path in provenance_candidates:
    if not prov_path.is_file():
        continue
    try:
        prov = json.loads(prov_path.read_text(encoding='utf-8'))
    except Exception:
        continue
    prov_sha = str(prov.get('executableSha256') or '').strip().lower()
    prov_commit = str(prov.get('commit') or prov.get('candidateCommit') or '').strip().lower()
    if prov_sha == executable_sha and re.fullmatch(r'[0-9a-f]{40}', prov_commit):
        import urllib.parse
        encoded_name = urllib.parse.quote(prov_path.name, safe='A-Za-z0-9._-')
        if encoded_name and re.fullmatch(r'(?:[A-Za-z0-9._-]|%[0-9A-Fa-f]{2})+', encoded_name):
            candidate_commit = prov_commit
            candidate_provenance = f'verified-build-record:{encoded_name}'
            break

valid_pdf_sha = digest(out / 'valid.pdf')
r = {
    'runnerCommit': runner_commit,
    'runnerWorktreeDirty': runner_dirty,
    'worktreeDirty': runner_dirty,
    'candidateCommit': candidate_commit,
    'candidateProvenance': candidate_provenance,
    'sourceCommit': candidate_commit,
    'platform': subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
    'architecture': subprocess.check_output(['uname', '-m'], text=True).strip(),
    'fixtureSha256': fixture_sha,
    'bundleIndexSha256': index_sha,
    'executableSha256': executable_sha,
    'candidatePDFSha256': valid_pdf_sha,
    'pdfSha256': valid_pdf_sha,
    'structure': json.loads((out / 'structure.json').read_text()),
    'signatureVerified': True,
    'invalidExport': {
        'exitCode': int(sys.argv[3]),
        'outputCreated': False,
        'reason': sys.argv[4],
        'stage': 'prepare-export',
    },
    'recoveryExport': {
        'pdfSha256': digest(out / 'recovery.pdf'),
        'structure': json.loads((out / 'recovery-structure.json').read_text()),
    },
    'notCovered': ['visual review of this PDF', 'PDF viewer interaction/VoiceOver', 'actual selected QuickLook/Finder extension', 'minimum operating system'],
}
r['assetClosure'] = json.loads((out / 'asset-closure.json').read_text())
(out / 'report.json').write_text(json.dumps(r, ensure_ascii=False, indent=2) + '\n')
PY
printf 'PASS actual product PDF export structure, math-blocker rejection, and recovery: %s\n' "$ISSUE64_EXPORT"
