#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/.." && pwd)
# R42 F-12: Isolate Git-local environment overrides in child processes so caller hook/wrapper
# GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE never describe another checkout.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX GIT_SUPER_PREFIX
if [[ $# -ne 2 ]]; then
    printf 'Usage: %s /path/to/FluxMarkdown.app NEW_EVIDENCE_DIRECTORY\n' "$0" >&2
    exit 2
fi
ISSUE64_APP_RAW="$1"
ISSUE64_EXPORT_RAW="$2"
# B16-23, B18-19, B22-57, B33-02 & B08: Resolve candidate app, output directory, and provenance ONCE
# against the caller's physical working directory, match existing ancestors to protected roots by
# `(st_dev, st_ino)` (catching case-insensitive APFS aliases like `source.app/Evidence` under `Source.app`),
# create the directory exclusively, re-verify the created path by inode, and pass through losslessly!
RESOLVED_CALLER_PATHS=$(python3 - "$PROJECT_ROOT" "$ISSUE64_APP_RAW" "$ISSUE64_EXPORT_RAW" "${FLUX_CANDIDATE_PROVENANCE_JSON:-}" <<'PY_RESOLVE_CALLER'
import os, shlex, subprocess, sys
from pathlib import Path

def file_id(p: Path):
    try:
        st = os.stat(p)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None

def existing_ancestor_chain(p: Path):
    chain = []
    cur = p
    while True:
        fid = file_id(cur)
        if fid is not None:
            chain.append((cur, fid))
        if cur.parent == cur:
            break
        cur = cur.parent
    return chain

def relative_via_inode(target: Path, root: Path):
    root_id = file_id(root)
    if root_id is None:
        return None
    parts_after = []
    cur = target
    while True:
        fid = file_id(cur)
        if fid == root_id:
            return Path(*reversed(parts_after)) if parts_after else Path(".")
        if cur.parent == cur:
            return None
        parts_after.append(cur.name)
        cur = cur.parent

repo_root = Path(os.path.realpath(sys.argv[1]))
raw_app, raw_out, raw_prov = sys.argv[2:5]
cwd = Path(os.path.realpath(os.getcwd()))

out_p = Path(raw_out).expanduser()
abs_out = (out_p if out_p.is_absolute() else (cwd / out_p)).resolve()

# Reject output inside repo checkout unless gitignored (checking both path & inode identity)!
try:
    rel = abs_out.relative_to(repo_root)
except ValueError:
    rel = relative_via_inode(abs_out, repo_root)
if rel is not None:
    if str(rel) == ".":
        sys.stderr.write(
            f"❌ Output directory '{raw_out}' aliases the repository checkout root; refusing to write.\n"
        )
        raise SystemExit(2)
    top_r = subprocess.run(
        ['git', '-C', str(repo_root), 'rev-parse', '--show-toplevel'],
        capture_output=True,
        text=True,
    )
    if top_r.returncode != 0 or Path(os.path.realpath(top_r.stdout.strip())) != repo_root:
        sys.stderr.write(
            f"❌ Git top-level ({top_r.stdout.strip()!r}) does not match runner checkout root ({repo_root}); refusing git check-ignore.\n"
        )
        raise SystemExit(2)
    chk = subprocess.run(
        ['git', '-C', str(repo_root), 'check-ignore', '-q', '--no-index', str(rel)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if chk.returncode != 0:
        sys.stderr.write(
            f"❌ Output directory '{raw_out}' is inside the repository checkout ({rel}) and is not gitignored; "
            f"writing evidence there would alter git status.\n"
            f"   Choose a directory outside the checkout (e.g. /tmp/issue64-product-export) or under a gitignored path such as build/.\n"
        )
        raise SystemExit(2)

app_p = Path(raw_app).expanduser()
abs_app = Path(os.path.realpath(str(app_p if app_p.is_absolute() else (cwd / app_p))))
if not abs_app.is_dir():
    sys.stderr.write(f"❌ Candidate app bundle not found at caller-resolved path: {abs_app} (input={raw_app!r})\n")
    raise SystemExit(2)
app_id = file_id(abs_app)
out_anc_ids = {fid for _, fid in existing_ancestor_chain(abs_out)}
app_anc_ids = {fid for _, fid in existing_ancestor_chain(abs_app)}
out_self_id = file_id(abs_out)

# Reject output equal to, inside, or enclosing the candidate application bundle (including case aliases)!
if (
    abs_out == abs_app
    or abs_app in abs_out.parents
    or abs_out in abs_app.parents
    or (app_id is not None and app_id in out_anc_ids)
    or (out_self_id is not None and out_self_id in app_anc_ids)
):
    sys.stderr.write(
        f"❌ Output directory '{raw_out}' ({abs_out}) overlaps candidate application bundle '{abs_app}'; "
        f"refusing to write evidence inside or over the candidate app.\n"
    )
    raise SystemExit(2)

if os.path.lexists(abs_out):
    sys.stderr.write(f"❌ Output directory '{raw_out}' ({abs_out}) already exists; pass a brand-new evidence directory.\n")
    raise SystemExit(2)

try:
    os.mkdir(abs_out)
except FileExistsError:
    sys.stderr.write(f"❌ Output directory '{raw_out}' ({abs_out}) already exists; pass a brand-new evidence directory.\n")
    raise SystemExit(2)
except OSError as exc:
    sys.stderr.write(f"❌ Could not create output directory '{raw_out}' ({abs_out}): {exc}\n")
    raise SystemExit(2)

verified_out = Path(os.path.realpath(str(abs_out)))
ver_anc_ids = {fid for _, fid in existing_ancestor_chain(verified_out)}
if (
    verified_out != abs_out
    or verified_out == abs_app
    or abs_app in verified_out.parents
    or verified_out in abs_app.parents
    or (app_id is not None and app_id in ver_anc_ids)
):
    try:
        os.rmdir(abs_out)
    except OSError:
        pass
    sys.stderr.write(
        f"❌ Created output directory '{abs_out}' resolved unexpectedly to '{verified_out}'; refusing to write.\n"
    )
    raise SystemExit(2)

abs_prov = ""
# B35-25: Use the supplied provenance pathname byte-for-byte without stripping leading/trailing
# spaces so a sibling file differing only in whitespace can never be silently substituted!
if len(raw_prov) > 0:
    prov_p = Path(raw_prov).expanduser()
    abs_prov = str((prov_p if prov_p.is_absolute() else (cwd / prov_p)).resolve())

print(f"ISSUE64_APP={shlex.quote(str(abs_app))}")
print(f"ISSUE64_EXPORT={shlex.quote(str(verified_out))}")
print(f"RESOLVED_ENV_PROVENANCE={shlex.quote(abs_prov)}")
PY_RESOLVE_CALLER
)
eval "$RESOLVED_CALLER_PATHS"
if [ -n "$RESOLVED_ENV_PROVENANCE" ]; then
    export FLUX_CANDIDATE_PROVENANCE_JSON="$RESOLVED_ENV_PROVENANCE"
fi
SNAPSHOT_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-issue64-candidate.XXXXXX")
FROZEN_APP="$SNAPSHOT_DIR/FluxMarkdown.app"
UNRESOLVED_GROUP_MARKER="$SNAPSHOT_DIR/.unresolved-group.json"
UNRESOLVED_GROUP_DETECTED=0
STEP_IN_FLIGHT=0
cleanup() {
    local code=$?
    # B30-27 & B34-12: Require affirmative quiescence before removing SNAPSHOT_DIR!
    # Preserve candidate snapshot whenever the unresolved marker exists OR the shell observed
    # unresolved ownership (exit 125 / in-flight abort), even when the temp volume is full!
    if [ -f "$UNRESOLVED_GROUP_MARKER" ]; then
        printf '⚠️  Preserving candidate snapshot %s and evidence %s because a child process group remained unresolved (marker: %s, exit=%s).\n' \
            "$SNAPSHOT_DIR" "$ISSUE64_EXPORT" "$UNRESOLVED_GROUP_MARKER" "$code" >&2
        return
    fi
    if [ "${UNRESOLVED_GROUP_DETECTED:-0}" -eq 1 ] || [ "${STEP_IN_FLIGHT:-0}" -eq 1 ]; then
        printf '⚠️  Preserving candidate snapshot %s and evidence %s because child process-group quiescence was not confirmed (unresolved=%s, in_flight=%s, exit=%s).\n' \
            "$SNAPSHOT_DIR" "$ISSUE64_EXPORT" "${UNRESOLVED_GROUP_DETECTED:-0}" "${STEP_IN_FLIGHT:-0}" "$code" >&2
        return
    fi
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
    STEP_IN_FLIGHT=1
    local step_rc=0
    if FLUX_ISSUE64_UNRESOLVED_MARKER="$UNRESOLVED_GROUP_MARKER" \
        FLUX_ISSUE64_SNAPSHOT_DIR="$SNAPSHOT_DIR" \
        FLUX_ISSUE64_EXPORT_DIR="$ISSUE64_EXPORT" \
        python3 - "$stage" "$timeout_sec" "$out_file" "$err_file" "$@" <<'PY_SUP'
import errno, json, os, signal, subprocess, sys, time

stage, timeout_raw, out_path, err_path = sys.argv[1:5]
cmd = sys.argv[5:]
unresolved_marker_path = os.environ.get("FLUX_ISSUE64_UNRESOLVED_MARKER", "")
snapshot_dir = os.environ.get("FLUX_ISSUE64_SNAPSHOT_DIR", "")
export_dir = os.environ.get("FLUX_ISSUE64_EXPORT_DIR", "")
timeout = float(timeout_raw)

def _record_unresolved_group(pgid_val: int, reason: str) -> bool:
    if not unresolved_marker_path:
        return False
    try:
        payload = json.dumps({
            "status": "unresolved-child-group",
            "stage": stage,
            "pgid": pgid_val,
            "reason": reason,
            "snapshotDir": snapshot_dir,
            "exportDir": export_dir,
        }, indent=2, sort_keys=True) + "\n"
        with open(unresolved_marker_path, "w", encoding="utf-8") as mf:
            mf.write(payload)
            mf.flush()
            os.fsync(mf.fileno())
        return True
    except OSError as exc:
        sys.stderr.write(
            f"⚠️  Could not write unresolved-group marker {unresolved_marker_path} ({exc}); "
            f"retaining candidate snapshot {snapshot_dir} and export {export_dir} (pgid={pgid_val}).\n"
        )
        return False

same_stream = (out_path == err_path)
if same_stream:
    out_fh = open(out_path, "wb")
    err_fh = out_fh
else:
    out_fh = open(out_path, "wb")
    err_fh = open(err_path, "wb")

interrupted_sig = 0

def _on_sig(signum, _frame):
    global interrupted_sig
    if interrupted_sig == 0:
        interrupted_sig = signum

for _s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    if signal.getsignal(_s) != signal.SIG_IGN:
        signal.signal(_s, _on_sig)

def _group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError as exc:
        return exc.errno != errno.ESRCH

def _quiesce_group(proc: subprocess.Popen, pgid: int, allow_grace: bool) -> bool:
    """Confirm leader reaped AND entire process group quiescent; escalate TERM -> KILL as needed (B15-28)."""
    if allow_grace and _group_alive(pgid):
        gd = time.monotonic() + 0.25
        while time.monotonic() < gd and _group_alive(pgid):
            time.sleep(0.02)
    if proc.poll() is not None and not _group_alive(pgid):
        return True
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    td = time.monotonic() + 2.0
    while time.monotonic() < td:
        if proc.poll() is not None and not _group_alive(pgid):
            return True
        time.sleep(0.05)
    if proc.poll() is None or _group_alive(pgid):
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        kd = time.monotonic() + 5.0
        while time.monotonic() < kd:
            if proc.poll() is not None and not _group_alive(pgid):
                return True
            time.sleep(0.05)
    if proc.poll() is None:
        try:
            proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            pass
    return proc.poll() is not None and not _group_alive(pgid)

proc = None
pgid = None
try:
    # B24-35: Compute ONE absolute monotonic deadline BEFORE spawning the child and verify it
    # both when completion is observed AND immediately before returning!
    deadline = time.monotonic() + timeout
    proc = subprocess.Popen(cmd, stdout=out_fh, stderr=err_fh, start_new_session=True)
    pgid = proc.pid
    timed_out = False
    while True:
        rc = proc.poll()
        now = time.monotonic()
        if rc is not None:
            if now > deadline:
                timed_out = True
            break
        if interrupted_sig:
            break
        rem = deadline - now
        if rem <= 0:
            timed_out = True
            break
        time.sleep(min(0.05, rem))

    if interrupted_sig:
        quiesced = _quiesce_group(proc, pgid, allow_grace=False)
        if not quiesced:
            _record_unresolved_group(pgid, f"interrupted(sig={interrupted_sig})")
            msg = f"\n[issue64-unresolved-group] stage={stage} pgid={pgid} survived interruption cleanup (preserved={snapshot_dir})\n"
            err_fh.write(msg.encode("utf-8")); err_fh.flush(); sys.stderr.write(msg)
            raise SystemExit(125)
        raise SystemExit(128 + interrupted_sig)

    if timed_out:
        quiesced = _quiesce_group(proc, pgid, allow_grace=False)
        if not quiesced:
            _record_unresolved_group(pgid, "timeout")
        msg = f"\n[issue64-timeout] stage={stage} exceeded {timeout:g}s deadline (pgid={pgid} groupQuiesced={quiesced})\n"
        err_fh.write(msg.encode("utf-8"))
        err_fh.flush()
        sys.stderr.write(msg)
        raise SystemExit(124 if quiesced else 125)

    # Leader exited normally: confirm entire process group is quiescent (B15-28 & B34-27)!
    if _group_alive(pgid):
        # Allow a tiny natural teardown grace; abort grace immediately on interruption signal!
        gd = time.monotonic() + 0.25
        while time.monotonic() < gd and _group_alive(pgid) and not interrupted_sig:
            time.sleep(0.02)
        if interrupted_sig:
            quiesced = _quiesce_group(proc, pgid, allow_grace=False)
            if not quiesced:
                _record_unresolved_group(pgid, f"interrupted-during-drain(sig={interrupted_sig})")
                msg = f"\n[issue64-unresolved-group] stage={stage} pgid={pgid} survived interruption during drain (preserved={snapshot_dir})\n"
                err_fh.write(msg.encode("utf-8")); err_fh.flush(); sys.stderr.write(msg)
                raise SystemExit(125)
            raise SystemExit(128 + interrupted_sig)
        if _group_alive(pgid):
            quiesced = _quiesce_group(proc, pgid, allow_grace=False)
            if not quiesced:
                _record_unresolved_group(pgid, "descendant-leak-unresolved")
            msg = (
                f"\n[issue64-descendant-leak] stage={stage} leader exited rc={proc.returncode} "
                f"while descendant process group pgid={pgid} remained running (groupQuiesced={quiesced})\n"
            )
            err_fh.write(msg.encode("utf-8"))
            err_fh.flush()
            sys.stderr.write(msg)
            # B35-24: Return 123 for confirmed forced cleanup (matching stage-supervisor.sh) so the
            # wrapper clears STEP_IN_FLIGHT and removes the snapshot; keep 125 only when unresolved!
            raise SystemExit(123 if quiesced else 125)
    # B34-27: Never return leader success if an interruption signal arrived before completion!
    if interrupted_sig:
        raise SystemExit(128 + interrupted_sig)
    # B24-35 & B26-29: Final monotonic deadline check before accepting completion, and normalize
    # negative Python signal return codes to `128 + signal` so the enclosing stage supervisor
    # classifies child signals as `interrupted` rather than `241` / ordinary failure!
    if time.monotonic() > deadline:
        msg = f"\n[issue64-timeout] stage={stage} exceeded {timeout:g}s deadline (groupQuiesced=True)\n"
        err_fh.write(msg.encode("utf-8"))
        err_fh.flush()
        sys.stderr.write(msg)
        raise SystemExit(124)
    final_rc = proc.returncode
    if final_rc is None:
        raise SystemExit(1)
    if final_rc < 0:
        raise SystemExit(128 + (-final_rc))
    raise SystemExit(final_rc)
except BaseException as exc:
    if proc is not None and pgid is not None and (proc.poll() is None or _group_alive(pgid)):
        quiesced = _quiesce_group(proc, pgid, allow_grace=False)
        if not quiesced:
            _record_unresolved_group(pgid, f"exception({type(exc).__name__})")
            if not isinstance(exc, SystemExit) or exc.code != 125:
                raise SystemExit(125)
    raise
finally:
    out_fh.close()
    if not same_stream:
        err_fh.close()
PY_SUP
    then
        step_rc=0
    else
        step_rc=$?
    fi
    if [ "$step_rc" -eq 125 ] || [ "$step_rc" -eq 137 ] || [ -f "$UNRESOLVED_GROUP_MARKER" ]; then
        UNRESOLVED_GROUP_DETECTED=1
    else
        STEP_IN_FLIGHT=0
    fi
    return "$step_rc"
}

# B14-28 & B15-29: Capture starting runner checkout commit AND exact SHA-256 of raw `git status --porcelain -z`
# bytes in Python (never shell command substitution which strips trailing newlines!) BEFORE running any export!
# R42 F-12: Verify git top-level matches PROJECT_ROOT before provenance capture.
GIT_TOPLEVEL_START=$(git -C "$PROJECT_ROOT" rev-parse --show-toplevel)
if [ "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$GIT_TOPLEVEL_START")" != "$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PROJECT_ROOT")" ]; then
    echo "❌ Git top-level ($GIT_TOPLEVEL_START) does not match runner checkout root ($PROJECT_ROOT); refusing provenance capture." >&2
    exit 2
fi
START_RUNNER_COMMIT=$(git -C "$PROJECT_ROOT" rev-parse HEAD)
IFS=$'\t' read -r START_RUNNER_STATUS_SHA START_RUNNER_DIRTY < <(python3 - "$PROJECT_ROOT" <<'PY_GIT_ST'
import hashlib, subprocess, sys
raw = subprocess.check_output(['git', '-C', sys.argv[1], 'status', '--porcelain', '-z'])
print(f"{hashlib.sha256(raw).hexdigest()}\t{1 if raw else 0}")
PY_GIT_ST
)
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
# B28-46: Also freeze BOTH explicit FLUX_CANDIDATE_PROVENANCE_JSON and adjacent `.provenance.json`
# presence, canonical identities, and exact bytes alongside the candidate before any export runs!
/usr/bin/ditto "$ISSUE64_APP" "$FROZEN_APP"
FROZEN_PROVENANCE_DIR="$SNAPSHOT_DIR/provenance"
FROZEN_PROVENANCE_META="$SNAPSHOT_DIR/frozen-provenance.json"
mkdir -p "$FROZEN_PROVENANCE_DIR"
python3 - "$ISSUE64_APP" "${FLUX_CANDIDATE_PROVENANCE_JSON:-}" "$FROZEN_PROVENANCE_DIR" "$FROZEN_PROVENANCE_META" <<'PY_FREEZE_PROV'
from __future__ import annotations
import hashlib, json, os, sys
from pathlib import Path

orig_app = Path(sys.argv[1])
# B35-25: Preserve exact caller-supplied provenance filename bytes without `.strip()`.
env_prov_raw = sys.argv[2]
out_dir = Path(sys.argv[3])
meta_path = Path(sys.argv[4])

entries = []
seen_identities: set[tuple[int, int] | str] = set()
raw_sources: list[tuple[str, Path]] = []
if len(env_prov_raw) > 0:
    raw_sources.append(('env', Path(env_prov_raw).resolve()))
raw_sources.append(('adjacent', Path(str(orig_app) + '.provenance.json').resolve()))

for idx, (source_kind, src_path) in enumerate(raw_sources):
    exists = src_path.is_file()
    if exists:
        st = os.stat(src_path)
        ident: tuple[int, int] | str = (st.st_dev, st.st_ino)
    else:
        ident = str(src_path)
    if ident in seen_identities:
        continue
    seen_identities.add(ident)
    frozen_copy = None
    sha = None
    if exists:
        data = src_path.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        frozen_copy_p = out_dir / f'{idx}-{source_kind}.json'
        frozen_copy_p.write_bytes(data)
        frozen_copy = str(frozen_copy_p)
    entries.append({
        'source': source_kind,
        'originalPath': str(src_path),
        'originalName': src_path.name,
        'presentAtFreeze': exists,
        'frozenCopyPath': frozen_copy,
        'sha256': sha,
    })

meta_path.write_text(json.dumps(entries, indent=2) + '\n', encoding='utf-8')
PY_FREEZE_PROV
FROZEN_FIXTURE_DIR="$SNAPSHOT_DIR/fixture"
/usr/bin/ditto "$PROJECT_ROOT/docs/research/issue64" "$FROZEN_FIXTURE_DIR"
FROZEN_FIXTURE="$FROZEN_FIXTURE_DIR/valid-original-syntax.md"
[ -f "$FROZEN_FIXTURE" ] || { printf 'Missing frozen Issue 64 fixture: %s\n' "$FROZEN_FIXTURE" >&2; exit 1; }
# B23-36: Resolve the single packaged renderer root (dist OR WebRenderer, rejecting both or neither)!
FROZEN_RENDERER_ROOT=$(python3 - "$FROZEN_APP/Contents/Resources" <<'PY_RES_ROOT'
from pathlib import Path
import sys
res = Path(sys.argv[1])
found = [p for p in (res / 'dist', res / 'WebRenderer') if p.exists() or p.is_symlink()]
if len(found) > 1:
    sys.exit(f"Conflicting renderer roots under {res}: both 'dist' and 'WebRenderer' exist")
if len(found) != 1 or not found[0].is_dir() or found[0].is_symlink():
    sys.exit(f"Missing single non-symlink renderer root (dist or WebRenderer) under {res}")
print(found[0].resolve())
PY_RES_ROOT
)
INITIAL_EXE_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_APP/Contents/MacOS/FluxMarkdown" | /usr/bin/awk '{print $1}')
INITIAL_INDEX_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_RENDERER_ROOT/index.html" | /usr/bin/awk '{print $1}')
INITIAL_FIXTURE_SHA=$(/usr/bin/shasum -a 256 "$FROZEN_FIXTURE" | /usr/bin/awk '{print $1}')

# B23-40: Freeze a complete relative-path SHA-256 inventory of ALL candidate app files (including
# every non-entry JS chunk, glyph module, CSS, and asset) AND all fixture attachments BEFORE any
# export, and re-verify that exact inventory after every export step!
FROZEN_INVENTORY_FILE="$SNAPSHOT_DIR/frozen-inventory.json"
python3 - "$FROZEN_APP" "$FROZEN_FIXTURE_DIR" "$FROZEN_INVENTORY_FILE" <<'PY_FREEZE_INV'
import hashlib, json, os, sys
from pathlib import Path

app_root, fix_root, out_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
def tree_inventory(base: Path) -> dict[str, str]:
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    inv: dict[str, str] = {}
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False, onerror=_raise_walk_error):
        dirnames.sort()
        filenames.sort()
        dp = Path(dirpath)
        for name in filenames + dirnames:
            p = dp / name
            rel = p.relative_to(base).as_posix()
            if p.is_symlink():
                inv[rel] = 'symlink:' + os.readlink(p)
            elif p.is_file():
                inv[rel] = 'file:' + hashlib.sha256(p.read_bytes()).hexdigest()
            elif p.is_dir():
                inv[rel] = 'dir'
    return inv

payload = {
    'app': tree_inventory(app_root),
    'fixture': tree_inventory(fix_root),
}
out_path.write_text(json.dumps(payload, sort_keys=True), encoding='utf-8')
PY_FREEZE_INV

verify_frozen_inventory() {
    local stage_label="$1"
    python3 - "$FROZEN_APP" "$FROZEN_FIXTURE_DIR" "$FROZEN_INVENTORY_FILE" "$stage_label" <<'PY_CHK_INV'
import hashlib, json, os, sys
from pathlib import Path

app_root, fix_root, inv_path, stage = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
expected = json.loads(inv_path.read_text(encoding='utf-8'))

def tree_inventory(base: Path) -> dict[str, str]:
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    inv: dict[str, str] = {}
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False, onerror=_raise_walk_error):
        dirnames.sort()
        filenames.sort()
        dp = Path(dirpath)
        for name in filenames + dirnames:
            p = dp / name
            rel = p.relative_to(base).as_posix()
            if p.is_symlink():
                inv[rel] = 'symlink:' + os.readlink(p)
            elif p.is_file():
                inv[rel] = 'file:' + hashlib.sha256(p.read_bytes()).hexdigest()
            elif p.is_dir():
                inv[rel] = 'dir'
    return inv

for label, base in (('app', app_root), ('fixture', fix_root)):
    actual = tree_inventory(base)
    if actual != expected[label]:
        added = sorted(set(actual) - set(expected[label]))
        removed = sorted(set(expected[label]) - set(actual))
        changed = sorted(k for k in set(actual) & set(expected[label]) if actual[k] != expected[label][k])
        raise SystemExit(
            f'Frozen {label} inventory mutated during {stage} '
            f'(added={added[:5]!r}, removed={removed[:5]!r}, changed={changed[:5]!r}); refusing report.'
        )
PY_CHK_INV
}

codesign --verify --deep --strict "$FROZEN_APP" > "$ISSUE64_EXPORT/signature.log" 2>&1
cmp web-renderer/dist/index.html "$FROZEN_RENDERER_ROOT/index.html"
# B28-47: Write asset-closure.py output to a private frozen path inside SNAPSHOT_DIR, validate its
# schema and SHA-256 up front, copy it into ISSUE64_EXPORT/asset-closure.json, and verify no
# tampering occurred before embedding it into the final report!
FROZEN_ASSET_CLOSURE_OUT="$SNAPSHOT_DIR/frozen-asset-closure.json"
python3 "$FROZEN_ASSET_CLOSURE" --renderer-dir "$PROJECT_ROOT/web-renderer" "$FROZEN_RENDERER_ROOT" > "$FROZEN_ASSET_CLOSURE_OUT"
FROZEN_ASSET_CLOSURE_SHA=$(python3 - "$FROZEN_ASSET_CLOSURE_OUT" <<'PY_CHK_AC'
import hashlib, json, sys
from pathlib import Path
raw = Path(sys.argv[1]).read_bytes()
parsed = json.loads(raw.decode('utf-8'))
if (
    not isinstance(parsed, dict)
    or parsed.get('mode') != 'host'
    or not isinstance(parsed.get('entryScript'), str)
    or not isinstance(parsed.get('modules'), list)
    or len(parsed['modules']) < 40
    or not isinstance(parsed.get('licenses'), dict)
):
    raise SystemExit(f'Invalid host asset-closure.json payload: {parsed!r}')
print(hashlib.sha256(raw).hexdigest())
PY_CHK_AC
)
cp "$FROZEN_ASSET_CLOSURE_OUT" "$ISSUE64_EXPORT/asset-closure.json"
python3 - "$FROZEN_RENDERER_ROOT" <<'PY'
from pathlib import Path
import json,sys
current=Path('web-renderer/dist');packaged=Path(sys.argv[1])
manifest=json.loads((current/'.vite/manifest.json').read_text())
files={'index.html','.vite/manifest.json'}
for entry in manifest.values():
    files.add(entry['file']);files.update(entry.get('css',[]));files.update(entry.get('assets',[]))
for name in files:
    if (current/name).read_bytes() != (packaged/name).read_bytes():
        raise SystemExit('Packaged renderer differs from current build: '+name)
PY

# 1. Valid PDF export + PDF inspection (frozen fixture & frozen inspector, bounded deadlines — B13-35, B14-20, B14-27, B14-28, R62 B-F02)
if [ -e "$ISSUE64_EXPORT/valid.pdf" ] || [ -L "$ISSUE64_EXPORT/valid.pdf" ]; then
    printf 'Expected absent output path before valid-export: %s\n' "$ISSUE64_EXPORT/valid.pdf" >&2
    exit 1
fi
run_supervised_step valid-export "$STEP_TIMEOUT" "$ISSUE64_EXPORT/valid.log" "$ISSUE64_EXPORT/valid.log" \
    "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/valid.pdf"
verify_frozen_inventory valid-export
VALID_PDF_IDENTITY=$(python3 - "$ISSUE64_EXPORT/valid.pdf" <<'PY_ID'
import os, stat, sys
p = sys.argv[1]
try:
    st = os.lstat(p)
except FileNotFoundError:
    sys.exit(f'valid-export did not create {p}')
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    sys.exit(f'valid-export output must be a regular non-symlink file: {p}')
print(f'{st.st_dev}:{st.st_ino}')
PY_ID
)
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
verify_frozen_inventory invalid-export
if [ "$ISSUE64_INVALID_EXIT" -ne 1 ]; then
    printf 'Invalid formula export exited with unexpected code %s (expected 1; timeouts and crashes/signals are rejected)\n' "$ISSUE64_INVALID_EXIT" >&2
    # B26-29 & B35-24: Propagate forced-cleanup (123), timeout (124), unresolved group (125), and interruption (>128) unchanged!
    if [ "$ISSUE64_INVALID_EXIT" -eq 123 ] || [ "$ISSUE64_INVALID_EXIT" -eq 124 ] || [ "$ISSUE64_INVALID_EXIT" -eq 125 ] || [ "$ISSUE64_INVALID_EXIT" -gt 128 ]; then
        exit "$ISSUE64_INVALID_EXIT"
    fi
    exit 1
fi
if [ -e "$ISSUE64_EXPORT/invalid.pdf" ] || [ -L "$ISSUE64_EXPORT/invalid.pdf" ]; then
    printf 'Invalid formula export left an entry (file or symlink) at %s\n' "$ISSUE64_EXPORT/invalid.pdf" >&2
    exit 1
fi

ISSUE64_INVALID_REASON=$(python3 - "$ISSUE64_EXPORT/invalid.log" <<'PY'
from pathlib import Path
import re, sys
log = Path(sys.argv[1]).read_text(encoding='utf-8', errors='replace')
blocker_lines = [line.strip().lower() for line in log.splitlines() if line.strip().lower().startswith('rendering blocker:')]
if blocker_lines:
    if set(blocker_lines) != {'rendering blocker: math'}:
        sys.exit(f'Invalid PDF export reported non-math rendering blocker ({blocker_lines!r}):\n' + log)
else:
    # B22-59 & B23-41: Legacy fallback requires an exact full-line affirmative diagnostic (rejecting
    # negated tails such as "Export blocked by mathematics rendering error: false"!).
    affirmative_legacy = re.compile(
        r'^(?:❌\s*|error:\s*|export failed:\s*)?export blocked by mathematics rendering error(?:\s*[.!]+)?\s*$',
        re.IGNORECASE,
    )
    if not any(affirmative_legacy.match(line.strip()) for line in log.splitlines()):
        sys.exit('Invalid PDF export did not report an affirmative mathematics rendering blocker:\n' + log)
stage_lines = [line.strip().lower() for line in log.splitlines() if line.strip().lower().startswith('stage:')]
if not stage_lines or set(stage_lines) != {'stage: prepare-export'}:
    sys.exit(f'Invalid PDF export must report exact "Stage: prepare-export" (found {stage_lines!r}):\n' + log)
print('mathematics-blocker-prepare-export')
PY
)

# 3. Verify clean recovery with a subsequent valid PDF export using the SAME frozen fixture & frozen inspector (B13-35, B14-27, B14-28, R62 B-F02)
if [ -e "$ISSUE64_EXPORT/recovery.pdf" ] || [ -L "$ISSUE64_EXPORT/recovery.pdf" ]; then
    printf 'Unexpected pre-existing entry at recovery output path before recovery-export: %s\n' "$ISSUE64_EXPORT/recovery.pdf" >&2
    exit 1
fi
run_supervised_step recovery-export "$STEP_TIMEOUT" "$ISSUE64_EXPORT/recovery.log" "$ISSUE64_EXPORT/recovery.log" \
    "$FROZEN_APP/Contents/MacOS/FluxMarkdown" --export-pdf "$FROZEN_FIXTURE" "$ISSUE64_EXPORT/recovery.pdf"
verify_frozen_inventory recovery-export
RECOVERY_PDF_IDENTITY=$(python3 - "$ISSUE64_EXPORT/recovery.pdf" "$VALID_PDF_IDENTITY" <<'PY_REC_ID'
import os, stat, sys
p, valid_id = sys.argv[1:3]
try:
    st = os.lstat(p)
except FileNotFoundError:
    sys.exit(f'recovery-export did not create {p}')
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    sys.exit(f'recovery-export output must be a regular non-symlink file: {p}')
rec_id = f'{st.st_dev}:{st.st_ino}'
if rec_id == valid_id:
    sys.exit(f'recovery.pdf shares file identity ({rec_id}) with valid.pdf; expected a freshly created file')
print(rec_id)
PY_REC_ID
)
# B23-40: Re-verify bundle signature AFTER all exports complete before recording signatureVerified: true!
codesign --verify --deep --strict "$FROZEN_APP" > "$ISSUE64_EXPORT/signature-final.log" 2>&1
run_supervised_step recovery-inspect "$INSPECTOR_TIMEOUT" "$ISSUE64_EXPORT/recovery-structure.json" "$ISSUE64_EXPORT/recovery-inspect.stderr" \
    "$SWIFT_BIN" "$FROZEN_INSPECTOR" "$ISSUE64_EXPORT/recovery.pdf"

python3 - "$ISSUE64_EXPORT" "$FROZEN_APP" "$ISSUE64_INVALID_EXIT" "$ISSUE64_INVALID_REASON" \
    "$INITIAL_EXE_SHA" "$INITIAL_INDEX_SHA" "$FROZEN_FIXTURE" "$INITIAL_FIXTURE_SHA" \
    "$START_RUNNER_COMMIT" "$START_RUNNER_STATUS_SHA" "$START_RUNNER_DIRTY" "$FROZEN_INSPECTOR" "$INITIAL_INSPECTOR_SHA" \
    "$FROZEN_RENDERER_ROOT" "$FROZEN_PROVENANCE_META" "$FROZEN_ASSET_CLOSURE_OUT" "$FROZEN_ASSET_CLOSURE_SHA" \
    "$VALID_PDF_IDENTITY" "$RECOVERY_PDF_IDENTITY" <<'PY'
from pathlib import Path
import hashlib, json, os, re, stat, subprocess, sys

out = Path(sys.argv[1])
app = Path(sys.argv[2])
initial_exe_sha = sys.argv[5].strip().lower()
initial_index_sha = sys.argv[6].strip().lower()
frozen_fixture = Path(sys.argv[7])
initial_fixture_sha = sys.argv[8].strip().lower()
start_runner_commit = sys.argv[9].strip()
start_runner_status_sha = sys.argv[10].strip().lower()
runner_dirty = (sys.argv[11].strip() == '1')
frozen_inspector = Path(sys.argv[12])
initial_inspector_sha = sys.argv[13].strip().lower()
frozen_renderer_root = Path(sys.argv[14]) if len(sys.argv) > 14 else (app / 'Contents/Resources/dist')
frozen_prov_meta = Path(sys.argv[15])
frozen_asset_closure_path = Path(sys.argv[16])
frozen_asset_closure_sha = sys.argv[17].strip().lower()
expected_valid_pdf_id = sys.argv[18].strip()
expected_recovery_pdf_id = sys.argv[19].strip()
digest = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()

def digest_verified_regular_pdf(path: Path, expected_id: str, label: str) -> tuple[str, str]:
    o_flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0)
    try:
        fd = os.open(str(path), o_flags)
    except OSError as exc:
        raise SystemExit(f'{label}.pdf could not be opened as a non-symlink regular file ({path}): {exc}') from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise SystemExit(f'{label}.pdf is not a regular file: {path}')
        actual_id = f'{st.st_dev}:{st.st_ino}'
        if actual_id != expected_id:
            raise SystemExit(
                f'{label}.pdf file identity changed before final digest ({expected_id} -> {actual_id})'
            )
        h = hashlib.sha256()
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            h.update(chunk)
        return h.hexdigest(), actual_id
    finally:
        os.close(fd)
