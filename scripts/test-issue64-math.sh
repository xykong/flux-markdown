#!/bin/bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/.." && pwd)
# R42 F-12: Isolate Git-local environment overrides so caller hook/wrapper GIT_DIR / GIT_WORK_TREE /
# GIT_INDEX_FILE never describe another checkout, and verify git top-level matches PROJECT_ROOT.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX GIT_SUPER_PREFIX
GIT_TOPLEVEL_START=$(git -C "$PROJECT_ROOT" rev-parse --show-toplevel)
if [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$GIT_TOPLEVEL_START")" != "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PROJECT_ROOT")" ]; then
    echo "❌ Git top-level ($GIT_TOPLEVEL_START) does not match runner checkout root ($PROJECT_ROOT); refusing validation." >&2
    exit 2
fi
ISSUE64_EVIDENCE_ROOT="$PROJECT_ROOT/build/issue64-validation"
mkdir -p "$ISSUE64_EVIDENCE_ROOT"
ISSUE64_RUN=$(mktemp -d "$ISSUE64_EVIDENCE_ROOT/run.XXXXXX")
trap 'printf "Issue 64 validation failed; inspect logs in %s\n" "$ISSUE64_RUN" >&2' ERR
printf 'Issue 64 evidence directory: %s\n' "$ISSUE64_RUN"
cd "$PROJECT_ROOT"
# B15-30 & B16-19: Declare, freeze, and hash ALL validation inputs (including ALL JS/Python probes
# and native Swift harness sources) BEFORE execution so mid-run edits to already-modified probes
# can NEVER mix versions across iterations!
FROZEN_VALIDATION_DIR="$ISSUE64_RUN/frozen-validation"
python3 - "$ISSUE64_RUN" "$FROZEN_VALIDATION_DIR" <<'PY_PIN'
from pathlib import Path
import hashlib, json, shutil, subprocess, sys
out = Path(sys.argv[1])
frozen_root = Path(sys.argv[2])
src_files = [
    'scripts/test-issue64-math.sh',
    'scripts/test-renderer-webkit.sh',
    'scripts/issue64/stage-supervisor.sh',
    'scripts/issue64/asset-closure.py',
    'scripts/issue64/asset-closure.js',
    'scripts/issue64/resource-failure.js',
    'scripts/issue64/math-first-load-compat.js',
    'scripts/issue64/math-resource-boundary.js',
    'scripts/issue64/verify-math-resource-http.py',
    'scripts/issue64/math-layout.js',
    'scripts/issue64/verify-math-layout-matrix.py',
    'scripts/issue64/math-reference-geometry.js',
    'scripts/issue64/production-corpus.js',
    'scripts/issue64/offline-export.js',
    'scripts/research/issue64-math/main.swift',
    'Tests/RendererIntegration/main.swift',
    'Tests/TestWindowPolicy/main.swift',
    'Tests/Support/TestWindowPolicy.swift',
    'Sources/Shared/RendererBundleSchemeHandler.swift',
    'Sources/Shared/RendererBridgePolicy.swift',
    'Sources/Shared/RendererExportPreparation.swift',
    'Sources/Shared/BlockCopyBridge.swift',
    'Sources/Shared/DiagramRasterizer.swift',
    'Sources/Shared/LocalSchemeHandler.swift',
    'Sources/Shared/HTMLEntitiesTable.swift',
    'Sources/Shared/MarkdownImageDataCollector.swift',
    'Sources/Shared/BoundedFileReader.swift',
    'web-renderer/vite.config.ts',
    'docs/research/issue64/manifest.json',
    'docs/research/issue64/math-cases.json',
]
# B21-23: Freeze and hash the declared Issue 64 fixture manifest files at start so start-to-end
# pin verification covers the fixture attachments as well as the validation scripts!
fixture_manifest = json.loads(Path('docs/research/issue64/manifest.json').read_text(encoding='utf-8'))
for fentry in fixture_manifest.get('files', []):
    rel_fixture = (Path('Tests/fixtures/issues/64') / fentry['path']).as_posix()
    if rel_fixture not in src_files:
        src_files.append(rel_fixture)
# B17-06: Also freeze and hash upstream MathJax dynamic SVG glyph modules AND web-renderer/public/licenses
# inside frozen-validation/web-renderer so the copied asset-closure.py validates against pinned inputs!
dynamic_glyph_dir = Path('web-renderer/node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic')
if not dynamic_glyph_dir.is_dir():
    raise SystemExit(f'Missing upstream dynamic glyph directory: {dynamic_glyph_dir}')
dynamic_glyph_files = sorted(dynamic_glyph_dir.glob('*.js'))
if not dynamic_glyph_files:
    raise SystemExit(f'No upstream dynamic glyph modules found in {dynamic_glyph_dir}')
for glyph_file in dynamic_glyph_files:
    src_files.append(glyph_file.as_posix())
licenses_dir = Path('web-renderer/public/licenses')
if not licenses_dir.is_dir():
    raise SystemExit(f'Missing renderer licenses directory: {licenses_dir}')
for lic_file in sorted(p for p in licenses_dir.iterdir() if p.is_file()):
    src_files.append(lic_file.as_posix())
hashes = {}
for rel in src_files:
    src = Path(rel)
    data = src.read_bytes()
    hashes[rel] = hashlib.sha256(data).hexdigest()
    dst = frozen_root / rel
    dst.parent.mkdir(parents=True, exist_ok=True)
    # B22-49: Write the exact hashed bytes directly (never reopening src via copy2!) and copy mode bits separately.
    dst.write_bytes(data)
    shutil.copymode(src, dst)
status_raw = subprocess.check_output(['git', 'status', '--porcelain', '-z'])
# B19-20 & B31-40: Snapshot complete web-renderer/ source, test, and configuration input bytes
# BEFORE build and Jest, refusing ANY symlinked files/directories or walk errors inside the selected
# source tree so an external symlink target change cannot evade all three inventory passes!
import os, stat
def _snapshot_renderer_inputs(root_dir: Path) -> dict[str, str]:
    root_st = os.lstat(root_dir)
    if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
        raise SystemExit(f'Renderer source root must be a real directory (not a symlink): {root_dir}')
    excluded_top_dirs = {'dist', 'node_modules', '.vite', 'coverage'}
    def _raise_err(exc: OSError) -> None:
        raise exc
    inv: dict[str, str] = {}
    for cur_dir, dirnames, filenames in os.walk(root_dir, topdown=True, followlinks=False, onerror=_raise_err):
        cur_p = Path(cur_dir)
        if cur_p == root_dir:
            dirnames[:] = [d for d in sorted(dirnames) if d not in excluded_top_dirs]
        else:
            dirnames.sort()
        filenames.sort()
        for dname in dirnames:
            dp = cur_p / dname
            st = os.lstat(dp)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
                raise SystemExit(f'Refusing symlinked or non-directory entry in web-renderer source tree: {dp.as_posix()}')
        for fname in filenames:
            if fname == '.DS_Store':
                continue
            fp = cur_p / fname
            st = os.lstat(fp)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                raise SystemExit(f'Refusing symlinked or non-regular input in web-renderer source tree: {fp.as_posix()}')
            inv[fp.as_posix()] = hashlib.sha256(fp.read_bytes()).hexdigest()
    return inv

