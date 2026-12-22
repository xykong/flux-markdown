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

SWIFT_BIN="${FLUX_SWIFT_BIN:-swift}"
STEP_TIMEOUT="${FLUX_ISSUE64_STEP_TIMEOUT_SECONDS:-120}"
INSPECTOR_TIMEOUT="${FLUX_ISSUE64_INSPECTOR_TIMEOUT_SECONDS:-$STEP_TIMEOUT}"
# B14-27: Validate monotonic step deadlines up front and supervise every candidate & inspector step!
python3 - "$STEP_TIMEOUT" "$INSPECTOR_TIMEOUT" <<'PY_TO'
import math, sys
for name, raw in (("FLUX_ISSUE64_STEP_TIMEOUT_SECONDS", sys.argv[1]), ("FLUX_ISSUE64_INSPECTOR_TIMEOUT_SECONDS", sys.argv[2])):
    try:
        v = float(raw)
    except ValueError:
        sys.exit(f"Invalid {name}={raw!r}: expected finite positive number <= 600")
    if not (math.isfinite(v) and 0 < v <= 600):
        sys.exit(f"Invalid {name}={raw!r}: expected finite positive number <= 600")
PY_TO

run_supervised_step() {
    local stage="$1" timeout_sec="$2" out_file="$3" err_file="$4"
    shift 4
    python3 - "$stage" "$timeout_sec" "$out_file" "$err_file" "$@" <<'PY_SUP'
import os, signal, subprocess, sys, time

stage, timeout_raw, out_path, err_path = sys.argv[1:5]
cmd = sys.argv[5:]
timeout = float(timeout_raw)

same_stream = (out_path == err_path)
if same_stream:
    out_fh = open(out_path, "wb")
    err_fh = out_fh
else:
    out_fh = open(out_path, "wb")
    err_fh = open(err_path, "wb")

try:
    proc = subprocess.Popen(cmd, stdout=out_fh, stderr=err_fh, start_new_session=True)
    deadline = time.monotonic() + timeout
    timed_out = False
    while True:
        rc = proc.poll()
        if rc is not None:
            break
        rem = deadline - time.monotonic()
        if rem <= 0:
            timed_out = True
            break
        time.sleep(min(0.05, rem))
    if timed_out:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        grace = time.monotonic() + 2.0
        while proc.poll() is None and time.monotonic() < grace:
            time.sleep(0.05)
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        msg = f"\n[issue64-timeout] stage={stage} exceeded {timeout:g}s deadline\n"
        err_fh.write(msg.encode("utf-8"))
        err_fh.flush()
        sys.stderr.write(msg)
        raise SystemExit(124)
    raise SystemExit(proc.returncode if proc.returncode is not None else 1)
finally:
    out_fh.close()
    if not same_stream:
        err_fh.close()
PY_SUP
}

# B14-28: Capture starting runner checkout state AND snapshot all runner scripts BEFORE running any export!
START_RUNNER_COMMIT=$(git rev-parse HEAD)
START_RUNNER_STATUS=$(git status --porcelain)
FROZEN_SCRIPTS_DIR="$SNAPSHOT_DIR/scripts"
mkdir -p "$FROZEN_SCRIPTS_DIR"
cp "$PROJECT_ROOT/scripts/issue64/asset-closure.py" "$FROZEN_SCRIPTS_DIR/asset-closure.py"
cp "$PROJECT_ROOT/scripts/issue64/inspect-product-pdf.swift" "$FROZEN_SCRIPTS_DIR/inspect-product-pdf.swift"
FROZEN_ASSET_CLOSURE="$FROZEN_SCRIPTS_DIR/asset-closure.py"
FROZEN_INSPECTOR="$FROZEN_SCRIPTS_DIR/inspect-product-pdf.swift"
INITIAL_INSPECTOR_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_INSPECTOR" | /usr/bin/awk '{print $1}')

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
python3 "$FROZEN_ASSET_CLOSURE" --renderer-dir "$PROJECT_ROOT/web-renderer" "$FROZEN_APP/Contents/Resources/dist" > "$ISSUE64_EXPORT/asset-closure.json"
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

# 1. Valid PDF export + PDF inspection (frozen fixture & frozen inspector, bounded deadlines — B13-35, B14-20, B14-27, B14-28)
run_supervised_step valid-export "$STEP_TIMEOUT" "$ISSUE64_EXPORT/valid.log" "$ISSUE64_EXPORT/valid.log" \
    "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/valid.pdf"
run_supervised_step valid-inspect "$INSPECTOR_TIMEOUT" "$ISSUE64_EXPORT/structure.json" "$ISSUE64_EXPORT/valid-inspect.stderr" \
    "$SWIFT_BIN" "$FROZEN_INSPECTOR" "$ISSUE64_EXPORT/valid.pdf"

# 2. Invalid mathematics export must fail cleanly (exit 1, NOT timeout=124 or crash/signal >=128) at export preparation stage
printf '%s\n' '$\unknownMarkdownPreviewCommand{x}$' > "$ISSUE64_EXPORT/invalid.md"
ISSUE64_INVALID_EXIT=0
if run_supervised_step invalid-export "$STEP_TIMEOUT" "$ISSUE64_EXPORT/invalid.log" "$ISSUE64_EXPORT/invalid.log" \
    "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$ISSUE64_EXPORT/invalid.md" "$ISSUE64_EXPORT/invalid.pdf"; then
    printf 'Invalid formula incorrectly allowed product PDF export\n' >&2
    exit 1