executable_sha = digest(app / 'Contents/MacOS/FluxMarkdown')
index_sha = digest(frozen_renderer_root / 'index.html')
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
end_runner_status_raw = subprocess.check_output(['git', 'status', '--porcelain', '-z'])
end_runner_status_sha = hashlib.sha256(end_runner_status_raw).hexdigest()
if end_runner_commit != start_runner_commit:
    raise SystemExit(
        f'Runner checkout HEAD changed during Issue 64 export validation ({start_runner_commit} -> {end_runner_commit}); refusing mixed-revision report.'
    )
if end_runner_status_sha != start_runner_status_sha:
    raise SystemExit(
        'Runner checkout working-tree status changed during Issue 64 export validation; refusing mixed-state report.'
    )

# B8-17, B22-61 & B28-46: Derive candidate provenance EXCLUSIVELY from the frozen provenance
# snapshots captured with the candidate before any export ran (deduplicated by original file
# identity, preserving both explicit and adjacent inputs regardless of later live swaps/deletions!).
candidate_commit = None
candidate_provenance = 'unknown'
candidate_provenance_sha256 = None
frozen_prov_entries = json.loads(frozen_prov_meta.read_text(encoding='utf-8'))

def _loads_json_no_duplicates(raw_text: str, label: str) -> object:
    # B31-16: Reject duplicate JSON object keys in candidate provenance and export structures.
    def _hook(pairs: list[tuple[str, object]]) -> dict[str, object]:
        obj: dict[str, object] = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError(f'Duplicate JSON key {k!r} in {label}')
            obj[k] = v
        return obj
    return json.loads(raw_text, object_pairs_hook=_hook)