renderer_input_hashes = _snapshot_renderer_inputs(Path('web-renderer'))
pinned = {
    'startCommit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
    'startStatusSha256': hashlib.sha256(status_raw).hexdigest(),
    'worktreeDirty': bool(status_raw),
    'validationSourceHashes': hashes,
    'rendererInputTreeHashes': renderer_input_hashes,
}
(out / 'start-pin.json').write_text(json.dumps(pinned, sort_keys=True, indent=2) + '\n', encoding='utf-8')
PY_PIN

# B22-49: Verify the frozen validation tree on disk matches start-pin.json BEFORE each consuming stage.
verify_frozen_validation_tree() {
    local stage_name="$1"
    python3 - "$ISSUE64_RUN/start-pin.json" "$FROZEN_VALIDATION_DIR" "$stage_name" <<'PY_VERIFY_FROZEN'
from pathlib import Path
import hashlib, json, sys

pin = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
frozen_root = Path(sys.argv[2])
stage = sys.argv[3]
for rel, expected_sha in sorted(pin['validationSourceHashes'].items()):
    fp = frozen_root / rel
    if not fp.is_file() or fp.is_symlink():
        raise SystemExit(f'Frozen validation file missing or symlinked before {stage}: {rel}')
    actual_sha = hashlib.sha256(fp.read_bytes()).hexdigest()
    if actual_sha != expected_sha:
        raise SystemExit(
            f'Frozen validation file drifted before {stage}: {rel} '
            f'(expected {expected_sha}, got {actual_sha})'
        )
PY_VERIFY_FROZEN
}

# B22-74 & B23-38: Load the frozen allowlisted environment + monotonic process-group supervisor.
# shellcheck source=scripts/issue64/stage-supervisor.sh
source "$FROZEN_VALIDATION_DIR/scripts/issue64/stage-supervisor.sh"

verify_frozen_validation_tree "corpus-preparation"
PENDING_REPORT_DIGEST_FILE=$(umask 077 && mktemp)
python3 - "$ISSUE64_RUN" "$FROZEN_VALIDATION_DIR" "$PENDING_REPORT_DIGEST_FILE" <<'PY'
from pathlib import Path
import json, hashlib, base64, sys
out=Path(sys.argv[1]); frozen=Path(sys.argv[2]); fixture=frozen/'Tests/fixtures/issues/64'
# B21-23: Read and verify every declared fixture attachment ONCE from the frozen start snapshot,
# require all consumed attachment paths to be declared in manifest.json, build input.json
# exclusively from those retained verified bytes (zero second file open!), and record digests!
manifest_bytes=(frozen/'docs/research/issue64/manifest.json').read_bytes()
cases_bytes=(frozen/'docs/research/issue64/math-cases.json').read_bytes()
manifest=json.loads(manifest_bytes.decode('utf-8'))
verified_bytes={}
for entry in manifest['files']:
    rel=entry['path']
    data=(fixture/rel).read_bytes()
    if len(data)!=entry['bytes'] or hashlib.sha256(data).hexdigest()!=entry['sha256']:
        raise SystemExit(f"Fixture checksum/size mismatch: {rel}")
    verified_bytes[rel]=data
required_attachments=('markdown-preview-test.md','markdown-preview-test-assets/sample.svg')
for req in required_attachments:
    if req not in verified_bytes:
        raise SystemExit(f"Consumed attachment missing from docs/research/issue64/manifest.json: {req}")
original=verified_bytes['markdown-preview-test.md'].decode('utf-8')
cases=json.loads(cases_bytes.decode('utf-8'))
section=original[original.index('## 10 ·'):original.index('<a id="diagrams">')]
valid='\n'.join(line for line in section.splitlines() if 'unknownMarkdownPreviewCommand' not in line)
valid=next(c['tex'] for c in cases if c['id']=='M13')+'\n\n'+valid
svg=base64.b64encode(verified_bytes['markdown-preview-test-assets/sample.svg']).decode('ascii')
payload={'original':original,'valid':valid,'invalid':r'$\unknownMarkdownPreviewCommand{x}$','imageData':{'markdown-preview-test-assets/sample.svg':'data:image/svg+xml;base64,'+svg}}
payload_text=json.dumps(payload,sort_keys=True)
(out/'input.json').write_text(payload_text,encoding='utf-8')
(out/'input-pin.json').write_text(json.dumps({
    'fixtureManifestSha256':hashlib.sha256(manifest_bytes).hexdigest(),
    'mathCasesSha256':hashlib.sha256(cases_bytes).hexdigest(),
    'inputPayloadSha256':hashlib.sha256(payload_text.encode('utf-8')).hexdigest(),
    'verifiedAttachments':{k:hashlib.sha256(v).hexdigest() for k,v in sorted(verified_bytes.items())},
},sort_keys=True,indent=2)+'\n',encoding='utf-8')
PY
# B28-52: Supervise renderer build and Jest under bounded stage budgets with descendant cleanup
# and incomplete-stage evidence rather than running raw unsupervised npm commands!
run_supervised_stage "renderer-build" "${ISSUE64_BUILD_TIMEOUT:-300}" \
    "$ISSUE64_RUN/build.log" "$ISSUE64_RUN/build.log" "$ISSUE64_RUN" \
    -- "${FLUX_NPM_BIN:-npm}" run --prefix web-renderer build
# B15-30 & B27-31: Reject any symlink or non-regular entry in web-renderer/dist via lstat BEFORE
# freezing, copy with symlinks=True (zero following), record entry types + digests in frozen-dist-pin,
# and verify source inventory == frozen copy inventory!
FROZEN_DIST="$ISSUE64_RUN/frozen-dist"
python3 - "$FROZEN_DIST" "$ISSUE64_RUN/frozen-dist-pin.json" <<'PY_FREEZE_DIST'
from pathlib import Path
import hashlib, json, os, shutil, stat, sys

dst, pin_path = Path(sys.argv[1]), Path(sys.argv[2])
src = Path('web-renderer/dist')