else
    ISSUE64_INVALID_EXIT=$?
fi
if [ "$ISSUE64_INVALID_EXIT" -ne 1 ]; then
    printf 'Invalid formula export exited with unexpected code %s (expected 1; timeouts and crashes/signals are rejected)\n' "$ISSUE64_INVALID_EXIT" >&2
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

# 3. Verify clean recovery with a subsequent valid PDF export using the SAME frozen fixture & frozen inspector (B13-35, B14-27, B14-28)
run_supervised_step recovery-export "$STEP_TIMEOUT" "$ISSUE64_EXPORT/recovery.log" "$ISSUE64_EXPORT/recovery.log" \
    "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/recovery.pdf"
run_supervised_step recovery-inspect "$INSPECTOR_TIMEOUT" "$ISSUE64_EXPORT/recovery-structure.json" "$ISSUE64_EXPORT/recovery-inspect.stderr" \
    "$SWIFT_BIN" "$FROZEN_INSPECTOR" "$ISSUE64_EXPORT/recovery.pdf"

python3 - "$ISSUE64_EXPORT" "$FROZEN_APP" "$ISSUE64_INVALID_EXIT" "$ISSUE64_INVALID_REASON" \
    "$INITIAL_EXE_SHA" "$INITIAL_INDEX_SHA" "$FROZEN_FIXTURE" "$INITIAL_FIXTURE_SHA" \
    "$START_RUNNER_COMMIT" "$START_RUNNER_STATUS" "$FROZEN_INSPECTOR" "$INITIAL_INSPECTOR_SHA" <<'PY'
from pathlib import Path
import hashlib, json, os, re, subprocess, sys

out = Path(sys.argv[1])
app = Path(sys.argv[2])
initial_exe_sha = sys.argv[5].strip().lower()
initial_index_sha = sys.argv[6].strip().lower()
frozen_fixture = Path(sys.argv[7])
initial_fixture_sha = sys.argv[8].strip().lower()
start_runner_commit = sys.argv[9].strip()
start_runner_status = sys.argv[10]
frozen_inspector = Path(sys.argv[11])
initial_inspector_sha = sys.argv[12].strip().lower()
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
executable_sha = digest(app / 'Contents/MacOS/FluxMarkdown')
index_sha = digest(app / 'Contents/Resources/dist/index.html')
fixture_sha = digest(frozen_fixture)
inspector_sha = digest(frozen_inspector)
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
if inspector_sha != initial_inspector_sha:
    raise SystemExit(
        f'Frozen PDF inspector changed during export validation ({initial_inspector_sha} -> {inspector_sha})'
    )
end_runner_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
end_runner_status = subprocess.check_output(['git', 'status', '--porcelain'], text=True)
if end_runner_commit != start_runner_commit:
    raise SystemExit(
        f'Runner checkout HEAD changed during Issue 64 export validation ({start_runner_commit} -> {end_runner_commit}); refusing mixed-revision report.'
    )
if end_runner_status != start_runner_status:
    raise SystemExit(
        'Runner checkout working-tree status changed during Issue 64 export validation; refusing mixed-state report.'
    )
runner_dirty = bool(start_runner_status.strip())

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

# B14-20: Bind structural inspection JSON strictly to the final delivered valid.pdf and recovery.pdf bytes!
valid_pdf_sha = digest(out / 'valid.pdf')
recovery_pdf_sha = digest(out / 'recovery.pdf')
valid_structure = json.loads((out / 'structure.json').read_text(encoding='utf-8'))
recovery_structure = json.loads((out / 'recovery-structure.json').read_text(encoding='utf-8'))
inspected_valid_sha = str(valid_structure.get('pdfSha256') or '').strip().lower()
inspected_recovery_sha = str(recovery_structure.get('pdfSha256') or '').strip().lower()
if inspected_valid_sha != valid_pdf_sha:
    raise SystemExit(
        f'valid.pdf bytes changed after structural inspection (inspected={inspected_valid_sha!r}, final={valid_pdf_sha!r})'
    )
if inspected_recovery_sha != recovery_pdf_sha:
    raise SystemExit(
        f'recovery.pdf bytes changed after structural inspection (inspected={inspected_recovery_sha!r}, final={recovery_pdf_sha!r})'
    )

r = {
    'runnerCommit': start_runner_commit,
    'runnerStartCommit': start_runner_commit,
    'runnerEndCommit': end_runner_commit,
    'runnerInspectorSha256': inspector_sha,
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
    'structure': valid_structure,
    'signatureVerified': True,
    'invalidExport': {
        'exitCode': int(sys.argv[3]),
        'outputCreated': False,
        'reason': sys.argv[4],
        'stage': 'prepare-export',
    },
    'recoveryExport': {
        'pdfSha256': recovery_pdf_sha,
        'structure': recovery_structure,
    },
    'notCovered': ['visual review of this PDF', 'PDF viewer interaction/VoiceOver', 'actual selected QuickLook/Finder extension', 'minimum operating system'],
}
r['assetClosure'] = json.loads((out / 'asset-closure.json').read_text())
(out / 'report.json').write_text(json.dumps(r, ensure_ascii=False, indent=2) + '\n')
PY
printf 'PASS actual product PDF export structure, math-blocker rejection, and recovery: %s\n' "$ISSUE64_EXPORT"