matched_records = []
provenance_conflict = False
for entry in frozen_prov_entries:
    if not entry.get('presentAtFreeze') or not entry.get('frozenCopyPath'):
        continue
    frozen_p = Path(entry['frozenCopyPath'])
    if not frozen_p.is_file():
        provenance_conflict = True
        continue
    raw_prov_bytes = frozen_p.read_bytes()
    if hashlib.sha256(raw_prov_bytes).hexdigest() != entry.get('sha256'):
        raise SystemExit(f'Frozen provenance snapshot mutated mid-run: {frozen_p}')
    try:
        prov = _loads_json_no_duplicates(raw_prov_bytes.decode('utf-8'), str(entry.get('originalName') or frozen_p.name))
    except ValueError as exc:
        if 'Duplicate JSON key' in str(exc):
            provenance_conflict = True
        continue
    except Exception:
        continue
    if not isinstance(prov, dict):
        continue
    raw_sha = prov.get('executableSha256')
    if not isinstance(raw_sha, str) or raw_sha.strip().lower() != executable_sha:
        continue
    # Applicable record matching this candidate executableSha256: validate strict typed aliases!
    has_commit = 'commit' in prov and prov['commit'] is not None
    has_cand_commit = 'candidateCommit' in prov and prov['candidateCommit'] is not None
    c_val = None
    cc_val = None
    if has_commit:
        if not isinstance(prov['commit'], str) or not re.fullmatch(r'[0-9a-f]{40}', prov['commit'].strip().lower()):
            provenance_conflict = True
            continue
        c_val = prov['commit'].strip().lower()
    if has_cand_commit:
        if not isinstance(prov['candidateCommit'], str) or not re.fullmatch(r'[0-9a-f]{40}', prov['candidateCommit'].strip().lower()):
            provenance_conflict = True
            continue
        cc_val = prov['candidateCommit'].strip().lower()
    if c_val is not None and cc_val is not None and c_val != cc_val:
        provenance_conflict = True
        continue
    resolved_commit = c_val or cc_val
    if resolved_commit is None:
        provenance_conflict = True
        continue
    import urllib.parse
    # B27-48: Python's RFC 3986 urllib.parse.quote leaves `~` unencoded even when omitted from
    # `safe=`; encode `~` explicitly as `%7E` so producer and review-packet regexes agree!
    orig_name = str(entry.get('originalName') or '')
    encoded_name = urllib.parse.quote(orig_name, safe='A-Za-z0-9._-').replace('~', '%7E')
    if not encoded_name or not re.fullmatch(r'(?:[A-Za-z0-9._-]|%[0-9A-Fa-f]{2})+', encoded_name):
        provenance_conflict = True
        continue
    matched_records.append((resolved_commit, encoded_name, hashlib.sha256(raw_prov_bytes).hexdigest()))