def build_strict_inventory(root: Path, label: str) -> dict[str, dict[str, str]]:
    try:
        root_st = os.lstat(root)
    except OSError as exc:
        raise SystemExit(f'{label} not accessible ({root}): {exc}')
    if not stat.S_ISDIR(root_st.st_mode):
        raise SystemExit(f'{label} must be a real directory, not a symlink or file: {root}')
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    inv: dict[str, dict[str, str]] = {}
    for cur_dir, dirnames, filenames in os.walk(root, topdown=True, followlinks=False, onerror=_raise_walk_error):
        dirnames.sort()
        filenames.sort()
        cur_p = Path(cur_dir)
        for dname in dirnames:
            dp = cur_p / dname
            st = os.lstat(dp)
            rel = dp.relative_to(root).as_posix()
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
                raise SystemExit(f'Refusing symlink or non-directory entry in {label}: {rel}')
            inv[rel] = {'type': 'dir'}
        for fname in filenames:
            fp = cur_p / fname
            st = os.lstat(fp)
            rel = fp.relative_to(root).as_posix()
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                raise SystemExit(f'Refusing symlink or non-regular file in {label}: {rel}')
            inv[rel] = {'type': 'file', 'sha256': hashlib.sha256(fp.read_bytes()).hexdigest()}
    return inv

src_inv = build_strict_inventory(src, 'web-renderer/dist')
shutil.copytree(src, dst, symlinks=True)
dst_inv = build_strict_inventory(dst, 'frozen-dist')
if dst_inv != src_inv:
    raise SystemExit('Frozen renderer dist inventory diverged from source web-renderer/dist; refusing mixed snapshot.')
if 'index.html' not in dst_inv or dst_inv['index.html'].get('type') != 'file':
    raise SystemExit('Frozen renderer dist is missing regular file index.html')
pin = {
    'bundleIndexSha256': dst_inv['index.html']['sha256'],
    'treeDigest': hashlib.sha256(json.dumps(dst_inv, sort_keys=True).encode('utf-8')).hexdigest(),
}
Path(pin_path).write_text(json.dumps(pin, sort_keys=True, indent=2) + '\n', encoding='utf-8')
PY_FREEZE_DIST
run_supervised_stage "renderer-jest" "${ISSUE64_JEST_TIMEOUT:-300}" \
    "$ISSUE64_RUN/jest.log" "$ISSUE64_RUN/jest.log" "$ISSUE64_RUN" \
    -- "${FLUX_NPM_BIN:-npm}" test --prefix web-renderer -- --runInBand --silent
python3 - "$ISSUE64_RUN/start-pin.json" <<'PY_VERIFY_RENDERER_INPUTS'
from pathlib import Path
import hashlib, json, os, stat, sys
start_pin = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
renderer_root = Path('web-renderer')
root_st = os.lstat(renderer_root)
if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
    raise SystemExit(f'Renderer source root must be a real directory (not a symlink): {renderer_root}')
excluded_top_dirs = {'dist', 'node_modules', '.vite', 'coverage'}
def _raise_err(exc: OSError) -> None:
    raise exc
