#!/usr/bin/env bash
# Developer comparison/rollback artifact; never installs or replaces an app.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJECT_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
if [[ $# -ne 2 || ( "$1" != current && "$1" != legacy ) ]]; then
    printf 'Usage: %s current|legacy NEW_OUTPUT_DIRECTORY\n' "$0" >&2
    exit 2
fi
# R51 F-05: Reject inherited Git redirection variables and verify physical checkout root BEFORE
# creating the output directory or recording sourceCommit/profile provenance.
if [ -f "$SCRIPT_DIR/release-repo-guard.sh" ]; then
    # shellcheck source=scripts/release-repo-guard.sh
    source "$SCRIPT_DIR/release-repo-guard.sh"
    require_unredirected_release_checkout "$PROJECT_ROOT" "math backend build"
else
    for _git_var in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE GIT_INDEX_FILE; do
        if [ "${!_git_var+x}" = "x" ] && [ -n "${!_git_var}" ]; then
            echo "❌ Error: Redirected Git environment variable ${_git_var} is not supported during math backend build; unset ${_git_var} and run from the target checkout." >&2
            exit 1
        fi
    done
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE GIT_INDEX_FILE
    _phys_root=$(cd "$PROJECT_ROOT" && pwd -P)
    _phys_cwd=$(pwd -P)
    if [ "$_phys_cwd" != "$_phys_root" ]; then
        echo "❌ Error: math backend build must run from repository root ${_phys_root} (current working directory is ${_phys_cwd})." >&2
        exit 1
    fi
    _git_top=$(git -C "$_phys_root" rev-parse --show-toplevel 2>/dev/null) || {
        echo "❌ Error: Could not resolve Git repository top-level during math backend build." >&2
        exit 1
    }
    _phys_top=$(cd "$_git_top" && pwd -P)
    if [ "$_phys_top" != "$_phys_root" ]; then
        echo "❌ Error: Git top-level (${_phys_top}) disagrees with checkout root (${_phys_root}) during math backend build." >&2
        exit 1
    fi
fi
PROFILE="$1"
ARTIFACT=$(python3 - "$PROJECT_ROOT" "$2" <<'PY'
from pathlib import Path
import os, sys

def file_id(p: Path):
    try:
        st = os.stat(p)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None

def ancestor_ids(p: Path):
    ids = set()
    cur = p
    while True:
        fid = file_id(cur)
        if fid is not None:
            ids.add(fid)
        if cur.parent == cur:
            break
        cur = cur.parent
    return ids

root = Path(sys.argv[1]).resolve()
requested = Path(sys.argv[2]).expanduser()
if not requested.is_absolute():
    requested = Path.cwd() / requested
if requested.exists() or requested.is_symlink():
    raise SystemExit('Output directory already exists; choose a new directory.')
out = requested.resolve()
protected = [root / 'web-renderer', root / '.git']
protected_ids = {fid for p in protected for fid in (file_id(p),) if fid is not None}
out_anc_ids = ancestor_ids(out)
if any(out == p or p in out.parents or out in p.parents for p in protected) or (protected_ids & out_anc_ids):
    raise SystemExit('Choose an output directory outside web-renderer and .git, such as /tmp.')
print(out)
PY
)
mkdir "$ARTIFACT"
python3 - "$PROJECT_ROOT" "$ARTIFACT" <<'PY_RECHK'
from pathlib import Path
import os, sys
root = Path(sys.argv[1]).resolve()
out = Path(sys.argv[2]).resolve()
protected_ids = set()
for p in (root / 'web-renderer', root / '.git'):
    if p.exists():
        st = os.stat(p)
        protected_ids.add((st.st_dev, st.st_ino))
cur = out
while True:
    st = os.stat(cur)
    if (st.st_dev, st.st_ino) in protected_ids:
        try:
            os.rmdir(out)
        except OSError:
            pass
        raise SystemExit('Output directory aliases web-renderer or .git; refusing build.')
    if cur.parent == cur:
        break
    cur = cur.parent
PY_RECHK
trap 'printf "Backend build failed; inspect %s\n" "$ARTIFACT" >&2' ERR
cd "$PROJECT_ROOT"
if [[ "$PROFILE" == legacy ]]; then
    SOURCE_COMMIT=4844b1505e7116cc7b16e2a0cbe891c600d00180
    mkdir "$ARTIFACT/source"
    git archive "$SOURCE_COMMIT" web-renderer | tar -x -C "$ARTIFACT/source"
    RENDERER_SOURCE="$ARTIFACT/source/web-renderer"
    (cd "$RENDERER_SOURCE" && npm ci) > "$ARTIFACT/install.log" 2>&1
    (cd "$RENDERER_SOURCE" && npm run build -- --outDir "$ARTIFACT/bundle") > "$ARTIFACT/build.log" 2>&1
    python3 - "$PROFILE" "$ARTIFACT" "$SOURCE_COMMIT" "$RENDERER_SOURCE" <<'PY'
from pathlib import Path
import hashlib,json,subprocess,sys
profile,out,commit,source=sys.argv[1:];out=Path(out);source=Path(source)
digest=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
report={'profile':profile,'sourceCommit':commit,'legacyRelease':'v1.42.645','rendererWorkingTreeChanges':[],'packageLockSha256':digest(source/'package-lock.json'),'bundleIndexSha256':digest(out/'bundle/index.html'),'nodeVersion':subprocess.check_output(['node','--version'],text=True).strip(),'bundleDirectory':str(out/'bundle'),'scope':'Complete renderer version/configuration for developer comparison; no per-formula engine mixing and no installation. Legacy is not eligible for issue-64 feature acceptance.'}
(out/'profile.json').write_text(json.dumps(report,indent=2)+'\n')
PY
else
    # B18-23: Snapshot HEAD, package-lock digest, git status, and complete renderer input tree
    # BEFORE building and re-verify after building so a concurrent checkout switch or edit can
    # never produce a profile.json mixing two different source revisions!
    RENDERER_SOURCE="$PROJECT_ROOT/web-renderer"
    PRE_SNAPSHOT=$(python3 - "$PROJECT_ROOT" "$RENDERER_SOURCE" <<'PY_SNAP'
from pathlib import Path
import hashlib, json, os, subprocess, sys

root = Path(sys.argv[1])
src = Path(sys.argv[2])

def snapshot() -> dict:
    head = subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip()
    raw_status = subprocess.check_output(['git', '-C', str(root), 'status', '--porcelain', '-z', '--', 'web-renderer'])
    status_lines = subprocess.check_output(['git', '-C', str(root), 'status', '--porcelain', '--', 'web-renderer'], text=True).splitlines()
    lock_sha = hashlib.sha256((src / 'package-lock.json').read_bytes()).hexdigest()
    h = hashlib.sha256()
    # B30-26: Fail closed on any directory enumeration error in BOTH snapshot passes.
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    for dirpath, dirnames, filenames in os.walk(src, followlinks=False, onerror=_raise_walk_error):
        kept_dirs = []
        for d in sorted(dirnames):
            if d in ('node_modules', 'dist', '.git'):
                continue
            dp = Path(dirpath) / d
            if dp.is_symlink():
                rel = dp.relative_to(src).as_posix()
                raise SystemExit(f'Refusing symlinked directory in profiled web-renderer input tree: {rel}')
            kept_dirs.append(d)
        dirnames[:] = kept_dirs
        for fname in sorted(filenames):
            fp = Path(dirpath) / fname
            rel = fp.relative_to(src).as_posix()
            if fp.is_symlink():
                raise SystemExit(f'Refusing symlinked file in profiled web-renderer input tree: {rel}')
            h.update(rel.encode('utf-8') + b'\0')
            h.update(b'F' + hashlib.sha256(fp.read_bytes()).digest() + b'\0')
    return {
        'head': head,
        'statusSha256': hashlib.sha256(raw_status).hexdigest(),
        'statusLines': status_lines,
        'packageLockSha256': lock_sha,
        'treeDigest': h.hexdigest(),
    }

print(json.dumps(snapshot(), sort_keys=True))
PY_SNAP
    )
    (cd "$RENDERER_SOURCE" && npm run build -- --outDir "$ARTIFACT/bundle") > "$ARTIFACT/build.log" 2>&1
    if [[ -n "${FLUX_TEST_MATH_BACKEND_READY_FILE:-}" ]]; then
        printf 'ready\n' > "$FLUX_TEST_MATH_BACKEND_READY_FILE"
    fi
    if [[ -n "${FLUX_TEST_MATH_BACKEND_RELEASE_FILE:-}" ]]; then
        python3 - "$FLUX_TEST_MATH_BACKEND_RELEASE_FILE" <<'PY_WAIT'
import sys, time
from pathlib import Path
target = Path(sys.argv[1])
dl = time.monotonic() + 10.0
while time.monotonic() < dl and not target.exists():
    time.sleep(0.02)
PY_WAIT
    fi
    python3 - "$PROFILE" "$ARTIFACT" "$PROJECT_ROOT" "$RENDERER_SOURCE" "$PRE_SNAPSHOT" <<'PY_VERIFY'
from pathlib import Path
import hashlib, json, os, subprocess, sys

profile, out_raw, root_raw, source_raw, pre_raw = sys.argv[1:6]
out = Path(out_raw)
root = Path(root_raw)
src = Path(source_raw)
pre = json.loads(pre_raw)

post_head = subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip()
post_raw_status = subprocess.check_output(['git', '-C', str(root), 'status', '--porcelain', '-z', '--', 'web-renderer'])
post_status_sha = hashlib.sha256(post_raw_status).hexdigest()
post_lock_sha = hashlib.sha256((src / 'package-lock.json').read_bytes()).hexdigest()
h = hashlib.sha256()
# B30-26: Fail closed on any directory enumeration error in BOTH snapshot passes.
def _raise_walk_error(exc: OSError) -> None:
    raise exc
for dirpath, dirnames, filenames in os.walk(src, followlinks=False, onerror=_raise_walk_error):
    kept_dirs = []
    for d in sorted(dirnames):
        if d in ('node_modules', 'dist', '.git'):
            continue
        dp = Path(dirpath) / d
        if dp.is_symlink():
            rel = dp.relative_to(src).as_posix()
            raise SystemExit(f'Refusing symlinked directory in profiled web-renderer input tree: {rel}')
        kept_dirs.append(d)
    dirnames[:] = kept_dirs
    for fname in sorted(filenames):
        fp = Path(dirpath) / fname
        rel = fp.relative_to(src).as_posix()
        if fp.is_symlink():
            raise SystemExit(f'Refusing symlinked file in profiled web-renderer input tree: {rel}')
        h.update(rel.encode('utf-8') + b'\0')
        h.update(b'F' + hashlib.sha256(fp.read_bytes()).digest() + b'\0')
post_tree = h.hexdigest()

if (
    post_head != pre['head']
    or post_lock_sha != pre['packageLockSha256']
    or post_status_sha != pre['statusSha256']
    or post_tree != pre['treeDigest']
):
    raise SystemExit(
        'Checkout or web-renderer inputs changed while building current math backend profile '
        f"(head {pre['head'][:12]} -> {post_head[:12]}, lock {pre['packageLockSha256'][:12]} -> {post_lock_sha[:12]}, "
        f"tree {pre['treeDigest'][:12]} -> {post_tree[:12]}); refusing inconsistent profile.json."
    )

digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
report = {
    'profile': profile,
    'sourceCommit': pre['head'],
    'legacyRelease': None,
    'rendererWorkingTreeChanges': pre['statusLines'],
    'packageLockSha256': pre['packageLockSha256'],
    'bundleIndexSha256': digest(out / 'bundle/index.html'),
    'nodeVersion': subprocess.check_output(['node', '--version'], text=True).strip(),
    'bundleDirectory': str(out / 'bundle'),
    'scope': 'Complete renderer version/configuration for developer comparison; no per-formula engine mixing and no installation. Legacy is not eligible for issue-64 feature acceptance.',
}
(out / 'profile.json').write_text(json.dumps(report, indent=2) + '\n')
PY_VERIFY
fi
printf 'Built %s renderer profile: %s/bundle\n' "$PROFILE" "$ARTIFACT"