if provenance_conflict:
    candidate_commit = None
    candidate_provenance = 'conflicting-build-records'
elif matched_records:
    distinct_commits = {rec[0] for rec in matched_records}
    if len(distinct_commits) != 1:
        candidate_commit = None
        candidate_provenance = 'conflicting-build-records'
    else:
        candidate_commit, chosen_name, candidate_provenance_sha256 = matched_records[0]
        candidate_provenance = f'verified-build-record:{chosen_name}'

# B14-20, B22-60 & B24-36: Bind BOTH structural inspection JSONs strictly to the final delivered
# valid.pdf and recovery.pdf bytes AND enforce the exact inspector contract (pages == 2,
# len(internalLinks) == 1, page-2 -> page-2 link with strict boolean destinationVerified=True)!
def validate_inspector_structure(struct: object, expected_pdf_sha: str, label: str) -> dict:
    if not isinstance(struct, dict):
        raise SystemExit(f'{label} structure JSON is not an object')
    inspected_sha = str(struct.get('pdfSha256') or '').strip().lower()
    if inspected_sha != expected_pdf_sha:
        raise SystemExit(
            f'{label}.pdf bytes changed after structural inspection (inspected={inspected_sha!r}, final={expected_pdf_sha!r})'
        )
    pages = struct.get('pages')
    if type(pages) is not int or pages != 2:
        raise SystemExit(f'{label} structure failed page-count contract (expected exactly 2 pages, got {pages!r})')
    links = struct.get('internalLinks')
    if not isinstance(links, list) or len(links) != 1:
        raise SystemExit(f'{label} structure must contain exactly 1 internal link (got {links!r})')
    link = links[0]
    if not isinstance(link, dict):
        raise SystemExit(f'{label} internalLinks[0] is not an object: {link!r}')
    if type(link.get('sourcePage')) is not int or link.get('sourcePage') != 2 or type(link.get('destinationPage')) is not int or link.get('destinationPage') != 2:
        raise SystemExit(
            f'{label} internalLinks[0] failed page-2 -> page-2 contract '
            f'(got sourcePage={link.get("sourcePage")!r}, destinationPage={link.get("destinationPage")!r})'
        )
    if link.get('destinationVerified') is not True:
        raise SystemExit(
            f'{label} internalLinks[0] failed destinationVerified contract (got {link.get("destinationVerified")!r})'
        )
    return struct