current = {}
for cur_dir, dirnames, filenames in os.walk(renderer_root, topdown=True, followlinks=False, onerror=_raise_err):
    cur_p = Path(cur_dir)
    if cur_p == renderer_root:
        dirnames[:] = [d for d in sorted(dirnames) if d not in excluded_top_dirs]
    else:
        dirnames.sort()
    filenames.sort()
    for dname in dirnames:
        dp = cur_p / dname
        st = os.lstat(dp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise SystemExit(f'Refusing symlinked or non-directory entry in web-renderer source tree: {dp.as_posix()}')
    for fname in filenames:
        if fname == '.DS_Store':
            continue
        fp = cur_p / fname
        st = os.lstat(fp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise SystemExit(f'Refusing symlinked or non-regular input in web-renderer source tree: {fp.as_posix()}')
        current[fp.as_posix()] = hashlib.sha256(fp.read_bytes()).hexdigest()
if current != start_pin['rendererInputTreeHashes']:
    raise SystemExit('Renderer source/test/config inputs changed between build and Jest; refusing mixed-renderer report.')
PY_VERIFY_RENDERER_INPUTS
verify_frozen_validation_tree "probe-compilation"
run_supervised_stage "probe-compilation" 120 "$ISSUE64_RUN/probe-compile.out" "$ISSUE64_RUN/probe-compile.log" "$ISSUE64_RUN" -- swiftc "$FROZEN_VALIDATION_DIR/Tests/Support/TestWindowPolicy.swift" "$FROZEN_VALIDATION_DIR/Sources/Shared/RendererBundleSchemeHandler.swift" "$FROZEN_VALIDATION_DIR/scripts/research/issue64-math/main.swift" -o "$ISSUE64_RUN/probe"
verify_frozen_validation_tree "first-load-compat"
run_supervised_stage "first-load-compat" 60 "$ISSUE64_RUN/first-load-compat.json" "$ISSUE64_RUN/first-load-compat.log" "$ISSUE64_RUN" FLUX_MATH_PROBE_TRACE_RESOURCES=1 FLUX_MATH_PROBE_MISSING_APIS=1 -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/math-first-load-compat.js" "$ISSUE64_RUN/input.json" 45
python3 - "$ISSUE64_RUN" <<'PYCOMPAT'
from pathlib import Path
import sys
lines=(Path(sys.argv[1])/'first-load-compat.log').read_text().splitlines()
removed=next(i for i,line in enumerate(lines) if 'COMPAT_APIS_REMOVED_AT_DOCUMENT_START' in line)
ready=next(i for i,line in enumerate(lines) if 'COMPAT_BOOTSTRAP_READY_BEFORE_FIRST_MATH' in line)
engine=[i for i,line in enumerate(lines) if line.startswith('RESOURCE_REQUEST math-engine-')]
glyph=[i for i,line in enumerate(lines) if line.startswith('RESOURCE_REQUEST double-struck-')]
if not (engine and glyph and removed<ready<min(engine) and ready<min(glyph)):
    raise SystemExit('Compatibility/import ordering not proven')
PYCOMPAT
verify_frozen_validation_tree "math-resource-boundary"
run_supervised_stage "math-resource-boundary" 60 "$ISSUE64_RUN/math-resource-boundary.json" "$ISSUE64_RUN/math-resource-boundary.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/math-resource-boundary.js" "$ISSUE64_RUN/input.json" 45
if [ ! -r "$ISSUE64_RUN/math-resource-boundary.log" ]; then
    printf 'Missing math-resource-boundary.log\n' >&2
    exit 1
fi
# B35-27: Check exact grep exit status (0=forbidden match, 1=clean, >=2=I/O error) and pin
# math-resource-boundary evidence digests immediately before running later stages!
ISSUE64_GREP_RC=0
grep -Fq 'FORBIDDEN_MATH_RESOURCE_REQUEST' "$ISSUE64_RUN/math-resource-boundary.log" || ISSUE64_GREP_RC=$?
if [ "$ISSUE64_GREP_RC" -eq 0 ]; then
    printf 'Unsupported mathematical image initiated a resource request\n' >&2
    exit 1
elif [ "$ISSUE64_GREP_RC" -ne 1 ]; then
    printf 'Failed to inspect math-resource-boundary.log (grep exit=%s)\n' "$ISSUE64_GREP_RC" >&2
    exit 1
fi
python3 - "$ISSUE64_RUN" "$FROZEN_VALIDATION_DIR/scripts/issue64/verify-math-resource-http.py" <<'PY_PIN_MATH_BOUNDARY'
from pathlib import Path
import hashlib, importlib.util, json, sys
out = Path(sys.argv[1])
validator_path = Path(sys.argv[2])
spec = importlib.util.spec_from_file_location('verify_math_resource_http', str(validator_path))
if spec is None or spec.loader is None:
    raise SystemExit(f'Could not load shared MathML probe validator: {validator_path}')
validator_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(validator_mod)
json_bytes = (out / 'math-resource-boundary.json').read_bytes()
log_bytes = (out / 'math-resource-boundary.log').read_bytes()
# B15: Validate complete local MathML boundary semantics (3 distinct case IDs, exact preserved
# sources for `issue64-forbidden-math-glyph.svg`, all per-case flags, and `y=2` recovery).
try:
    validator_mod.validate_math_probe_payload(
        json_bytes.decode('utf-8'),
        resource_url='issue64-forbidden-math-glyph.svg',
    )
except ValueError as exc:
    raise SystemExit(f'math-resource-boundary.json failed semantic validation: {exc}')
if log_bytes.decode('utf-8', errors='replace').count('FORBIDDEN_MATH_RESOURCE_REQUEST') != 0:
    raise SystemExit('math-resource-boundary.log contained forbidden resource request markers')
(out / 'math-resource-boundary-pin.json').write_text(json.dumps({
    'jsonSha256': hashlib.sha256(json_bytes).hexdigest(),
    'logSha256': hashlib.sha256(log_bytes).hexdigest(),
}, indent=2) + '\n', encoding='utf-8')
PY_PIN_MATH_BOUNDARY
run_supervised_stage "http-resource-boundary" 120 "$ISSUE64_RUN/http-resource-boundary-run.log" "$ISSUE64_RUN/http-resource-boundary-run.err" "$ISSUE64_RUN" -- python3 "$FROZEN_VALIDATION_DIR/scripts/issue64/verify-math-resource-http.py" "$ISSUE64_RUN/probe" "$FROZEN_DIST" "$ISSUE64_RUN/http-resource-boundary"
# B35-27: Immediately validate and pin http-resource-boundary/report.json bytes & semantics!
python3 - "$ISSUE64_RUN" <<'PY_PIN_HTTP_BOUNDARY'
from pathlib import Path
import hashlib, json, sys
out = Path(sys.argv[1])
http_path = out / 'http-resource-boundary' / 'report.json'
http_bytes = http_path.read_bytes()
http_rep = json.loads(http_bytes.decode('utf-8'))
if (
    not isinstance(http_rep, dict)
    or http_rep.get('complete') is not True
    or http_rep.get('ordinaryImageLoaded') is not True
    or not isinstance(http_rep.get('ordinaryImageRequests'), int)
    or isinstance(http_rep.get('ordinaryImageRequests'), bool)
    or http_rep['ordinaryImageRequests'] < 1
    or not isinstance(http_rep.get('mathematicalImageRequests'), int)
    or isinstance(http_rep.get('mathematicalImageRequests'), bool)
    or http_rep['mathematicalImageRequests'] != 0
):
    raise SystemExit(f'HTTP resource boundary report failed semantic validation: {http_rep!r}')
(out / 'http-resource-boundary-pin.json').write_text(json.dumps({
    'reportSha256': hashlib.sha256(http_bytes).hexdigest(),
}, indent=2) + '\n', encoding='utf-8')
PY_PIN_HTTP_BOUNDARY
verify_frozen_validation_tree "layout-matrix"
mkdir -p "$ISSUE64_RUN/layout-cases"
ISSUE64_LAYOUT_CASE_FILES=()
for ISSUE64_WIDTH in 320 600 960; do
    for ISSUE64_ZOOM in 1 2; do
        for ISSUE64_THEME in light dark; do
            ISSUE64_CASE_JSON="$ISSUE64_RUN/layout-cases/layout-$ISSUE64_WIDTH-$ISSUE64_ZOOM-$ISSUE64_THEME.json"
            ISSUE64_CASE_LOG="$ISSUE64_RUN/layout-cases/layout-$ISSUE64_WIDTH-$ISSUE64_ZOOM-$ISSUE64_THEME.log"
            run_supervised_stage "layout-$ISSUE64_WIDTH-$ISSUE64_ZOOM-$ISSUE64_THEME" 60 "$ISSUE64_CASE_JSON" "$ISSUE64_CASE_LOG" "$ISSUE64_RUN" FLUX_MATH_PROBE_WIDTH="$ISSUE64_WIDTH" FLUX_MATH_PROBE_ZOOM="$ISSUE64_ZOOM" FLUX_MATH_PROBE_THEME="$ISSUE64_THEME" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/math-layout.js" "$ISSUE64_RUN/input.json" 45
            ISSUE64_LAYOUT_CASE_FILES+=("$ISSUE64_CASE_JSON")
        done
    done
done
# B18-04 & B21-24: Validate explicit 12 case files and publish BOTH summary AND one atomic verified
# bundle containing the exact validated rows + summary so report.json cannot diverge from certified cases!
run_supervised_stage "layout-matrix-verification" 45 "$ISSUE64_RUN/layout-matrix-verification.out" "$ISSUE64_RUN/layout-matrix-verification.err" "$ISSUE64_RUN" -- python3 "$FROZEN_VALIDATION_DIR/scripts/issue64/verify-math-layout-matrix.py" --output "$ISSUE64_RUN/layout-matrix-verification.json" --bundle-output "$ISSUE64_RUN/layout-matrix-bundle.json" "${ISSUE64_LAYOUT_CASE_FILES[@]}"
verify_frozen_validation_tree "asset-closure"
run_supervised_stage "asset-closure-static" 45 "$ISSUE64_RUN/asset-closure.json" "$ISSUE64_RUN/asset-closure-static.err" "$ISSUE64_RUN" -- python3 "$FROZEN_VALIDATION_DIR/scripts/issue64/asset-closure.py" --renderer-dir "$FROZEN_VALIDATION_DIR/web-renderer" "$FROZEN_DIST"
run_supervised_stage "asset-closure-runtime" 75 "$ISSUE64_RUN/asset-runtime.json" "$ISSUE64_RUN/asset-runtime.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/asset-closure.js" "$ISSUE64_RUN/asset-closure.json" 60
# B27-32 & B27-33: Separate fault-fixture construction from negative static execution, invoke
# asset-closure.py under run_supervised_stage_rc with a bounded deadline, require exact exit code 1,
# AND require stderr to identify the exact deleted `double-struck-*` relative path!
python3 - "$ISSUE64_RUN" "$FROZEN_DIST" <<'PY_PREP_FAULT'
from pathlib import Path
import json, shutil, sys
out = Path(sys.argv[1])
frozen_dist = Path(sys.argv[2])
fault = out / 'missing-glyph-bundle'
shutil.copytree(frozen_dist, fault, symlinks=True)
modules = json.loads((out / 'asset-closure.json').read_text(encoding='utf-8'))['modules']
missing = next(name for name in modules if Path(name).name.startswith('double-struck-'))
(fault / missing).unlink()
(out / 'missing-glyph-path.txt').write_text(missing, encoding='utf-8')
PY_PREP_FAULT
STATIC_FAULT_RC=0
run_supervised_stage_rc "asset-fault-static" 45 "$ISSUE64_RUN/asset-fault-static.out" "$ISSUE64_RUN/asset-fault-static.log" "$ISSUE64_RUN" -- python3 "$FROZEN_VALIDATION_DIR/scripts/issue64/asset-closure.py" --renderer-dir "$FROZEN_VALIDATION_DIR/web-renderer" "$ISSUE64_RUN/missing-glyph-bundle" || STATIC_FAULT_RC=$?
python3 - "$ISSUE64_RUN" "$STATIC_FAULT_RC" <<'PY_VERIFY_STATIC_FAULT'
from pathlib import Path
import sys
out = Path(sys.argv[1])
rc = int(sys.argv[2])
if rc == 0:
    raise SystemExit('Missing glyph escaped static verification (exited 0)')
if rc != 1:
    raise SystemExit(
        f'Static missing-glyph verification exited with unexpected code {rc} '
        '(expected 1; timeouts=124, unresolved=125, and crashes/signals are rejected)'
    )
expected_missing = (out / 'missing-glyph-path.txt').read_text(encoding='utf-8').strip()
stderr_text = (out / 'asset-fault-static.log').read_text(encoding='utf-8', errors='replace')
expected_needle = f'Missing or escaping bundled resource: {expected_missing}'
if expected_needle not in stderr_text:
    raise SystemExit(
        f'Static missing-glyph failure did not identify the removed resource {expected_missing!r} '
        f'(expected {expected_needle!r}):\n{stderr_text}'
    )
PY_VERIFY_STATIC_FAULT
# B15-31 & B23-38: Require exact script-exception exit code 1 (NOT timeout exit 2/124/125!) AND
# exact structured module path match against the deleted `double-struck-*` relative path!
FAULT_RC=0
run_supervised_stage_rc "asset-fault-runtime" 45 "$ISSUE64_RUN/asset-fault-runtime.json" "$ISSUE64_RUN/asset-fault-runtime.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$ISSUE64_RUN/missing-glyph-bundle" "$FROZEN_VALIDATION_DIR/scripts/issue64/asset-closure.js" "$ISSUE64_RUN/asset-closure.json" 30 || FAULT_RC=$?
python3 - "$ISSUE64_RUN" "$FAULT_RC" <<'PY_VERIFY_FAULT'
from pathlib import Path
import json, re, sys
out = Path(sys.argv[1])
fault_rc = int(sys.argv[2])
if fault_rc == 0:
    raise SystemExit('Missing glyph escaped native module verification')
if fault_rc != 1:
    raise SystemExit(f'Native glyph fault exited with unexpected code {fault_rc} (expected 1; timeouts=2/124/125 and crashes are rejected)')
expected_module = (out / 'missing-glyph-path.txt').read_text(encoding='utf-8').strip()
log_text = (out / 'asset-fault-runtime.log').read_text(encoding='utf-8', errors='replace')
err_pat = re.compile(r'Importing a module script failed|Failed to fetch dynamically imported module|error loading dynamically imported module', re.I)
matched = False
for line in log_text.splitlines():
    idx = line.find('ISSUE64_IMPORT_FAILURE ')
    if idx < 0:
        continue
    raw_json = line[idx + len('ISSUE64_IMPORT_FAILURE '):].strip()
    try:
        rec = json.loads(raw_json)
    except Exception:
        continue
    if (
        isinstance(rec, dict)
        and rec.get('stage') == 'module-import'
        and rec.get('module') == expected_module
        and err_pat.search(str(rec.get('message') or ''))
    ):
        matched = True
        break
if not matched:
    raise SystemExit(
        f'Native glyph fault did not match expected deleted module {expected_module!r} with module-import failure:\n{log_text}'
    )
PY_VERIFY_FAULT
verify_frozen_validation_tree "production-and-offline"
run_supervised_stage "resource-failure" 45 "$ISSUE64_RUN/resource-failure.json" "$ISSUE64_RUN/resource-failure.log" "$ISSUE64_RUN" FLUX_MATH_PROBE_FEEDBACK_RECORDING=1 -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$ISSUE64_RUN/missing-glyph-bundle" "$FROZEN_VALIDATION_DIR/scripts/issue64/resource-failure.js" "$ISSUE64_RUN/asset-closure.json" 30
run_supervised_stage "reference-geometry" 60 "$ISSUE64_RUN/reference-geometry.json" "$ISSUE64_RUN/reference-geometry.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/math-reference-geometry.js" "$ISSUE64_RUN/input.json" 45
run_supervised_stage "production-corpus" 110 "$ISSUE64_RUN/production.json" "$ISSUE64_RUN/production.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR/scripts/issue64/production-corpus.js" "$ISSUE64_RUN/input.json" 90
python3 - "$ISSUE64_RUN" <<'PY'
from pathlib import Path
import json,sys
out=Path(sys.argv[1]);result=json.loads((out/'production.json').read_text());html=result.pop('html');(out/'export.html').write_text(html)
if '<head>' not in html:
    raise SystemExit('Exported HTML missing <head>')
csp='<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; img-src data:; font-src \'none\'">'
(out/'offline.html').write_text(html.replace('<head>','<head>'+csp,1))
(out/'production-summary.json').write_text(json.dumps(result,indent=2)+'\n')
PY
run_supervised_stage "offline-export" 45 "$ISSUE64_RUN/offline.json" "$ISSUE64_RUN/offline.log" "$ISSUE64_RUN" -- "$ISSUE64_RUN/probe" 'flux-renderer://bundle/offline.html' "$ISSUE64_RUN" "$FROZEN_VALIDATION_DIR/scripts/issue64/offline-export.js" "$ISSUE64_RUN/input.json" 30
python3 - "$ISSUE64_RUN" "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR" "$PENDING_REPORT_DIGEST_FILE" <<'PY'
from pathlib import Path
import importlib.util,json,os,sys,subprocess,hashlib
out=Path(sys.argv[1]);frozen_dist=Path(sys.argv[2]);frozen_val=Path(sys.argv[3]);digest_out=Path(sys.argv[4])
if digest_out.is_dir():
    raise SystemExit(f'Expected file path for pending digest output, got directory: {digest_out}')
if 'CSP ' in (out/'offline.log').read_text():
    raise SystemExit('Offline export requested blocked resources')
start_pin=json.loads((out/'start-pin.json').read_text(encoding='utf-8'))
dist_pin=json.loads((out/'frozen-dist-pin.json').read_text(encoding='utf-8'))
input_pin=json.loads((out/'input-pin.json').read_text(encoding='utf-8'))
# B21-23: Confirm input.json bytes still match the retained-bytes payload digest before reporting.
if hashlib.sha256((out/'input.json').read_bytes()).hexdigest()!=input_pin['inputPayloadSha256']:
    raise SystemExit('input.json changed after verified corpus generation')
# B21-28: Verify native asset-closure probe imported EVERY module declared by the static closure
# check (covering all 40 mandatory MathJax dynamic glyph modules)!
static_closure=json.loads((out/'asset-closure.json').read_text(encoding='utf-8'))
native_closure=json.loads((out/'asset-runtime.json').read_text(encoding='utf-8'))
expected_modules=static_closure.get('modules') or []
loaded_modules=native_closure.get('loadedModuleFiles')
if len(expected_modules)<40 or not isinstance(loaded_modules,list) or set(loaded_modules)!=set(expected_modules) or native_closure.get('loadedModules')!=len(expected_modules):
    raise SystemExit(
        f"Native asset-closure import set disagrees with static closure inventory "
        f"(expected {len(expected_modules)} modules, native loaded={native_closure.get('loadedModules')})"
    )
# B21-24: Load BOTH mathLayout rows AND mathLayoutMatrix summary from the single atomic verified
# bundle AND re-validate the exact in-memory rows before writing report.json!
layout_bundle=json.loads((out/'layout-matrix-bundle.json').read_text(encoding='utf-8'))
spec=importlib.util.spec_from_file_location('verify_math_layout_matrix',str(frozen_val/'scripts/issue64/verify-math-layout-matrix.py'))
vmod=importlib.util.module_from_spec(spec); spec.loader.exec_module(vmod)
in_memory_cases=layout_bundle['cases']
revalidated_summary=vmod.validate_layout_matrix(in_memory_cases)
if revalidated_summary!=layout_bundle['summary']:
    raise SystemExit('Atomic layout-matrix bundle summary disagrees with in-memory revalidation')
report={'sourceCommit':start_pin['startCommit'],'startCommit':start_pin['startCommit'],'platform':subprocess.check_output(['sw_vers','-productVersion'],text=True).strip(),'architecture':subprocess.check_output(['uname','-m'],text=True).strip(),'bundleIndexSha256':dist_pin['bundleIndexSha256'],'frozenBundleTreeSha256':dist_pin['treeDigest'],'fixtureManifestSha256':input_pin['fixtureManifestSha256'],'mathCasesSha256':input_pin['mathCasesSha256'],'inputPayloadSha256':input_pin['inputPayloadSha256'],'production':json.loads((out/'production-summary.json').read_text()),'offline':json.loads((out/'offline.json').read_text()),'notCovered':['actual selected App/QuickLook/Finder UI','VoiceOver speech','PDF visual inspection','memory acceptance','independent reviewer sign-off']}
report['assetClosure']={'static':static_closure,'native':native_closure,'missingGlyphDetected':{'static':True,'native':True,'module':(out/'missing-glyph-path.txt').read_text(encoding='utf-8').strip()}}
report['resourceFailure']=json.loads((out/'resource-failure.json').read_text())
# B35-27 & B15: Verify pinned math-resource-boundary and http-resource-boundary bytes did not drift
# AND revalidate complete local MathML boundary semantics, HTTP completion flags, positive control,
# and zero forbidden counts in memory before writing report.json or printing PASS!
import importlib.util as _ilu
_vpath = frozen_val / 'scripts/issue64/verify-math-resource-http.py'
_vspec = _ilu.spec_from_file_location('verify_math_resource_http_agg', str(_vpath))
if _vspec is None or _vspec.loader is None:
    raise SystemExit(f'Could not load shared MathML probe validator during aggregation: {_vpath}')
_vmod = _ilu.module_from_spec(_vspec)
_vspec.loader.exec_module(_vmod)
math_boundary_pin=json.loads((out/'math-resource-boundary-pin.json').read_text(encoding='utf-8'))
http_boundary_pin=json.loads((out/'http-resource-boundary-pin.json').read_text(encoding='utf-8'))
math_boundary_json_bytes=(out/'math-resource-boundary.json').read_bytes()
math_boundary_log_bytes=(out/'math-resource-boundary.log').read_bytes()
if hashlib.sha256(math_boundary_json_bytes).hexdigest()!=math_boundary_pin['jsonSha256'] or hashlib.sha256(math_boundary_log_bytes).hexdigest()!=math_boundary_pin['logSha256']:
    raise SystemExit('math-resource-boundary evidence changed after stage completion')
try:
    math_boundary_obj=_vmod.validate_math_probe_payload(
        math_boundary_json_bytes.decode('utf-8'),
        resource_url='issue64-forbidden-math-glyph.svg',
    )
except ValueError as exc:
    raise SystemExit(f'math-resource-boundary.json failed semantic revalidation during aggregation: {exc}')
sentinel_count=math_boundary_log_bytes.decode('utf-8',errors='replace').count('FORBIDDEN_MATH_RESOURCE_REQUEST')
if sentinel_count!=0:
    raise SystemExit(f'math-resource-boundary observed {sentinel_count} forbidden resource request(s)')
http_report_bytes=(out/'http-resource-boundary/report.json').read_bytes()
if hashlib.sha256(http_report_bytes).hexdigest()!=http_boundary_pin['reportSha256']:
    raise SystemExit('http-resource-boundary/report.json changed after stage completion')
http_report_obj=json.loads(http_report_bytes.decode('utf-8'))
if (
    not isinstance(http_report_obj,dict)
    or http_report_obj.get('complete') is not True
    or http_report_obj.get('ordinaryImageLoaded') is not True
    or not isinstance(http_report_obj.get('ordinaryImageRequests'),int)
    or isinstance(http_report_obj.get('ordinaryImageRequests'),bool)
    or http_report_obj['ordinaryImageRequests']<1
    or not isinstance(http_report_obj.get('mathematicalImageRequests'),int)
    or isinstance(http_report_obj.get('mathematicalImageRequests'),bool)
    or http_report_obj['mathematicalImageRequests']!=0
):
    raise SystemExit(f'http-resource-boundary/report.json failed revalidation during aggregation: {http_report_obj!r}')
report['mathResourceBoundary']=math_boundary_obj
report['mathResourceBoundary']['sentinelResourceRequests']=sentinel_count
report['mathResourceHTTP']=http_report_obj
report['mathLayout']=in_memory_cases
report['mathLayoutMatrix']=revalidated_summary
report['unverifiedOutOfScope']=[
    'macOS 11 runtime: waived per maintainer decision (2026-11-09)',
    'Intel (x86_64) hardware runtime: pending separate validation on an Intel device (required per AGENTS.md)',
]
report['referenceGeometry']=json.loads((out/'reference-geometry.json').read_text())
report['firstLoadCompatibility']=json.loads((out/'first-load-compat.json').read_text())
report['nativeInteractiveSuite']='pending'
report['worktreeDirty']=start_pin['worktreeDirty']
report['validationSourceHashes']=start_pin['validationSourceHashes']
pending_bytes=(json.dumps(report,ensure_ascii=False,indent=2)+'\n').encode('utf-8')
pending_sha=hashlib.sha256(pending_bytes).hexdigest()
import tempfile as _tf_pending
_pfd, _ptmp = _tf_pending.mkstemp(prefix='.report.pending.', suffix='.tmp', dir=str(out))
try:
    with os.fdopen(_pfd, 'wb') as _pfh:
        _pfh.write(pending_bytes)
        _pfh.flush()
        os.fsync(_pfh.fileno())
    os.replace(_ptmp, out/'report.json')
    _pdfd = os.open(str(out), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(_pdfd)
    finally:
        os.close(_pdfd)
except BaseException:
    try:
        os.unlink(_ptmp)
    except OSError:
        pass
    raise
digest_out.write_text(pending_sha + '\n', encoding='utf-8')
print('PASS noninteractive renderer and standalone-HTML checks; native interaction remains pending')
print('Evidence:',out)
print('Not covered by this runner:',', '.join(report['notCovered']))
PY
PENDING_REPORT_SHA256=$(cat "$PENDING_REPORT_DIGEST_FILE")
rm -f "$PENDING_REPORT_DIGEST_FILE"
if ! [[ "$PENDING_REPORT_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    printf 'Failed to capture valid pending report.json SHA-256 before native suite\n' >&2
    exit 1
fi
verify_frozen_validation_tree "native-interactive-suite"
ISSUE64_NATIVE_RC=0
run_supervised_stage_rc "native-interactive-suite" "${ISSUE64_NATIVE_SUITE_TIMEOUT:-420}" \
    "$ISSUE64_RUN/native-suite.log" "$ISSUE64_RUN/native-suite.log" "$ISSUE64_RUN" \
    "FLUX_WEBKIT_SOURCE_ROOT=$FROZEN_VALIDATION_DIR" \
    -- "$FROZEN_VALIDATION_DIR/scripts/test-renderer-webkit.sh" "$FROZEN_DIST" || ISSUE64_NATIVE_RC=$?
# B25-44 & B32-28: Classify native suite outcome once without erasing signal interruptions (>128),
# timeouts (124), confirmed-drained forced cleanup (123), or unresolved ownership (125)!
if [ "$ISSUE64_NATIVE_RC" -eq 0 ]; then
    ISSUE64_NATIVE_STATUS=passed
elif [ "$ISSUE64_NATIVE_RC" -eq 124 ]; then
    ISSUE64_NATIVE_STATUS=timed-out
elif [ "$ISSUE64_NATIVE_RC" -eq 123 ]; then
    ISSUE64_NATIVE_STATUS=forced-cleanup
elif [ "$ISSUE64_NATIVE_RC" -eq 125 ]; then
    ISSUE64_NATIVE_STATUS=unresolved-group
elif [ "$ISSUE64_NATIVE_RC" -gt 128 ]; then
    ISSUE64_NATIVE_STATUS=interrupted
else
    ISSUE64_NATIVE_STATUS=failed
fi
verify_frozen_validation_tree "completion"
python3 - "$ISSUE64_RUN" "$ISSUE64_NATIVE_STATUS" "$ISSUE64_NATIVE_RC" "$FROZEN_DIST" "$FROZEN_VALIDATION_DIR" "$PENDING_REPORT_SHA256" <<'PYNATIVE'
from pathlib import Path
import hashlib,json,os,stat,subprocess,sys,tempfile
out=Path(sys.argv[1]);p=out/'report.json';status=sys.argv[2];native_rc=int(sys.argv[3]);frozen_dist=Path(sys.argv[4]);frozen_val=Path(sys.argv[5]);expected_pending_sha=sys.argv[6].strip().lower()
# R62 B-F03: Bind the exact pending report.json serialized bytes (and pending schema + startCommit)
# carried across the native suite call before promoting to completed report.json atomically!
_o_flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0)
try:
    _rfd = os.open(str(p), _o_flags)
except OSError as exc:
    raise SystemExit(f'Pending report.json unavailable or symlinked after native suite ({p}): {exc}') from exc
try:
    _rst = os.fstat(_rfd)
    if not stat.S_ISREG(_rst.st_mode):
        raise SystemExit(f'Pending report.json is not a regular file: {p}')
    pending_raw = b''
    while True:
        _chunk = os.read(_rfd, 65536)
        if not _chunk:
            break
        pending_raw += _chunk
finally:
    os.close(_rfd)
actual_pending_sha = hashlib.sha256(pending_raw).hexdigest()
if actual_pending_sha != expected_pending_sha:
    raise SystemExit(
        f'Pending report.json changed during native interactive suite '
        f'(expected={expected_pending_sha}, actual={actual_pending_sha}); refusing to promote replaced report.'
    )
report = json.loads(pending_raw.decode('utf-8'))
# B15-30, B22-49 & B27-31: Verify checkout revision, working-tree status, source hashes, frozen
# validation tree hashes, and frozen dist strict entry-type inventory did NOT drift!
start_pin=json.loads((out/'start-pin.json').read_text(encoding='utf-8'))
dist_pin=json.loads((out/'frozen-dist-pin.json').read_text(encoding='utf-8'))
required_pending_keys = (
    'sourceCommit', 'startCommit', 'bundleIndexSha256', 'frozenBundleTreeSha256',
    'fixtureManifestSha256', 'mathCasesSha256', 'inputPayloadSha256',
    'production', 'offline', 'assetClosure', 'resourceFailure',
    'mathResourceBoundary', 'mathResourceHTTP', 'mathLayout', 'mathLayoutMatrix',
    'referenceGeometry', 'firstLoadCompatibility', 'nativeInteractiveSuite',
)
if (
    not isinstance(report, dict)
    or any(k not in report for k in required_pending_keys)
    or report.get('nativeInteractiveSuite') != 'pending'
    or report.get('startCommit') != start_pin['startCommit']
    or report.get('sourceCommit') != start_pin['startCommit']
    or report.get('bundleIndexSha256') != dist_pin['bundleIndexSha256']
    or report.get('frozenBundleTreeSha256') != dist_pin['treeDigest']
):
    raise SystemExit('Pending report.json failed pending-schema or startCommit verification; refusing promotion.')
end_commit=subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip()
end_status_sha=hashlib.sha256(subprocess.check_output(['git','status','--porcelain','-z'])).hexdigest()
end_src_hashes={n:hashlib.sha256(Path(n).read_bytes()).hexdigest() for n in start_pin['validationSourceHashes']}
end_frozen_hashes={n:hashlib.sha256((frozen_val/n).read_bytes()).hexdigest() for n in start_pin['validationSourceHashes']}
def _raise_end_walk_error(exc: OSError) -> None:
    raise exc
end_dist_inv={}
for cur_dir, dirnames, filenames in os.walk(frozen_dist, topdown=True, followlinks=False, onerror=_raise_end_walk_error):
    dirnames.sort(); filenames.sort()
    cur_p = Path(cur_dir)
    for dname in dirnames:
        dp = cur_p / dname
        st = os.lstat(dp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise SystemExit(f'Frozen renderer dist gained symlink/non-dir entry mid-run: {dp.relative_to(frozen_dist).as_posix()}')
        end_dist_inv[dp.relative_to(frozen_dist).as_posix()] = {'type': 'dir'}
    for fname in filenames:
        fp = cur_p / fname
        st = os.lstat(fp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise SystemExit(f'Frozen renderer dist gained symlink/non-regular file mid-run: {fp.relative_to(frozen_dist).as_posix()}')
        end_dist_inv[fp.relative_to(frozen_dist).as_posix()] = {'type': 'file', 'sha256': hashlib.sha256(fp.read_bytes()).hexdigest()}
end_dist_tree=hashlib.sha256(json.dumps(end_dist_inv,sort_keys=True).encode('utf-8')).hexdigest()
if end_commit != start_pin['startCommit']:
    raise SystemExit(f"Checkout HEAD switched mid-run ({start_pin['startCommit']} -> {end_commit}); refusing mixed-revision report.")
if end_status_sha != start_pin['startStatusSha256']:
    raise SystemExit('Working-tree git status changed mid-run; refusing mixed-state report.')
if end_src_hashes != start_pin['validationSourceHashes']:
    raise SystemExit('Validation source files changed mid-run; refusing mixed-source report.')
if end_frozen_hashes != start_pin['validationSourceHashes']:
    raise SystemExit('Frozen validation directory changed mid-run; refusing mixed-source report.')
renderer_root = Path('web-renderer')
root_st = os.lstat(renderer_root)
if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
    raise SystemExit(f'Renderer source root must be a real directory (not a symlink): {renderer_root}')
excluded_top_dirs = {'dist', 'node_modules', '.vite', 'coverage'}
def _raise_end_err(exc: OSError) -> None:
    raise exc
end_renderer_hashes = {}
for cur_dir, dirnames, filenames in os.walk(renderer_root, topdown=True, followlinks=False, onerror=_raise_end_err):
    cur_p = Path(cur_dir)
    if cur_p == renderer_root:
        dirnames[:] = [d for d in sorted(dirnames) if d not in excluded_top_dirs]
    else:
        dirnames.sort()
    filenames.sort()
    for dname in dirnames:
        dp = cur_p / dname
        st = os.lstat(dp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise SystemExit(f'Refusing symlinked or non-directory entry in web-renderer source tree: {dp.as_posix()}')
    for fname in filenames:
        if fname == '.DS_Store':
            continue
        fp = cur_p / fname
        st = os.lstat(fp)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise SystemExit(f'Refusing symlinked or non-regular input in web-renderer source tree: {fp.as_posix()}')
        end_renderer_hashes[fp.as_posix()] = hashlib.sha256(fp.read_bytes()).hexdigest()
if end_renderer_hashes != start_pin['rendererInputTreeHashes']:
    raise SystemExit('Renderer source/test/config inputs changed mid-run; refusing mixed-renderer report.')
if end_dist_tree != dist_pin['treeDigest']:
    raise SystemExit('Frozen renderer dist changed mid-run; refusing mixed-bundle report.')
# B15: Re-verify pinned local math-resource-boundary bytes & semantics immediately before PASS
# (or whenever the pin exists alongside a run)!
_mb_pin_path = out / 'math-resource-boundary-pin.json'
if status == 'passed' or _mb_pin_path.exists():
    _mb_pin = json.loads(_mb_pin_path.read_text(encoding='utf-8'))
    _mb_bytes = (out / 'math-resource-boundary.json').read_bytes()
    _mb_log = (out / 'math-resource-boundary.log').read_bytes()
    if (
        hashlib.sha256(_mb_bytes).hexdigest() != _mb_pin['jsonSha256']
        or hashlib.sha256(_mb_log).hexdigest() != _mb_pin['logSha256']
    ):
        raise SystemExit('math-resource-boundary evidence changed before final PASS.')
    import importlib.util as _ilu_final
    _fspec = _ilu_final.spec_from_file_location(
        'verify_math_resource_http_final',
        str(frozen_val / 'scripts/issue64/verify-math-resource-http.py'),
    )
    if _fspec is None or _fspec.loader is None:
        raise SystemExit('Could not load shared MathML probe validator before final PASS.')
    _fmod = _ilu_final.module_from_spec(_fspec)
    _fspec.loader.exec_module(_fmod)
    try:
        _fmod.validate_math_probe_payload(_mb_bytes.decode('utf-8'), resource_url='issue64-forbidden-math-glyph.svg')
    except ValueError as exc:
        raise SystemExit(f'math-resource-boundary.json failed final semantic check: {exc}')
if status=='failed' and any(reason in (out/'native-suite.log').read_text() for reason in [
    'Environment: native test window did not become active',
    'Environment: foreground test interaction is disabled by window policy',
    'Environment: required test display is unavailable or too small',
    'Environment: test window could not acquire focus',
    'Foreground WebKit document did not receive focus',
    'window did not become key/active',
]):status='blocked-environment'
report['endCommit']=end_commit
report['nativeInteractiveSuite']=status
report['nativeInteractiveExitCode']=native_rc
final_bytes=(json.dumps(report,ensure_ascii=False,indent=2)+'\n').encode('utf-8')
_ffd, _ftmp = tempfile.mkstemp(prefix='.report.final.', suffix='.tmp', dir=str(out))
try:
    with os.fdopen(_ffd, 'wb') as _ffh:
        _ffh.write(final_bytes)
        _ffh.flush()
        os.fsync(_ffh.fileno())
    os.replace(_ftmp, p)
    _fdfd = os.open(str(out), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(_fdfd)
    finally:
        os.close(_fdfd)
except BaseException:
    try:
        os.unlink(_ftmp)
    except OSError:
        pass
    raise
print('Native interactive suite:',status)
PYNATIVE
if [ "$ISSUE64_NATIVE_STATUS" != "passed" ]; then
    exit "${ISSUE64_NATIVE_RC:-1}"
fi
printf 'PASS complete current-machine renderer suite: %s\n' "$ISSUE64_RUN"