# B27-36: Re-verify right before final report construction that NO file or symlink (including a
# dangling symlink or recovery-created file) exists at invalid.pdf!
if os.path.lexists(out / 'invalid.pdf'):
    raise SystemExit(
        f'Refusing to publish passing PDF export report: unexpected entry exists at {out / "invalid.pdf"}'
    )

valid_pdf_sha, final_valid_id = digest_verified_regular_pdf(out / 'valid.pdf', expected_valid_pdf_id, 'valid')
recovery_pdf_sha, final_recovery_id = digest_verified_regular_pdf(out / 'recovery.pdf', expected_recovery_pdf_id, 'recovery')
if final_valid_id == final_recovery_id:
    raise SystemExit(f'valid.pdf and recovery.pdf share the same file identity ({final_valid_id})')
valid_structure = validate_inspector_structure(
    _loads_json_no_duplicates((out / 'structure.json').read_text(encoding='utf-8'), 'structure.json'), valid_pdf_sha, 'valid'
)
recovery_structure = validate_inspector_structure(
    _loads_json_no_duplicates((out / 'recovery-structure.json').read_text(encoding='utf-8'), 'recovery-structure.json'), recovery_pdf_sha, 'recovery'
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
    'candidateProvenanceSha256': candidate_provenance_sha256,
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
# B28-47: Verify BOTH the private frozen asset-closure output AND the published copy in output dir
# still match the exact pre-export SHA-256 before embedding into report.json!
frozen_ac_bytes = frozen_asset_closure_path.read_bytes()
if hashlib.sha256(frozen_ac_bytes).hexdigest() != frozen_asset_closure_sha:
    raise SystemExit('Frozen asset-closure.json mutated mid-run; refusing report.')
out_ac_path = out / 'asset-closure.json'
if not out_ac_path.is_file() or hashlib.sha256(out_ac_path.read_bytes()).hexdigest() != frozen_asset_closure_sha:
    raise SystemExit(
        f'Published {out_ac_path} was modified or replaced after pre-export asset-closure verification; refusing report.'
    )
parsed_ac = json.loads(frozen_ac_bytes.decode('utf-8'))
if (
    not isinstance(parsed_ac, dict)
    or parsed_ac.get('mode') != 'host'
    or not isinstance(parsed_ac.get('entryScript'), str)
    or not isinstance(parsed_ac.get('modules'), list)
    or len(parsed_ac['modules']) < 40
    or not isinstance(parsed_ac.get('licenses'), dict)
):
    raise SystemExit(f'Invalid frozen asset-closure payload: {parsed_ac!r}')
r['assetClosure'] = parsed_ac
r['assetClosureSha256'] = frozen_asset_closure_sha
(out / 'report.json').write_text(json.dumps(r, ensure_ascii=False, indent=2) + '\n')
PY
printf 'PASS actual product PDF export structure, math-blocker rejection, and recovery: %s\n' "$ISSUE64_EXPORT"
